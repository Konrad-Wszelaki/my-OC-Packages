local VERSION_MAJOR = "1"
local VERSION_MINOR = "0"

local component = require("component")
local sides     = require("sides")
local io        = require("io")
local event     = require("event")
local keyboard  = require("keyboard")

local transposer = component.getPrimary("transposer")

local kwlib = require("KWLib")
local KWLIB_VERSION_MAJOR = "2"
local KWLIB_VERSION_MINOR = "2"
io.write("checking KWLib version compat: ")
if not kwlib.checkVersionCompat(kwlib, KWLIB_VERSION_MAJOR, KWLIB_VERSION_MINOR) then
    error("KWLib library version incompatible, cannot proceed...")
end
io.write("version compatible...\n")

local RECIPE_PATH = "/usr/qed_crafting_controller_example_recipe"
local INVENTORY_CHECK_DELAY                 = 1 --time in seconds between checks for available crafting ingredients
local INPUT_INVENTORY_DIRECTION             = sides.west
local CRAFTING_INVENTORY_DIRECTION          = sides.down
local WAIT_UNTIL_RECIPE_COMPLETE            = true --whether to wait for all needed items to be in the input inventory before inserting a set of them into the target inventory or not
local MAX_STACK_IN_TARGET_INVENTORY         = 1 --maximum number of items per slot of the crafting inventory
local USE_LAST_ITEM_FROM_INPUT_INVENTORY    = true --whether to keep one piece of each ingredient in the input inventory or not
local SEND_REDSTONE_PULSE_TO_CRAFT          = false --if set to true, computer will send a redstone pulse from the primary redstone component in a predefined direction to complete a craft (not implemented yet)
local CRAFTING_PULSE_DIRECTION              = nil --not implemented

local recipe = nil
local running = true

local function getSideInventoryContents()
    return transposer.getAllStacks(INPUT_INVENTORY_DIRECTION).getAll()
end

local function getCraftingInventoryContents()
    return transposer.getAllStacks(CRAFTING_INVENTORY_DIRECTION).getAll()
end

local function checkIfCraftingIsPossible()
    local craftingInventoryContents = getCraftingInventoryContents()
    if craftingInventoryContents[1].label ~= nil then return false end
    local inputInventoryContents = getSideInventoryContents()
    if USE_LAST_ITEM_FROM_INPUT_INVENTORY then
        if kwlib.items.checkIfInventoryContainsListedItems(kwlib, inputInventoryContents, recipe.input) then return true else return false end
    else
        local inventory       = kwlib.items.consolidateStackList(kwlib, inputInventoryContents)
        local requiredItems   = kwlib.items.consolidateStackList(kwlib, recipe.input)
        for label, stack in pairs(requiredItems) do requiredItems[label].size = requiredItems[label].size + 1 end
        if kwlib.items.checkIfInventoryContainsListedItems(kwlib, inventory, requiredItems, true) then return true else return false end
    end
end

local function mapInputInventory()
    local inventory = {}
    for slot, stack in pairs(getSideInventoryContents()) do
        if inventory[stack.label] == nil and stack.label ~= nil then
            inventory[stack.label] = {slotCount = 1, slots = {[1] = slot}, totalSize = stack.size}
        elseif stack.label ~= nil then
            inventory[stack.label].slotCount = inventory[stack.label].slotCount + 1
            inventory[stack.label].slots[inventory[stack.label].slotCount] = slot
            inventory[stack.label].totalSize = inventory[stack.label].totalSize + stack.size
        end
    end
    return inventory
end

local function transferIngredientsToCraftingInventory()
    io.write("crafting "..recipe.output.size.." of "..recipe.output.label.."...\n")
    local mappedInventory = mapInputInventory()
    local consolidatedInputItemList = kwlib.items.consolidateStackList(kwlib, recipe.input)
    -- this can probably be done in a more efficient way...
    for item, data in pairs(consolidatedInputItemList) do --transfer each item to its required slots before moving to the next one
        if type(mappedInventory[item]) == "table" and mappedInventory[item].totalSize >= data.size and mappedInventory[item].slotCount >= 1 then --sanity check that we actually have enough items to proceed
            local lastSlotIndex = mappedInventory[item].slotCount
            for recipeIndex, inputStack in ipairs(recipe.input) do --check each crafting slot whether it requires the current item
                local transferredItems = 0
                if inputStack.label == item then
                    transferredItems = transferredItems + transposer.transferItem(INPUT_INVENTORY_DIRECTION, CRAFTING_INVENTORY_DIRECTION, inputStack.size, mappedInventory[item].slots[lastSlotIndex], recipeIndex)
                    while transferredItems < inputStack.size do --if the given crafting slot required more items than were available at the given input inventory slot, move to the next slot and continue
                        lastSlotIndex = lastSlotIndex - 1
                        if lastSlotIndex < 1 then error("attempted to move more items than what was found in the chest, which was likely caused by some bug in the code...") end
                        transferredItems = transferredItems + transposer.transferItem(INPUT_INVENTORY_DIRECTION, CRAFTING_INVENTORY_DIRECTION, inputStack.size, mappedInventory[item].slots[lastSlotIndex], recipeIndex)
                    end
                end
            end
        else
            io.write("Sanity check failed, input inventory does not contain required item: "..item.."\n")
            return false
        end
    end
    return true
end

local function writeRecipeToScreen()
    io.write("\nLOADED RECIPE: ")
    io.write(recipe.output.label.."\n")
    io.write("Ingredients:\n")
    for label, val in pairs(kwlib.items.consolidateStackList(kwlib, recipe.input)) do
        io.write(label..": "..val.size.."\n")
    end
    io.write("\n")
end

local function handleEvent(eventID, ...)
    if eventID == nil then return false end
    local args = {...}
    if eventID == "interrupted" or (eventID == "key_down" and string.char(args[2]) == "q" and keyboard.isControlDown()) then
        running = false
        return true
    end
    if eventID == "key_down" and (string.char(args[2]) == "r" or string.char(args[2]) == "R") then
        writeRecipeToScreen()
    end
end

-- run loop below
io.write("Welcome to QED Crafting controller v"..VERSION_MAJOR.."."..VERSION_MINOR.."\n")
io.write("Loading recipe and setting up...\n")
recipe = kwlib.recipes.readRecipeFromFile(kwlib, RECIPE_PATH)
if not recipe then
    error("Loading recipe failed, check the recipe file  ("..RECIPE_PATH..") and try again\n")
end
io.write("Recipe loaded successfully: ")
writeRecipeToScreen()
io.write("You can press 'r' at any point to display the recipe again\n")

while running do
    if checkIfCraftingIsPossible() then transferIngredientsToCraftingInventory() end
    handleEvent(event.pull(INVENTORY_CHECK_DELAY))
end

io.write("Exiting the script...")


