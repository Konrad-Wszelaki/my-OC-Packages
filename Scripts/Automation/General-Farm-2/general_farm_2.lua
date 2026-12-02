-- Functionality:
-- 1) Network:
--  a) establish and maintain a list of all field computers
--  b) establish and maintain a list of all status display computers
--  c) Communicate with field computers: request status, command them to start/stop production
--  d) Communicate with status display computers: request status, send list of field computers and their statuses
--
-- 2) AE2:
--  a) Communicate with a computer checking the amounts of farmed stuffs and decide which fileds to turn on or off based on that
--
-- 3) User Interface:
--  Description: Text based UI (no graphics) with the following command_callbacks and their functionality:
--  a) help [command]: displays general help and a list of available command_callbacks. If provided with a valid function name as an argument, provides additional info on that function --DONE
--  b) quit: gracefully stops and exits the script --DONE
--  c) list-fields: lists all the fields recognized by the script and their latest known status
--  d) list-status-displays: lists all the status display computers recognized by the script and their latest known status
--  e) check-status field-name/status-display-name: if field-name/status-display-name is a valid field/status display computer, checks its current status and displays it. If 'all' is provided as an argument, checks all available fields and displays
--  f) force-enable field-name: forces a given field to produce material
--  g) force-disable field-name: forces a given field to stop production
--  h) order-production field-name amount: requests the given field to produce <amount> items
--  i) set-lower-bound product amount: sets the lower bound of the given product to <amount>. this is the point at which production is started if the available amount in the ME system drops below it
--  j) set-upper-bound product amount: sets the upper bound of the given product to <amount>. this is the point at which production is stopped if the available amount in the ME system raises above it
--  k) list-drives: lists all the hard drives installed in the computer --DONE
--  l) install-openos drive-address: installs OpenOS to the specified hard drive (must verify we're not trying to install it to the main drive) --DONE
--  m) install-field-script drive-address: installs the field control script to the given hard drive and sets up an autorun script (must verify we're not trying to install it to the main drive) --DONE / Untested
--  n) update-field-script drive-address: --- UNNECESSARY, functionality moved to install field script command ---
--  o) cls: clears the screen --DONE
--  p) list-errors: lists all errors stored in the ERROR_LOG. If given numerical argument - displays information on the error with that number (if it exists)
--  q) clear-error-flag: sets the ERROR_FLAG to false
--  r) TBD...

-- TODO: rewrite user input:
-- Make the last line of the screen an editable area where user commands are being written
-- Make one line above it always empty
-- Make all the rest of the screen display the rest of the terminal's history (previously input commands, their results, errors, etc.)

-- LIBRARIES AND COMPONENTS
local version_major = "1"
local version_minor = "0"

local component     = require("component")
local io            = require("io")
local event         = require("event")
local thread        = require("thread")
local computer      = require("computer")
local string        = require("string")
local term          = require("term")
local shell         = require("shell")
local os            = require("os")
local filesystem    = require("filesystem")
local serialization = require("serialization")

-- sanity check
if not term.isAvailable() then
    error("Term unavailable, cannot proceed...")
end

-- sanity check
local internet = require("internet")
if type(internet) ~= "table" then
    error("Internet card not found, cannot proceed...")
end
term.write("Internet card detected\n", true)

-- sanity check
local modem = component.modem
if type(modem) ~= "table" then
    error("Network card not found, cannot proceed...")
end
term.write("Network card detected\n", true)

-- sanity check
local kwlib = require("KWLib")
local KWLIB_VERSION_MAJOR = "2"
local KWLIB_VERSION_MINOR = "2"
term.write("checking KWLib version compat... ", true)
if not kwlib.checkVersionCompat(kwlib, KWLIB_VERSION_MAJOR, KWLIB_VERSION_MINOR) then
    error("KWLib library version incompatible, cannot proceed...")
end
term.write("version compatible\n", true)

term.write("initializing constants, variables and tables...\n", true)

-- CONSTANTS AND VARIABLES
local running = true
local SERVER_NAME = "FARM_MASTER"

local newLineTextColor              = 0xFF0000
local basicTextColor                = 0xFFFFFF
local functionNameTextColor         = 0x00FF00
local errorTextColor                = 0xAA0000
local highlightTextColor            = 0x0000AA
local openOSInstallationTextColor   = 0xA613B0

-- network constants
local GENERAL_COMMS_PORT            = 1
local WAKE_UP_PORT                  = 2
local FIELD_COMMS_PORT              = 5
local STATUS_DISPLAY_COMMMS_PORT    = 6

local WAKE_UP_MESSAGE = "AWAKEN"

