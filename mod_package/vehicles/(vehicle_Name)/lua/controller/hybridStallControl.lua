local M = {}

M.type = "auxiliary"
M.defaultOrder = 1000

local installedWrapper

local function installHook()
    local original = guihooks.messageForSeatedPlayers

    if type(original) ~= "function" then
        return
    end

    if original == installedWrapper then
        return
    end

    local function wrapper(message, ttl, category, ...)
        local messageCategory = category

        if type(message) == "table" then
            messageCategory = message.category or category
        end

        -- Suppress engine stall notifications
        if messageCategory == "vehicle.engine.isStalling" then
            return
        end

        return original(message, ttl, category, ...)
    end

    local success, err = pcall(function()
        guihooks.messageForSeatedPlayers = wrapper
    end)

    if success and guihooks.messageForSeatedPlayers == wrapper then
        installedWrapper = wrapper
        log("I", "hybridStallControl", "Stall message filter installed")
    else
        log("W", "hybridStallControl", "Hook failed: " .. tostring(err))
    end
end

local function init()
end

M.init = init
M.initLastStage = installHook
M.resetLastStage = installHook

return M