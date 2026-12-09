-- script for automated control of IC2 Fission Reactors in GTNH

-- Reactor design:
-- ---------------------------
-- -C--F--F--F--C--F--F--C--F-
-- -F--F--C--F--F--F--F--C--F-
-- -C--F--F--F--F--C--F--F--F-
-- -F--F--F--C--F--F--F--F--C-
-- -F--C--F--F--F--F--C--F--F-
-- -F--C--F--F--C--F--F--F--C-
-- ---------------------------
-- Legend:
-- C - Coolant
-- F - Fuel
-- (typical VacNuke design from GTNH wiki)

-- Software design:
-- 1) Sanity check constants settings
-- 2) Load config file defining reactor component addresses
-- 3) Safety check all reactors
-- 4) Check coolant availability
-- 5) Check fuel availability
-- 6) Run the loop:
--  a) Safety Check:
--   - fresh coolant available
--   - fresh fuel available
--   - temperature within safe treshold
--  b) Coolant check and swap (safe swap)
--   - the transposer seems to have a second of downtime between swaps. Requires investigation
--   - swap the lowest durability cells first.
--   - if any cells are below second treshold, disable the reactor.
--  c) Fuel check and swap (remove spent fuel, insert fresh fuel)
--   - allow the reactor to work with partial fuel fill?
--  d) Request more fuel crafted if below treshold

-- config file contents (per each reactor):
-- reactor UUID, Fuel Transposer UUID, Fuel Transpoer Ender Chest Side, Coolant Transposer UUID, Coolant Transposer Ender Chest Side, Redstone IO UUID, Redstone IO Output Side
-- config file format:
-- first few lines declare constants
-- after declaring all constants, a reactor ID is declared
-- after reactor ID is declared, subsequent lines declare its components
-- after all components are declared, the file either ends, or the next reactor is declared.


-----------
-- Libraries and stuff
local kwlib = require("KWLib")
local KWLIB_VERSION_MAJOR = "2"
local KWLIB_VERSION_MINOR = "3"
-- check if the KWLIB version is compatible with this library
if kwlib:checkVersionCompat(KWLIB_VERSION_MAJOR, KWLIB_VERSION_MINOR) ~= true then
    error("KWLIB version is incompatible with this script, cannot proceed...")
end

local gui = require("gui")
local GUI_VERSION_MAJOR = "2"
local GUI_VERSION_MINOR = "4"
-- check if the GUI version is compatible with this library
if gui:checkVersionCompat(GUI_VERSION_MAJOR, GUI_VERSION_MINOR) ~= true then
    error("GUI version is incompatible with this script, cannot proceed...")
end

local component     = require("component")
local sides         = require("sides")
local event         = require("event")
local thread        = require("thread")
local keyboard      = require("keyboard")

local gpu           = component.getPrimary("gpu")
local WIDTH, HEIGHT = gpu.getResolution()

-- Constants
local VERSION_MAJOR = "1"
local VERSION_MINOR = "1"

local CONFIG_FILE_PATH = "/usr/IC2_controller_config"
local REACTOR_SETTING_PREFIX = "REACTOR_"

local GUI_REACTOR_STATUS_DISPLAY_ID = "REACTOR_STATUS_DISPLAY"
local GUI_LOG_DISPLAY_ID            = "LOG_DISPLAY"
local GUI_REACTOR_STATUS_DISPLAY_WIDTH = 40

local FUEL_SLOTS = {
    2, 3, 4, 6, 7, 9,
    10, 11, 13, 14, 15, 16, 18,
    20, 21, 22, 23, 25, 26, 27,
    28, 29, 30, 32, 33, 34, 35,
    37, 39, 40, 41, 42, 44, 45,
    46, 48, 49, 51, 52, 53
}

local COOLANT_SLOTS = {
    1, 5, 8,
    12, 17,
    19, 24,
    31, 36,
    38, 43,
    47, 50, 54
}

local REACTOR_STATUS = {
    [-1] = "SCRAM",
     [0] = "OFFLINE",
     [1] = "ACTIVE"
}