local REQUEST_TYPES = {
    STATUS_REQUEST      = "Status Request",
    START_PRODUCTION    = "Start Production",
    STOP_PRODUCTION     = "Stop Production",
    UPDATE_STATUSES     = "Update Status",
    SHUTDOWN            = "END",
    HISTORIC_REQUEST    = "Historic Request"
}

local HANDSHAKE_MESSAGE = serialization.serialize({type = "handshake"})
local SHUTDOWN_MESSAGE  = serialization.serialize({type = "shutdown request", requestID = "END"})
local last_shutdown_response_timestamp = nil -- timestamp of the last response to a shutdown request. Must be global for the same reasons a handshake response has
local SHUTDOWN_RESPONSE_TIMEOUT = 2 -- same as handshake timeout below

local HANDSHAKE_RESPONSE_TIMEOUT = 2 --time passed since last "HELLO" message was received until we decide that all the farm is up and running (used only during script launch)
local last_handshake_response_timestamp = nil -- timestamp of the last response. Must be global to get updated when network messages are being received, while also being checked by the function keeping track of us being done with the startup
local GENERAL_RESPONSE_TIMEOUT = 30 -- time (in seconds) before we ask for an update on the previously sent request

-- file locations
local CONFIG_FILE_LOCATION = "//usr/general_farm_2"
local FIELD_CONTROL_SCRIPT_LOCATION                 = "//usr/bin/field_control.lua"
local FIELD_CONTROL_SCRIPT_CONFIG_TEMPLATE_LOCATION = "//usr/bin/field_control_config.cfg"
local FIELD_CONTROL_AUTORUN_FILE_LOCATION           = "//usr/bin/field_autorun.lua"
local KWLIB_FILE_LOCATION                           = "//usr/lib/KWLib.lua"

-- locations to be added at the end of the path to the target hard drive
local FIELD_CONTROL_SCRIPT_TARGET_LOCATION          = "/usr/bin/field_control.lua"
local FIELD_CONTROL_SCRIPT_CONFIG_TARGET_LOCATION   = "/usr/bin/field_control.lua"
local FIELD_CONTROL_AUTORUN_TARGET_LOCATION         = "/autorun.lua"
local KWLIB_TARGET_LOCATION                         = "/usr/lib/KWLib.lua"

--local COMMAND_MATCH_PATTERN = "[%w%-%=%_]+" --old pattern
local COMMAND_MATCH_PATTERN = "[^%s]*"
local COMMAND_HISTORY = {}

-- Commands table, to be filled where command functions are defined
local COMMANDS = {}

-- Network message callback table
local NETWORK_CALLBACKS = {}

-- Error log (for errors NOT caused by user commands)
local ERROR_LOG = {}
-- table contents: integer-indexed errors formatted as tables:
-- {
--   type = string,
--   message = string,
--   timestamp = computer.uptime
-- }

-- error flag to be raised whenever an error occurs, and to be cleared by the user
local ERROR_FLAG = false

-- queue for responses which we're waiting for
local AWAITED_RESPONSES_QUEUE = {}
-- table contents:
--AWAITED_RESPONSES_QUEUE = {
--  address = {
--      ID = {
--          pending = true,
--          requestType = <requestType>,
--          timestamp = <timestamp>
--      }
--  }
--}

-- Event Listeners
local NetworkMessageEventListener = nil


-- list containing all the fields, their addresses and statuses
local FIELDS = {}
-- table contents:
-- FIELDS = {
--  address = {
--      name = <string>
--      crop = <produce>
--      status = <status>
--  },
--  ...
--}
--
-- table is filled during startup

-- list containing all crops on the farm
local CROPS = {}

-- list containing all the status displays
-- similar to FIELDS
local STATUS_DISPLAYS = {}

local function find_fields_producing_crop(crop)
    local field_addresses = {}
    for address, data in pairs(FIELDS) do
        if data.crop == crop then table.insert(field_addresses, address) end
    end
    return field_addresses
end

local function find_active_fields()
    local field_addresses = {}
    for address, data in pairs(FIELDS) do
        if data.status == "active" then table.insert(field_addresses, address) end
    end
    return field_addresses
end

local function find_errored_fields()
    local field_addresses = {}
    for address, data in pairs(FIELDS) do
        if data.status == "error" then table.insert(field_addresses, address) end
    end
    return field_addresses
end

local function find_inactive_fields()
    local field_addresses = {}
    for address, data in pairs(FIELDS) do
        if data.status == "inactive" then table.insert(field_addresses, address) end
    end
    return field_addresses
end

-- UTILITY FUNCTIONS

