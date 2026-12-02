local component     = require("component")
local event         = require("event")
local os            = require("os")
local sides         = require("sides")
local event         = require("event")

-- Plan of action:
-- 1) observe contents of fusion subnetwork. Sleep for 1 second if empty
-- 2) When contents not empty: sleep 1 tick until no changes happen. Start infusion. Sleep for 1 tick until fusion is done
-- 3) Move the results to the output chest. Sleep for 5 ticks to check for another recipe
-- 4) If new items are detected, go to step 2. If no new items, go to step 1.

-- CONSTANTS
local TRANSPOSER_INPUT_SIDE     = sides.south
local TRANSPOSER_OUTPUT_SIDE    = sides.north
local REDSTONE_CONTROL_SIDE     = sides.up

local LONG_SLEEP_PERIOD     = 1
local SHORT_SLEEP_PERIOD    = 0.25

-- COMPONENTS
local ME_CONTROLLER     = component.getPrimary("me_controller")
local TPOSER            = component.getPrimary("transposer")
local RCTRL             = component.getPrimary("redstone")

-- FUNCTIONS
local function start_crafting()
    RCTRL.setOutput(REDSTONE_CONTROL_SIDE, 15)
end

local function stop_crafting()
    RCTRL.setOutput(REDSTONE_CONTROL_SIDE, 0)
end

local function transpose_output()
    TPOSER.transferItem(TRANSPOSER_INPUT_SIDE, TRANSPOSER_OUTPUT_SIDE, 1, 1, 1)
end

-- VARIABLES
local running = true

local preparingRecipe   = false
local crafting          = false
local inputItem         = nil
local counter           = 0

-- CALLBACK
local function interrupt_callback()
    running = false
end 

-- INTERRUPT LISTENER
local lner = event.listen("interrupted", interrupt_callback)

print("ThaumCraft Infusion Controller Running...")
while running do
    if crafting then
        local currentItem = TPOSER.getStackInSlot(TRANSPOSER_INPUT_SIDE, 1)
        if inputItem.name ~= currentItem.name or inputItem.label ~= currentItem.label then
            print("Infusion of "..currentItem.label.." Finished!")
            stop_crafting()
            transpose_output()
            crafting = false
        end
        os.sleep(SHORT_SLEEP_PERIOD)
    elseif preparingRecipe then
        preparingRecipe = false
        inputItem = TPOSER.getStackInSlot(TRANSPOSER_INPUT_SIDE, 1)
        print("Starting Infusion!")
        start_crafting()
        crafting = true
    else
        if #ME_CONTROLLER.getEssentiaInNetwork() > 0 then
            print("Crafting detected, waiting for all inputs to be ready!")
            preparingRecipe = true
            counter = 0
            os.sleep(SHORT_SLEEP_PERIOD)
        else
            os.sleep(LONG_SLEEP_PERIOD)
            counter = counter + 1
            if counter >= 10 then
                print("...")
                counter = 0
            end
        end
    end
end