local LOG_LENGTH = 128
local LOG = kwlib.general.createCircularBuffer(kwlib, LOG_LENGTH)
local LOG_LEVEL_COLORS = {
    [1] = 0xFF0000,
    [2] = 0xFFFF00,
    [3] = 0xFFFFFF,
    [4] = 0x999999
}


-- Configurable constants. Change these if needed
local COOLANT_TRESHOLD              = 0.4   -- lowest durability that stays in the reactor (as fraction of full durability)
local COOLANT_SCRAM_TRESHOLD        = 0.15  -- lowest coolant durability with which the reactor is allowed to run
local FUEL_CELLS_AVAILABLE_TRESHOLD = 40    -- lowest number of fresh fuel cells available before we request more to be crafted
local FUEL_CELLS_REQUEST_BATCH_SIZE = 20    -- amount of fuel cells to request crafting of when below treshold
local HEAT_TRESHOLD                 = 0.01  -- highest heat with which we can safely operate as fraction of max reactor heat
local REFRESH_PERIOD                = 0.5   -- period in seconds between reactor inventory checks

-- constants initialied at startup / config load
local REACTOR_LIST                  = {}
local AE2_IF_PROXY                  = nil
local PRIMARY_COOLANT_TPOSER        = {}
local PRIMARY_COOLANT_TPOSER_SIDE   = nil
local COOLANT_LABEL                 = ""
local PRIMARY_FUEL_TPOSER           = {}
local PRIMARY_FUEL_TPOSER_SIDE      = nil
local FUEL_LABEL                    = ""
local SPENT_FUEL_LABEL              = ""

-- variables
local running = true
local fuelCellCraftingRequest = nil
local logDisplayLevel = 3 -- 1 - danger only, 2 - warnings, 3 - general info, 4 - all printouts
local reactorNumberToReset = 0
local redraw = false

-- CALLBACK
local function interrupt_callback()
    running = false
end 

-- INTERRUPT LISTENER
local exit_listener = event.listen("interrupted", interrupt_callback)


-- functions
local function reactorStatusColorDisplay(displayText)
    if string.find(displayText, REACTOR_STATUS[-1], 9)  then return gui.colors.COLOR_alarm_fg,      gui.colors.COLOR_alarm_bg   end
    if string.find(displayText, REACTOR_STATUS[0], 9)   then return gui.colors.COLOR_general_fg,    gui.colors.COLOR_general_bg end
    if string.find(displayText, REACTOR_STATUS[1], 9)   then return gui.colors.COLOR_success_fg,    gui.colors.COLOR_success_bg end
end

local function addToLog(text, level)
    local entry = {
        ["level"] = level,
        ["FGColor"] = LOG_LEVEL_COLORS[level],
        ["text"] = text
    }
    LOG.addDatum(entry)
    redraw = true
end

local function getLog()
    local logData = LOG.getData()
    for i=#logData, 1, -1 do
        if logData[i].level > logDisplayLevel then table.remove(logData, i) end
    end
    return logData
end

local function printDanger(text)
    addToLog(os.date()..": "..text, 1) 
end

local function printWarning(text)
    addToLog(os.date()..": "..text, 2) 
end

local function printInfo(text)
    addToLog(os.date()..": "..text, 3) 
end

local function printGeneral(text)
    addToLog(os.date()..": "..text, 4) 
end