-- trimString function: removes white spaces from both ends of a string. May return an empty string
local function trimString(stringToTrim)
    if stringToTrim == nil then return "" end
    while string.sub(stringToTrim, 1, 1) == " "     do stringToTrim = string.sub(stringToTrim, 2, -1) end
    while string.sub(stringToTrim, -1, -1) == " "   do stringToTrim = string.sub(stringToTrim, 1, -2) end
    return stringToTrim
end

-- write_start_caret: provides some context for the user at the start of a new line
local function write_start_caret()
    if not ERROR_FLAG then
        term.gpu().setForeground(newLineTextColor)
        term.write("\nfarm-control> ", true)
    else
        term.gpu().setForeground(errorTextColor)
        term.write("\nfarm-control (Check Errors)> ", true)
    end
    term.gpu().setForeground(basicTextColor)
end

-- write_function_name: writes the input text in FUNCTION NAME color
local function write_function_name(text)
    term.gpu().setForeground(functionNameTextColor)
    term.write(text, true)
    term.gpu().setForeground(basicTextColor)
end

-- write_error_text: writes the input text in ERROR TEXT color
local function write_error_text(text)
    term.gpu().setForeground(errorTextColor)
    term.write(text, true)
    term.gpu().setForeground(basicTextColor)
end

-- write_highlight_text: writes the input text in HIGHLIGHT TEXT color
local function write_highlight_text(text)
    term.gpu().setForeground(highlightTextColor)
    term.write(text, true)
    term.gpu().setForeground(basicTextColor)
end

-- COMMAND HANDLERS

-- help_func: help command callback.
local function help_func(...)
    local args, opts = shell.parse(...)
    -- if any arguments were provided
    if #args > 0 then
        -- iterate through them
        for i=1, #args, 1 do
            -- display the argument as a function name
            write_function_name(args[i]..": ")
            -- if the argument is a valid function, show its help page. Otherwise, tell the user that such command does not exist
            if type(COMMANDS[args[i]]) == "table" then COMMANDS[args[i]].callback("--help") else write_error_text("command not found\n") end
        end
        return false
    end

    term.write("Function used to provide help to the user\n", true)
    term.write("Other functions can be specified as an argument to this function, in which case their help will be shown instead\n\n", true)

    term.write("Syntax: ", true)
    write_function_name("help")
    term.write(" [function-name]\n\n", true)

    term.write("Available functions:\n", true)

    -- list all the functions and show them to the user
    for command, cmdTable in pairs(COMMANDS) do
        write_function_name(command..": ")
        term.write(cmdTable.description.."\n", true)
    end
    return true
end

-- help_hint: help command hint generator
local function help_hint(partialHint, words, selectedWordPosition)
    -- create an empty table to be filled by possible targets
    local hints = {}
    -- iterate through all the existing commands
    for command in pairs(COMMANDS) do
        -- if the current text matches the command name (or there is no text), add the command name to the hints list
        if trimString(partialHint) == "" or string.sub(command, 1, string.len(partialHint)) == partialHint then table.insert(hints, command) end
    end
    -- return the chosen commands
    return hints
end

-- add the command to the list of available commands
COMMANDS["help"] = {}
COMMANDS["help"].callback    = help_func
COMMANDS["help"].hint        = help_hint
COMMANDS["help"].description = "Provides this list"
-----------------------------------------------------------------------------------------------------------------

-- quit_func: quit command callback
local function quit_func(...)
    local args, opts = shell.parse(...)
    -- if the user wants additional information on the command, display it without disabling the script
    if opts["help"] then
        term.write("Function used to gracefully disable the script\n\n", true)
        term.write("Syntax: quit\n", true)
        write_error_text("!!!Will ignore arguments different than --help!!!\n\n")
        return false
    end
    running = false
    return true
end

-- quit_hint: quit command hint generator. Never returns any hints, as there are no special arguments handled by
--  the quit command (except help)
local function quit_hint()
    return {}
end

-- add the command to the list of available commands
COMMANDS["quit"] = {}
COMMANDS["quit"].callback    = quit_func
COMMANDS["quit"].hint        = quit_hint
COMMANDS["quit"].description = "Stops the script"
-----------------------------------------------------------------------------------------------------------------

