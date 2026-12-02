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
--  c) Fuel check and swap (remove spent fuel, insert fresh fuel)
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
if kwlib:checkVersionCompat(KWLIB_VERSION_MAJOR, KWLIB_VERSION_MINOR) == false then
    error("KWLIB version is incompatible with this script, cannot proceed...")
end

local component = require("component")
local sides = require("sides")
local event         = require("event")

-- Constants
local VERSION_MAJOR = "0"
local VERSION_MINOR = "1"

local CONFIG_FILE_PATH = "./usr/IC2_controller_config"
local REACTOR_SETTING_PREFIX = "REACTOR_"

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



-- Configurable constants. Change these if needed
local COOLANT_TRESHOLD              = 0.3   -- lowest durability that stays in the reactor (as fraction of full durability)
local FUEL_CELLS_AVAILABLE_TRESHOLD = 40    -- lowest number of fresh fuel cells available before we request more to be crafted
local FUEL_CELLS_REQUEST_BATCH_SIZE = 20    -- amount of fuel cells to request crafting of when below treshold
local HEAT_TRESHOLD                 = 0.01  -- highest heat with which we can safely operate as fraction of max reactor heat
local REFRESH_PERIOD                = 1.0   -- period in seconds between reactor inventory checks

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

-- CALLBACK
local function interrupt_callback()
    running = false
end 

-- INTERRUPT LISTENER
local lner = event.listen("interrupted", interrupt_callback)


-- functions
local function countAvailableCoolantCells()
    local stacks = PRIMARY_COOLANT_TPOSER.getAllStacks(PRIMARY_COOLANT_TPOSER_SIDE)
    local count = 0
    while stack = stacks() do
        if stack.label == COOLANT_LABEL and stack.damage == 0 then count = count + 1 end
    end
    return count
end

local function countAvailableFreshFuelRods()
    local stacks = PRIMARY_FUEL_TPOSER.getAllStacks(PRIMARY_FUEL_TPOSER_SIDE)
    local count = 0
    while stack = stacks() do
        if stack.label == COOLANT_LABEL then count = count + stack.size end
    end
    return count
end

local function findSlotsToSwap(reactorID)
    local reactorContents = REACTOR_LIST[reactorID].COOLANT_TPOSER_PROXY.getAllStacks(REACTOR_LIST[reactorID].COOLANT_TPOSER_REACTOR_SIDE)
    local coolantSlotsToSwap = {}
    local fuelSlotsToSwap = {}
    local currentSlot = 1
    while stack = reactorContents() do
        if (stack.label == COOLANT_LABEL and stack.damage >= (1.0 - COOLANT_TRESHOLD)) 
        or (stack.label = nil and kwlib.general.lookForOccurenceInTable(COOLANT_SLOTS, currentSlot)) 
        then 
            coolantSlotsToSwap[#coolantSlotsToSwap + 1] = currentSlot 
        elseif stack.label == SPENT_FUEL_LABEL 
        or (stack.label = nil and kwlib.general.lookForOccurenceInTable(FUEL_SLOTS, currentSlot)) 
        then 
            fuelSlotsToSwap[#fuelSlotsToSwap + 1] = currentSlot 
        end
        currentSlot = currentSlot + 1
    end
    return coolantSlotsToSwap, fuelSlotsToSwap
end


local function loadConfig()
    local configArray = kwlib.general.config.read(kwlib, CONFIG_FILE_PATH)

    AE2_IF_PROXY = component.proxy(configArray["AE2_IF_ADDRESS"])
    if AE2_IF_PROXY = nil then return false end

    FUEL_LABEL       = configArray["FUEL_LABEL"]
    COOLANT_LABEL    = configArray["COOLANT_LABEL"]
    SPENT_FUEL_LABEL = configArray["SPENT_FUEL_LABEL"]

    PRIMARY_COOLANT_TPOSER        = component.Proxy(configArray["PRIMARY_COOLANT_TPOSER_UUID"])
    PRIMARY_COOLANT_TPOSER_SIDE   = ConfigArray["PRIMARY_COOLANT_TPOSER_SIDE"]

    PRIMARY_FUEL_TPOSER        = component.Proxy(configArray["PRIMARY_FUEL_TPOSER_UUID"])
    PRIMARY_FUEL_TPOSER_SIDE   = ConfigArray["PRIMARY_FUEL_TPOSER_SIDE"]

    local reactorNumber = 1
    while configArray[REACTOR_SETTING_PREFIX..reactorNumber] do
        REACTOR_LIST[REACTOR_SETTING_PREFIX..reactorNumber] = {}

        REACTOR_LIST[REACTOR_SETTING_PREFIX..reactorNumber]["FUEL_TPOSER_PROXY"] = component.proxy(configArray[REACTOR_SETTING_PREFIX..reactorNumber.."_FUEL_TPOSER"])
        REACTOR_LIST[REACTOR_SETTING_PREFIX..reactorNumber]["FUEL_TPOSER_FUEL_SIDE"] = configArray[REACTOR_SETTING_PREFIX..reactorNumber.."_FUEL_TPOSER_FUEL_SIDE"]
        REACTOR_LIST[REACTOR_SETTING_PREFIX..reactorNumber]["FUEL_TPOSER_REACTOR_SIDE"] = configArray[REACTOR_SETTING_PREFIX..reactorNumber.."_FUEL_TPOSER_REACTOR_SIDE"]

        REACTOR_LIST[REACTOR_SETTING_PREFIX..reactorNumber]["COOLANT_TPOSER_PROXY"] = component.proxy(configArray[REACTOR_SETTING_PREFIX..reactorNumber.."_COOLANT_TPOSER"])
        REACTOR_LIST[REACTOR_SETTING_PREFIX..reactorNumber]["COOLANT_TPOSER_FUEL_SIDE"] = configArray[REACTOR_SETTING_PREFIX..reactorNumber.."_COOLANT_TPOSER_COOLANT_SIDE"]
        REACTOR_LIST[REACTOR_SETTING_PREFIX..reactorNumber]["COOLANT_TPOSER_REACTOR_SIDE"] = configArray[REACTOR_SETTING_PREFIX..reactorNumber.."_COOLANT_TPOSER_REACTOR_SIDE"]

        reactorNumber = reactorNumber + 1
    end
end

local function run()
    local coolantSlotsToSwap = {}, fuelSlotsToSwap = {}
    while running do
        for reactorID, reactorData in pairs(REACTOR_LIST) do
            coolantSlotsToSwap, fuelSlotsToSwap = findSlotsToSwap(reactorID)
            print("Coolant slots requiring swapping: "..#coolantSlotsToSwap)
            print("Fuel slots requiring swapping: "..#fuelSlotsToSwap)
        end
        os.sleep(REFRESH_PERIOD)
    end
end

print("Reactor controls alpha 0.1\n")
run()