local function countAvailableCoolantCells()
    local stacks = PRIMARY_COOLANT_TPOSER.getAllStacks(PRIMARY_COOLANT_TPOSER_SIDE)
    local stack = stacks()
    local slotsWithFreshCells = {}
    local slot = 1
    while stack do
        if stack.label == COOLANT_LABEL and stack.damage == 0 then 
            slotsWithFreshCells[#slotsWithFreshCells + 1] = slot
        end
        slot = slot + 1
        stack = stacks()
    end
    return slotsWithFreshCells
end

local function countAvailableFreshFuelRods()
    local stacks = PRIMARY_FUEL_TPOSER.getAllStacks(PRIMARY_FUEL_TPOSER_SIDE)
    local stack = stacks()
    local slotContents = {}
    while stack do
        if stack.label == FUEL_LABEL then 
            slotContents[#slotContents + 1] = stack.size
        else
            slotContents[#slotContents + 1] = 0
        end
        stack = stacks()
    end
    return slotContents
end

local function findSlotsToSwap(reactorID)
    local reactorContents = REACTOR_LIST[reactorID].COOLANT_TPOSER_PROXY.getAllStacks(REACTOR_LIST[reactorID].COOLANT_TPOSER_REACTOR_SIDE)

    local coolantSlotsToSwap = {}
    local coolantPriorities = {}
    local fuelSlotsToSwap = {}
    local currentSlot = 1
    local highestCoolantDamage = 0

    local stack = reactorContents()
    while stack do
        if (stack.label == COOLANT_LABEL and stack.damage >= ((1.0 - COOLANT_TRESHOLD)*100)) 
        or (stack.label == nil and kwlib.general.lookForOccurenceInTable(COOLANT_SLOTS, currentSlot)) 
        then 
            if #coolantPriorities > 0 then
                if stack.damage ~= nil then
                    local index = 1
                    while stack.damage < coolantPriorities[index] do
                        index = index + 1
                        if coolantPriorities[index] == nil then break end
                    end
                    table.insert(coolantPriorities, index, stack.damage)
                    table.insert(coolantSlotsToSwap, index, currentSlot)
                else
                    table.insert(coolantPriorities, 1, 100)
                    table.insert(coolantSlotsToSwap, 1, currentSlot)
                end
            else
                coolantPriorities[1] = stack.damage
                coolantSlotsToSwap[1] = currentSlot 
            end
            if stack.damage ~= nil and stack.damage > highestCoolantDamage then highestCoolantDamage = stack.damage
            elseif stack.damage == nil then highestCoolantDamage = 100 end
        elseif stack.label == SPENT_FUEL_LABEL 
        or (stack.label == nil and kwlib.general.lookForOccurenceInTable(FUEL_SLOTS, currentSlot)) 
        then 
            fuelSlotsToSwap[#fuelSlotsToSwap + 1] = currentSlot 
        end
        currentSlot = currentSlot + 1
        stack = reactorContents()
    end
    return coolantSlotsToSwap, fuelSlotsToSwap, highestCoolantDamage
end

local function disableReactor(reactorID)
    if REACTOR_LIST[reactorID].STATUS == -1 then return false end
    REACTOR_LIST[reactorID].REDSTONE_CONTROL.setOutput(REACTOR_LIST[reactorID]["REDSTONE_CONTROL_SIDE"], 0)
    REACTOR_LIST[reactorID].STATUS = 0
    local statusDisplayString = reactorID..": "
    for i=string.len(statusDisplayString), (GUI_REACTOR_STATUS_DISPLAY_WIDTH-4)-string.len(REACTOR_STATUS[0]),1 do
        statusDisplayString = statusDisplayString.." "
    end
    statusDisplayString = statusDisplayString..REACTOR_STATUS[0]
    gui:changeItemContentsInAutoScrollableDisplayList(GUI_REACTOR_STATUS_DISPLAY_ID, reactorID, statusDisplayString)
end

local function enableReactor(reactorID)
    if REACTOR_LIST[reactorID].STATUS == -1 then return false end
    REACTOR_LIST[reactorID].REDSTONE_CONTROL.setOutput(REACTOR_LIST[reactorID]["REDSTONE_CONTROL_SIDE"], 15)
    REACTOR_LIST[reactorID].STATUS = 1
    local statusDisplayString = reactorID..": "
    for i=string.len(statusDisplayString), (GUI_REACTOR_STATUS_DISPLAY_WIDTH-4)-string.len(REACTOR_STATUS[0]),1 do
        statusDisplayString = statusDisplayString.." "
    end
    statusDisplayString = statusDisplayString..REACTOR_STATUS[1]
    gui:changeItemContentsInAutoScrollableDisplayList(GUI_REACTOR_STATUS_DISPLAY_ID, reactorID, statusDisplayString)
end

local function scramReactor(reactorID)
    REACTOR_LIST[reactorID].REDSTONE_CONTROL.setOutput(REACTOR_LIST[reactorID]["REDSTONE_CONTROL_SIDE"], 0)
    REACTOR_LIST[reactorID].STATUS = -1
    printDanger("!!! "..reactorID.." SCRAMmed !!!")
    local statusDisplayString = reactorID..": "
    for i=string.len(statusDisplayString), (GUI_REACTOR_STATUS_DISPLAY_WIDTH-4)-string.len(REACTOR_STATUS[0]),1 do
        statusDisplayString = statusDisplayString.." "
    end
    statusDisplayString = statusDisplayString..REACTOR_STATUS[-1]
    gui:changeItemContentsInAutoScrollableDisplayList(GUI_REACTOR_STATUS_DISPLAY_ID, reactorID, statusDisplayString)
end

local function resetScram(reactorID)
    if REACTOR_LIST[reactorID] == nil then 
        printWarning(reactorID.." does not exist...")
        return false 
    end
    if REACTOR_LIST[reactorID].STATUS ~= -1 then
        printWarning(reactorID.." is not scrammed")
        return false
    end
    REACTOR_LIST[reactorID].STATUS = 0
    printWarning("SCRAM status of "..reactorID.." cleared!")
    local statusDisplayString = reactorID..": "
    for i=string.len(statusDisplayString), (GUI_REACTOR_STATUS_DISPLAY_WIDTH-4)-string.len(REACTOR_STATUS[0]),1 do
        statusDisplayString = statusDisplayString.." "
    end
    statusDisplayString = statusDisplayString..REACTOR_STATUS[0]
    gui:changeItemContentsInAutoScrollableDisplayList(GUI_REACTOR_STATUS_DISPLAY_ID, reactorID, statusDisplayString)
    return true
end

local function initializeReactorVariables(configArray, reactorID)
    REACTOR_LIST[reactorID] = {}
    REACTOR_LIST[reactorID]["REACTOR_PROXY"] = component.proxy(configArray[reactorID].value)

    REACTOR_LIST[reactorID]["FUEL_TPOSER_PROXY"] = component.proxy(configArray[reactorID.."_FUEL_TPOSER"].value)
    REACTOR_LIST[reactorID]["FUEL_TPOSER_FUEL_SIDE"] = sides[configArray[reactorID.."_FUEL_TPOSER_FUEL_SIDE"].value]
    REACTOR_LIST[reactorID]["FUEL_TPOSER_REACTOR_SIDE"] = sides[configArray[reactorID.."_FUEL_TPOSER_REACTOR_SIDE"].value]

    REACTOR_LIST[reactorID]["COOLANT_TPOSER_PROXY"] = component.proxy(configArray[reactorID.."_COOLANT_TPOSER"].value)
    REACTOR_LIST[reactorID]["COOLANT_TPOSER_COOLANT_SIDE"] = sides[configArray[reactorID.."_COOLANT_TPOSER_COOLANT_SIDE"].value]
    REACTOR_LIST[reactorID]["COOLANT_TPOSER_REACTOR_SIDE"] = sides[configArray[reactorID.."_COOLANT_TPOSER_REACTOR_SIDE"].value]

    REACTOR_LIST[reactorID]["STATUS"] = 0
    REACTOR_LIST[reactorID]["REDSTONE_CONTROL"] = component.proxy(configArray[reactorID.."_REDSTONE_CONTROL"].value)
    REACTOR_LIST[reactorID]["REDSTONE_CONTROL_SIDE"] = sides[configArray[reactorID.."_REDSTONE_CONTROL_SIDE"].value]
end

local function loadConfig()
    local configArray = kwlib.general.config.read(kwlib, CONFIG_FILE_PATH)

    AE2_IF_PROXY = component.proxy(configArray["AE2_IF_ADDRESS"].value)
    if AE2_IF_PROXY == nil then return false end

    FUEL_LABEL       = configArray["FUEL_LABEL"].value
    COOLANT_LABEL    = configArray["COOLANT_LABEL"].value
    SPENT_FUEL_LABEL = configArray["SPENT_FUEL_LABEL"].value

    PRIMARY_COOLANT_TPOSER        = component.proxy(configArray["PRIMARY_COOLANT_TPOSER_UUID"].value)
    PRIMARY_COOLANT_TPOSER_SIDE   = sides[configArray["PRIMARY_COOLANT_TPOSER_SIDE"].value]

    PRIMARY_FUEL_TPOSER        = component.proxy(configArray["PRIMARY_FUEL_TPOSER_UUID"].value)
    PRIMARY_FUEL_TPOSER_SIDE   = sides[configArray["PRIMARY_FUEL_TPOSER_SIDE"].value]

    local reactorNumber = 1
    while configArray[REACTOR_SETTING_PREFIX..reactorNumber] do
        initializeReactorVariables(configArray, REACTOR_SETTING_PREFIX..reactorNumber)
        reactorNumber = reactorNumber + 1
    end
end

local function reactorSafetyCheck(reactorID, availableCoolantSlots, availableFuelSlots, availableFuelCells, highestCoolantDamage, fuelSlotsToSwap, coolantSlotsToSwap)
    reactorHeat = REACTOR_LIST[reactorID].REACTOR_PROXY.getHeat()

    if reactorHeat > HEAT_TRESHOLD then
        printDanger("Danger, "..reactorID.." heat beyond safety treshold!")
        scramReactor(reactorID)
        return false
    end

    if availableFuelCells < FUEL_CELLS_AVAILABLE_TRESHOLD then
        if fuelCellCraftingRequest == nil or fuelCellCraftingRequest.isDone() then
            fuelCellCraftingRequest = AE2_IF_PROXY.getCraftables({FUEL_LABEL})[1].request(FUEL_CELLS_REQUEST_BATCH_SIZE)
            printInfo("Requested crafting of "..FUEL_CELLS_REQUEST_BATCH_SIZE.." "..FUEL_LABEL)
        end
    end

    --printGeneral("Coolant slots requiring swapping in "..reactorID..": "..#coolantSlotsToSwap)
    if highestCoolantDamage > (100-(COOLANT_SCRAM_TRESHOLD*100)) then
        printWarning("Warning, coolant damage beyond safety limits! Disabling reactor...")
        disableReactor(reactorID)
    elseif highestCoolantDamage < (100-(COOLANT_TRESHOLD*100)) and REACTOR_LIST[reactorID].STATUS ~= -1 then
        enableReactor(reactorID)
    end
    --printGeneral("Fuel slots requiring swapping in "..reactorID..": "..#fuelSlotsToSwap)
    --printGeneral(reactorID.." heat: "..REACTOR_LIST[reactorID].REACTOR_PROXY.getHeat())

    return true
end

local function handleReactor(reactorID)
    local availableCoolantSlots = countAvailableCoolantCells()
    local availableFuelSlots = countAvailableFreshFuelRods()
    local availableFuelCells = 0
    for i, val in ipairs(availableFuelSlots) do availableFuelCells = availableFuelCells + val end

    local coolantSlotsToSwap = {}
    local fuelSlotsToSwap = {}
    local highestCoolantDamage = 0
    coolantSlotsToSwap, fuelSlotsToSwap, highestCoolantDamage = findSlotsToSwap(reactorID)

    reactorSafetyCheck(reactorID, availableCoolantSlots, availableFuelSlots, availableFuelCells, highestCoolantDamage, fuelSlotsToSwap, coolantSlotsToSwap)
            
    if #coolantSlotsToSwap > #availableCoolantSlots then
        printWarning("Not enough fresh coolant cells!")
        disableReactor(reactorID)
    else
        for index, hotCoolant in ipairs(coolantSlotsToSwap) do
            for index, coldCoolant in ipairs(availableCoolantSlots) do
                if coldCoolant ~= nil then
                    if REACTOR_LIST[reactorID].COOLANT_TPOSER_PROXY.getStackInSlot(REACTOR_LIST[reactorID].COOLANT_TPOSER_REACTOR_SIDE, hotCoolant) ~= nil then
                        REACTOR_LIST[reactorID].COOLANT_TPOSER_PROXY.swap(REACTOR_LIST[reactorID].COOLANT_TPOSER_COOLANT_SIDE, REACTOR_LIST[reactorID].COOLANT_TPOSER_REACTOR_SIDE, coldCoolant, hotCoolant, true)
                    else
                        REACTOR_LIST[reactorID].COOLANT_TPOSER_PROXY.transferItem(REACTOR_LIST[reactorID].COOLANT_TPOSER_COOLANT_SIDE, REACTOR_LIST[reactorID].COOLANT_TPOSER_REACTOR_SIDE, 1, coldCoolant, hotCoolant)
                    end
                    availableCoolantSlots[index] = nil
                    break
                end
            end
        end
        if not REACTOR_LIST[reactorID].STATUS == -1 then
            enableReactor(reactorID)
        end
    end
    if #fuelSlotsToSwap > availableFuelCells then printWarning("Not enough fresh fuel cells!")
    else
        for index, spentFuel in ipairs(fuelSlotsToSwap) do
            for index, freshFuel in ipairs(availableFuelSlots) do
                if freshFuel > 0 then
                    local availableEmptySlot = 26
                    REACTOR_LIST[reactorID].FUEL_TPOSER_PROXY.transferItem(REACTOR_LIST[reactorID].FUEL_TPOSER_REACTOR_SIDE, REACTOR_LIST[reactorID].FUEL_TPOSER_FUEL_SIDE, 1, spentFuel, availableEmptySlot)
                    REACTOR_LIST[reactorID].FUEL_TPOSER_PROXY.transferItem(REACTOR_LIST[reactorID].FUEL_TPOSER_FUEL_SIDE, REACTOR_LIST[reactorID].FUEL_TPOSER_REACTOR_SIDE, 1, index, spentFuel)
                    availableFuelSlots[index] = availableFuelSlots[index] - 1
                    break
                end
            end
        end
    end
end

local function reactorHandlerThreadFunc()
    while running do
        for reactorID, reactorData in pairs(REACTOR_LIST) do
            handleReactor(reactorID)
        end
        os.sleep(REFRESH_PERIOD)
    end
    -- stop all the reactors before the code stops
    for reactorID, reactorData in pairs(REACTOR_LIST) do
        scramReactor(reactorID)
    end 
end

local function handleKeyUp(eventID, ...)
    local args = {...}
    local keyChar = args[2]
    local keyNum  = args[3]

    -- number
    if keyNum > 1 and keyNum < 12 and keyboard.isControlDown() then
        reactorNumberToReset = (reactorNumberToReset * 10) + math.fmod(keyNum - 1, 10)
        return false
    end
    if keyNum > 1 and keyNum < 6 and keyboard.isShiftDown() then
        logDisplayLevel = keyNum - 1
        return true
    end

    -- CTRL
    if keyNum == 0x1D or keyNum == 0x9D then
        resetScram(REACTOR_SETTING_PREFIX..reactorNumberToReset)
        reactorNumberToReset = 0
        return true
    end

    return false
end

printInfo("Reactor controls alpha 0.1\n")
-- load config
loadConfig()

-- initialize reactor handler
local reactorHandlerThread = thread.create(reactorHandlerThreadFunc)

-- initialize the gui
-- add custom keyUp handler
gui:registerEventHandler("key_up", handleKeyUp, "CustomKeyUp")
-- add reactor status display
gui:addObject("AutoScrollableDisplayList", GUI_REACTOR_STATUS_DISPLAY_ID, 1, 1, GUI_REACTOR_STATUS_DISPLAY_WIDTH, gui.HEIGHT, "thick", "slim", true, 1, 20)
for reactorID in pairs(REACTOR_LIST) do
    gui:addItemToAutoScrollableDisplayList(GUI_REACTOR_STATUS_DISPLAY_ID, reactorID, reactorID..": OFFLINE", reactorStatusColorDisplay)
end
-- add log display
gui:addObject("ScrollableTextDisplay", GUI_LOG_DISPLAY_ID, GUI_REACTOR_STATUS_DISPLAY_WIDTH+1, 1, gui.WIDTH-GUI_REACTOR_STATUS_DISPLAY_WIDTH, gui.HEIGHT, "thick", getLog)

-- run the user input loop
gui.run(gui)

-- after exiting the run loop, tell the thread to stop
running = false

-- join the handler thread
if not reactorHandlerThread:join(5) then
    print("Failed to join the reactor handler thread, make sure the reactors are disabled manually!")
end