-- list_drives: list drives command callback
local function list_drives(...)
    local args, opts = shell.parse(...)
    -- show help if asked for
    if opts["help"] then
        term.write("Function used to list all the hard drives available to the computer\n\n", true)
        term.write("Syntax: ", true)
        write_function_name("list-drives")
        term.write(" [-e]\n\n", true)
        term.write("Optional -e argument makes the function list only drive which are valid targets for OpenOS installation\n\n", true)
        return false
    end
    -- iterate through all the connected components of type 'filesystem'
    for address, component_type in pairs(component.list("filesystem")) do
        -- show all filesystems unless 'e' option is specified. In this case, show only empty (unlabeled) drives
        if not (component.proxy(address).getLabel() ~= nil and opts["e"]) then
            term.write(address.." - ", true)
            -- if label exists, show it
            if component.proxy(address).getLabel() ~= nil then
                term.write(component.proxy(address).getLabel(), true)
            else
                term.write("N/A", true)
            end
            term.write("\n")
        end
    end
    return true
end

-- list_drives_hint: list drives hint generator. TBD WIP
local function list_drives_hint()
    return {}
end

-- add the command to the list of available commands
COMMANDS["list-drives"] = {}
COMMANDS["list-drives"].callback    = list_drives
COMMANDS["list-drives"].hint        = list_drives_hint
COMMANDS["list-drives"].description = "Lists all the hard drives"
-----------------------------------------------------------------------------------------------------------------

-- install_openos: install openos command callback
local function install_openos(...)
    local args, opts = shell.parse(...)
    -- provide help if asked for it
    if opts["help"] then
        term.write("Function used to install OpenOS to a hard drive with specified address. Will only install the OS to an empty drive.\n", true)
        term.write("The address can be abbreviated (e.g.: only first few characters provided as an argument)\n", true)
        term.write("Custom drive label can be set as an optional argument -l\n\n", true)
        term.write("Syntax: ", true)
        write_function_name("install-openos")
        write_highlight_text(" drive-address")
        term.write(" [-l=label-name]\n", true)
        return false
    end
    -- iterate through all the arguments
    for i=1, #args, 1 do
        -- show which filesystem is being worked on
        write_highlight_text(args[i]..": ")
        -- if the address is not valid - provide info
        if component.get(args[i]) == nil then 
            write_error_text("Not a valid address\n")
        -- if the address does not point to a hard drive - provide info
        elseif component.type(component.get(args[i])) ~= "filesystem" then
            write_error_text("Not a valid hard drive address\n")
        -- if it is a hard drive but is not empty - provide info
        elseif component.proxy(component.get(args[i])).getLabel() ~= nil then
            write_error_text("Hard drive is not empty!\n")
        -- if it is a hard drive and is empty - try installing openOS on it
        else
            term.write("Hard drive is valid, installing OpenOS and labelling the drive ", true)
            local success, failMsg = false, "noExec"
            -- if label is provided, try setting it as the drive label during install
            if type(opts["l"]) == "string" then
                write_highlight_text("as "..opts["l"].."\n")
                term.gpu().setForeground(openOSInstallationTextColor)
                success, failMsg = os.execute("install openos".." --to="..args[i].." --label="..opts["l"].." --nosetboot --noreboot")
            -- otherwise, default label will be used
            else
                term.write("with default label\n", true)
                term.gpu().setForeground(openOSInstallationTextColor)
                success, failMsg = os.execute("install openos".." --to="..args[i].." --nosetboot --noreboot")
            end
            term.gpu().setForeground(basicTextColor)
            -- if successful, tell that to the user
            if success then
                term.write("Successfully installed OpenOS on the selected drive\n", true)
            -- otherwise show what happened (or at leas try to)
            else
                write_error_text("Error during installation!\n")
                if type(failMsg) == "string" then
                    term.write(failMsg, true)
                end
                term.write("\n")
            end
        end
    end
    return true
end

-- install_openos_hint: install openos command hint generator. Will show the user all the addresses that match the current input
local function install_openos_hint(partialHint, words, selectedWordPosition)
    local hints = {}
    -- iterate through all the hard drive addresses
    for address, component_type in pairs(component.list("filesystem")) do
        -- if the address matches current input (or there is no input), add it ot the list
        if trimString(partialHint) == "" or partialHint == string.sub(address, 1, string.len(partialHint)) then table.insert(hints, address) end
    end
    return hints
end

-- add the command to the list of available commands
COMMANDS["install-openos"] = {}
COMMANDS["install-openos"].callback    = install_openos
COMMANDS["install-openos"].hint        = install_openos_hint
COMMANDS["install-openos"].description = "Installs OpenOS to a new drive"

-----------------------------------------------------------------------------------------------------------------

-- install_field_script: copies the field script, its config, autorun script and KWLib to the target drive
local function install_field_script(...)
    local args, opts = shell.parse(...)
    -- show help if asked for it
    if opts["help"] then
        term.write("Function used to prepare a hard drive for use in a field computer\n\n", true)
        term.write("Syntax: ", true)
        write_function_name("install-field-script")
        write_highlight_text(" drive-address [drive-address-2 [drive-address-3 [...]]]")
        term.write(" [-u] [-o]\n")
        term.write("You can provide an arbitrary number of addresses as arguments\n")
        write_highlight_text("Remember to manually setup config files for each field computer\n")
        term.write("adding '-u' option makes the command update the script files without overwriting existing config file\n")
        term.write("adding '-o' option forces overwrite of existing config file. Ignored if '-u' is provided.\n")
        return false
    end
    -- iterate through all the provided arguments
    for i=1, #args, 1 do
        write_highlight_text(component.get(args[i])..": ")
        -- check if it's a proper address
        if component.get(args[i]) == nil then
            write_error_text("not a valid address")
        -- check if it points to a filesystem
        elseif component.type(component.get(args[i])) ~= "filesystem" then
            write_error_text("not a filesystem address")
        -- check if it's not the primary filesystem of this computer
        elseif component.get(args[i]) == component.getPrimary("filesystem").address then
            write_error_text("cannot install the field script to the currently used drive")
        -- check if openOS is already installed (TBC, checking for existance of a label might not be enough)
        elseif component.proxy(component.get(args[i])).getLabel() == nil then
            write_error_text("filesystem not initialized, make sure OpenOS is installed on it before trying again")
        else
            -- try mounting the filesystem to a known location for brevity
            local success, errMsg = filesystem.mount(component.get(args[i]), "./newField")
            if not success then
                write_error_text("filesystem mounting failed: ")
                term.write(errMsg)
            else
                -- copy the files
                -- most files are copied when (either): they don't exist at the target location, we want to update them or we want to override them
                if not filesystem.exists("./newField"..FIELD_CONTROL_SCRIPT_TARGET_LOCATION)    or opts['u'] or opts['o'] then filesystem.copy(FIELD_CONTROL_SCRIPT_LOCATION,                   "./newField"..FIELD_CONTROL_SCRIPT_TARGET_LOCATION)         end 
                if not filesystem.exists("./newField"..KWLIB_FILE_LOCATION)                     or opts['u'] or opts['o'] then filesystem.copy(KWLIB_FILE_LOCATION,                             "./newField"..KWLIB_TARGET_LOCATION)                        end
                if not filesystem.exists("./newField"..FIELD_CONTROL_AUTORUN_FILE_LOCATION)     or opts['u'] or opts['o'] then filesystem.copy(FIELD_CONTROL_AUTORUN_FILE_LOCATION,             "./newField"..FIELD_CONTROL_AUTORUN_TARGET_LOCATION)        end 
                -- config file is only copied if it does not exist or we want to override it (we don't replace it with the template if we're just doing a normal update)
                if not filesystem.exists("./newField"..FIELD_CONTROL_SCRIPT_CONFIG_TARGET_LOCATION)          or opts['o'] then filesystem.copy(FIELD_CONTROL_SCRIPT_CONFIG_TEMPLATE_LOCATION,   "./newField"..FIELD_CONTROL_SCRIPT_CONFIG_TARGET_LOCATION)  end
                write_highlight_text("all required files copied successfully; Remember to set up the config file according to your needs")
                -- unmount the filesystem to make room for the next one
                filesystem.umount(component.get(args[i]))
            end
        end
        term.write("\n")
    end
end

-- install_field_script: install field script command hint generator. Will show the user all the addresses that match the current input
local function install_field_script_hint(partialHint, words, selectedWordPosition)
    local hints = {}
    -- iterate through all the hard drive addresses
    for address, component_type in pairs(component.list("filesystem")) do
        -- if the address matches current input (or there is no input), add it ot the list
        if trimString(partialHint) == "" or partialHint == string.sub(address, 1, string.len(partialHint)) then table.insert(hints, address) end
    end
    return hints
end

-- add the command to the list of available commands
COMMANDS["install-field-script"] = {}
COMMANDS["install-field-script"].callback    = install_field_script
COMMANDS["install-field-script"].hint        = install_field_script_hint
COMMANDS["install-field-script"].description = "Installs field control script and its dependencies to the selected filesystem[s]"

-----------------------------------------------------------------------------------------------------------------

-- clear_screen: clear screen command callback
local function clear_screen(...)
    local args, opts = shell.parse(...)
    -- if help is requested, provide it
    if opts["help"] then
        term.write("Function used to clear the screen (there's really not much more to it...)\n\n", true)
        term.write("Syntax: cls\n", true)
        return false
    end
    -- clear the screen
    term.clear()
    return true
end

-- clear_screen_hint: clear screen command hit generator. Empty - no arguments other than help
local function clear_screen_hint()
    return {}
end

-- add the command to the list of available commands
COMMANDS["cls"] = {}
COMMANDS["cls"].callback    = clear_screen
COMMANDS["cls"].hint        = clear_screen_hint
COMMANDS["cls"].description = "Clears the screen"
-----------------------------------------------------------------------------------------------------------------

-- list_errors: list errors or show details of a selected error WIP
local function list_errors(...)
    local args, opts = shell.parse(...)
    -- if help is requested, provide it
    if opts["help"] then
        term.write("Function used to display errors stored in the error log...)\n\n", true)
        term.write("Syntax: list-errors\n", true)
        return false
    end
    return true
end

-- list_errors_hint: hint is the last error number (to quickly check the newest one) WIP
local function list_errors_hint()
    return {}
end

-- add the command to the list of available commands
COMMANDS["list-errors"] = {}
COMMANDS["list-errors"].callback    = list_errors
COMMANDS["list-errors"].hint        = list_errors_hint
COMMANDS["list-errors"].description = "Lists all errors stored in the error log"
-----------------------------------------------------------------------------------------------------------------

-- handleCommand: function that directly calls the input command, providing all the other text as its arguments
local function handleCommand(command, ...)
    -- if the input is a valid command, call it and return the result
    if type(COMMANDS[command]) == "table" then return COMMANDS[command].callback(...) end
    -- otherwise, tell the user that no such command exists
    write_error_text("Command not recognized\n")
    return false
end

-- splitCommandAndArguments: function that splits a single user-input string to separate words
local function splitCommandAndArguments(command)
    -- create empty table for the substrings
    local subStrings = {}
    -- iterate through all substrings
    for word in string.gmatch(command, COMMAND_MATCH_PATTERN) do
        -- adding them to the list
        table.insert(subStrings, word)
    end
    return subStrings
end

-- interpretCommand: function called when the user finishes inputting the command.
-- does not call the command directly - only splits it into words and sends it to the function calling the command
local function interpretCommand(command)
    -- if there is any input, remove the endline from the end of the string (some things break a little otherwise)
    if string.len(command) > 1 then
        return handleCommand(table.unpack(splitCommandAndArguments(string.sub(command, 1, -2))))
    end
    return false
end

-- hint: function called by term.read() to provide hints to the user
local function hint(line, linePosition)
    -- How it works:
    -- If the line is empty, hints are all the commands
    -- If the line is not empty and there is only 1 word, hints are all the commands which match what is already written
    -- If the line is not empty and there is at least 1 full word (proper command), hints depend on the command
    
    -- if input is empty, provide the list of all commands to cycle through
    if trimString(line) == "" then
        local hints = {}
        for command in pairs(COMMANDS) do table.insert(hints, command) end
        return hints
    end

    -- otherwise the fun begins...
    -- sanitize the edges by ensuring there is no more than one space at the end of the string
    -- COMMENTED OUT SINCE IT MIGHT NOT BE NECESSARY
    --if string.sub(line, -1, -1) == " " then 
    --    line = trimString(line) .. " "
    --end
    -- sanitize the centre by removing excess spaces
    --while string.find(line, "%s%s%s") ~= nil do line = string.gsub(line, "%s%s%s", "  ") end
    -- two spaces are ok, because the cursor might be in between them, but three or more spaces could cause issues
    -- the above also changes all other space types to a normal space

    -- create variables for:
    -- all the words in the input text
    local words = {}
    -- currently selected word by the cursor
    local selected_word = ""
    -- length of words iterated through (to find the selected one)
    local previous_words_total_length = 0
    -- position of the selected word in the words table
    local selected_word_position = 0
    
    -- iterate through all the words in the input
    for word in string.gmatch(line, COMMAND_MATCH_PATTERN) do
        -- while the total length of previously passed words is less than the current cursor position
        if previous_words_total_length < linePosition then
            -- set the selected word to current word
            selected_word = word
            -- update the selected word position
            selected_word_position = selected_word_position + 1
        end
        -- add the current word's length + 1 (for space) to the total length
        previous_words_total_length = previous_words_total_length + string.len(word) + 1
        -- add the word to the list of words
        table.insert(words, word)
    end

    -- create the hints table to hold the possible targets for the selected word
    local hints = {}
    -- if there is only 1 word in the input and the last symbol in the line is not an empty space or the word itself is not a valid command
    if #words == 1 and type(COMMANDS[selected_word]) ~= "table" then
        -- iterate through the available commands
        for command, table in pairs(COMMANDS) do
            -- check if the given command matches the current input
            if string.sub(command, 1, string.len(selected_word)) == selected_word then
                -- if so, add it to the list
                hints[#hints+1] = command
                --table.insert(hints, command)
            end
        end
    -- if there is more than 1 word in the line OR the last symbol in the line is an empty space AND the first word in the line is a valid command
    elseif type(COMMANDS[words[1]]) == "table" then
        -- call the command's hint function to get the hints list
        hints = COMMANDS[words[1]].hint(selected_word, line, linePosition)
    end

    -- create a table to store all the possible targets for the current line in the term
    -- (providing just the hints for currently selected word results in these hints replacing the entire input)
    local possible_targets = {}
    -- iterate through all the hints
    for i, hint in ipairs(hints) do
        -- initialize a string
        local possible_target = ""
        -- initialize position in the input
        local j = 1
        -- while the position is BEFORE the selected word
        while j < selected_word_position do
            -- stick the j-th word to the end of 'possible_target' string
            possible_target = possible_target..words[j].." "
            -- increase the counter
            j = j + 1
        end
        --if linePosition ~= string.len(line)+1 or string.sub(line, -1, -1) ~= " " then
        -- after we reach the selected word position, add the current hint from the list to the string
        possible_target = possible_target..hint.." "
        -- and increase the counter
        j = j + 1
        --end
        -- while there's more words after the selected one
        while j <= #words do
            -- add it to the string
            possible_target = possible_target..words[j].." "
            -- and increase the counter
            j = j + 1
        end
        -- remove the space at the end of the string
        if possible_target ~= "" then possible_target = string.sub(possible_target, 1, -2) end
        --if linePosition == string.len(line)+1 and string.sub(line, -1, -1) == " " then possible_target = possible_target.." "..hint end
        -- add the possible target to the list
        table.insert(possible_targets, possible_target)
    end
    -- return the list to the term.read function
    return possible_targets
end

-- NETWORK MESSAGE REACTIONS
-- ACK
NETWORK_CALLBACKS["HELLO"] = function (senderAddress, message)
    if message.device_type == "FIELD" then
        last_handshake_response_timestamp = computer.uptime()
        FIELDS[senderAddress] = {}

        -- add the field to the list by its network address
        FIELDS[senderAddress].crop      = message.crop
        FIELDS[senderAddress].status    = "INIT"
        FIELDS[senderAddress].name      = message.name

        -- add the field to the list by its crop type
        if type(FIELDS[message.crop]) == "table" then table.insert(FIELDS[message.crop], senderAddress)
        else
            FIELDS[message.crop] = {}
            table.insert(FIELDS[message.crop], senderAddress)
        end

        -- add the crop to the list of crops
        CROPS[message.crop] = true
        return true
    elseif message.device_type == "STATUS DISPLAY" then
        last_handshake_response_timestamp = computer.uptime()
        STATUS_DISPLAYS[senderAddress] = {}

        STATUS_DISPLAYS[senderAddress].status = "INIT"
        STATUS_DISPLAYS[senderAddress].name   = message.name
        return true
    else return false, "Hello message received from an unknown device type" end
end

NETWORK_CALLBACKS["ACK"] = function (senderAddress, message)
    local requestID = message.requestID

    -- check if we asked for anything
    if type(AWAITED_RESPONSES_QUEUE[senderAddress]) ~= "table"
    or type(AWAITED_RESPONSES_QUEUE[senderAddress][requestID]) ~= "table"
    or not AWAITED_RESPONSES_QUEUE[senderAddress][requestID].pending then return false, "ACK received without a pending request" end
    
    -- process the response if we did ask for it
    AWAITED_RESPONSES_QUEUE[senderAddress][requestID].pending = false

    if AWAITED_RESPONSES_QUEUE[senderAddress][requestID].requestType == REQUEST_TYPES.START_PRODUCTION then
        FIELDS[senderAddress].status = message.status
        if message.result == false then return false, "Field "..FIELDS[senderAddress].name.." producing "..FIELDS[senderAddress].crop.." failed to start production on request" end

    elseif AWAITED_RESPONSES_QUEUE[senderAddress][requestID].requestType == REQUEST_TYPES.STOP_PRODUCTION then
        FIELDS[senderAddress].status = message.status
        if message.result == false then return false, "Field "..FIELDS[senderAddress].name.." producing "..FIELDS[senderAddress].crop.." failed to stop production on request" end

    elseif AWAITED_RESPONSES_QUEUE[senderAddress][requestID].requestType == REQUEST_TYPES.UPDATE_STATUSES then
        return true

    elseif AWAITED_RESPONSES_QUEUE[senderAddress][requestID].requestType == REQUEST_TYPES.SHUTDOWN then
        last_shutdown_response_timestamp = computer.uptime()
        return true

    elseif AWAITED_RESPONSES_QUEUE[senderAddress][requestID].requestType == REQUEST_TYPES.HISTORIC_REQUEST then
        if type(AWAITED_RESPONSES_QUEUE[senderAddress][message.historicID]) ~= "table"
        or not AWAITED_RESPONSES_QUEUE[senderAddress][message.historicID].pending then return false, "Update received on non-existing historic request" end

        AWAITED_RESPONSES_QUEUE[senderAddress][message.historicID].pending = false
        if message.historicResult == false then return false, "Old request to "..AWAITED_RESPONSES_QUEUE[senderAddress][message.historicID].requestType.." sent to "..senderAddres.." failed" end

    else return false, "Incorrect request type in the awaited responses queue" end

    return true
end

-- EVENT LISTENER CALLBACKS
local function networkMessageCallback(eventType, receiverAddress, senderAddress, port, distance, ...)
    local args = {...}
    -- TODO: add whitelisting etc. if necessary

    local message = serialization.unserialize(args[1])
    if not type(NETWORK_CALLBACKS[message.type]) == "table" then return false end 
    local result, errMsg = NETWORK_CALLBACKS[message.type](senderAddress, message)
    if result then return true end
    table.insert(ERROR_LOG, {type = "Network Message Callback Error", message = errMsg, timestamp = computer.uptime()})
    ERROR_FLAG = true
    --write_error_text("Network Message Callback error: ")
    --term.write(errMsg)
    --term.write("\n")
    return false
end

-- INIT FUNCTIONS
local function broadcastWakeUpCall()
    return modem.broadcast(WAKE_UP_MESSAGE, WAKE_UP_PORT)
end

local function broadcastHandshake()
    return modem.broadcast(HANDSHAKE_MESSAGE, GENERAL_COMMS_PORT)
end

local function waitForHandshakeResponses()
    while computer.uptime() - last_handshake_response_timestamp < HANDSHAKE_RESPONSE_TIMEOUT do
        os.sleep(1)
    end
end

local function sleepAndPrintDots(seconds)
    for i=1, seconds, 1 do
        term.write(".")
        os.sleep(1)
    end
end

local function init()
    term.write("Script initialized!\n", true)
    term.write("Opening communication ports...\n")
    modem.open(GENERAL_COMMS_PORT)
    modem.open(WAKE_UP_PORT)
    modem.open(FIELD_COMMS_PORT)
    modem.open(STATUS_DISPLAY_COMMMS_PORT)
    term.write("Starting event listeners...\n")
    NetworkMessageEventListener = event.listen("modem message", networkMessageCallback)
    term.write("Waking up the farm...\n")
    broadcastWakeUpCall()
    term.write("Waiting 10 seconds to allow all the computers to wake up and initialize...\n")
    sleepAndPrintDots(10)
    term.write("Sending handshake to the network and waiting for responses...\n")
    broadcastHandshake()
    waitForHandshakeResponses()
    term.write("Timeout reached, all working fields and status displays should have responded by now...\n")

end
-- RUN LOOP
local function run()
    while running do
        write_start_caret()
        -- call term.read() to get the user input
        interpretCommand(term.read(COMMAND_HISTORY, true, hint))
    end
end

-- EXIT FUNCTIONS
local function broadcastShutdownRequest()
    for address, data in pairs(FIELDS) do
        -- FIELDS table is keyed by both the addresses and the crops, but we want to skip the crops
        if not CROPS[address] then
            if type(AWAITED_RESPONSES_QUEUE[address]) ~= "table" then AWAITED_RESPONSES_QUEUE[address] = {} end
            -- request ID the same as request type for the shutdown
            AWAITED_RESPONSES_QUEUE[address][REQUEST_TYPES.SHUTDOWN] = {
                pending = true,
                requestType = REQUEST_TYPES.SHUTDOWN,
                timestamp = computer.uptime()
            }
        end
    end
    return modem.broadcast(SHUTDOWN_MESSAGE, GENERAL_COMMS_PORT)
end

local function waitForShutdownRequestResponses()
    while computer.uptime() - last_shutdown_response_timestamp < SHUTDOWN_RESPONSE_TIMEOUT do
        os.sleep(1)
    end
end

local function cleanup()
    write_highlight_text("Script closing...\n")
    term.write("Sending shutdown request and waiting for responses...\n")
    broadcastShutdownRequest()
    waitForShutdownRequestResponses()
    term.write("Shutdown response timeout passed, assuming all network offline or unresponsive...")
    term.write("Disabling event listeners...")
    event.ignore("modem message", networkMessageCallback)
    term.write("Cleanup done, exiting the script...")
end

-- SCRIPT START
init()
run()
cleanup()
--SCRIPT END