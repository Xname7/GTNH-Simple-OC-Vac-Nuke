local component = require("component")
local event = require("event")
local sides = require("sides")
local gpu = component.gpu
local tp = component.transposer
local redstone = component.redstone
local batteryBuffer = component.gt_batterybuffer

-- This is the layout of the reactor. 1 = Coolant Cell, 0 = Fuel Rod
local layout1 = {1,0,0,0,1,0,0,1,0,
                 0,0,1,0,0,0,0,1,0,
                 1,0,0,0,0,1,0,0,0,
                 0,0,0,1,0,0,0,0,1,
                 0,1,0,0,0,0,1,0,0,
                 0,1,0,0,1,0,0,0,1}

SelectedLayout = layout1 -- Set this to select the layout you want to use. You can define multiple layouts and switch between them as needed.
MaxCoolantCellDamage = 90 -- Maximum damage a coolant cell can have before it is considered "spent" and needs to be replaced.
CoolantCellDamageHysterisisOnReplacement = 10 -- When any coolant cell get's replaced, additionally -10 damage cells outside default damage threshold will also get replaced
StoredEUPercentTurnOffThreshold = 90
StoredEUPercentTurnOnThreshold = 25
IsReactorRunning = false

local function LogInfo(message, color)
    color = color or 0x00FF00
    gpu.setForeground(color)
    local currentTime = os.date("%H:%M:%S")
    print("[" .. currentTime .. "] " .. message)
    gpu.setForeground(0xFFFFFF)
end

local function LogWarning(message)
    gpu.setForeground(0xFFFF00)
    local currentTime = os.date("%H:%M:%S")
    print("[" .. currentTime .. "] " .. message)
    gpu.setForeground(0xFFFFFF)
end

local function LogError(message)
    gpu.setForeground(0xFF0000)
    local currentTime = os.date("%H:%M:%S")
    print("[" .. currentTime .. "] " .. message)
    gpu.setForeground(0xFFFFFF)
end

local function GetInventorySide(name)
    for i = 0,5 do
        local invName = tp.getInventoryName(i)
        if invName ~= nil and string.find(invName, name) then
            return i
        end
    end
end

local function GetInventoryStacks(side)
    local stacks = tp.getAllStacks(side)
    return stacks.getAll(), stacks.count()
end

local function IsFuelRod(stackName) return string.find(stackName, "Rod") ~= nil or string.find(stackName, "rod") ~= nil end
local function IsCoolant(stackName) return string.find(stackName, "Coolant") ~= nil end
local function IsFuelRodSpent(stack) return string.find(stack.name, "depleted") ~= nil end
local function IsCoolantSpent(stack, damageHysterisis)
    damageHysterisis = damageHysterisis or 0
    return stack.damage >= (MaxCoolantCellDamage - damageHysterisis)
end

local function SetReactorState(enabled)
    if IsReactorRunning == enabled then return end
    IsReactorRunning = enabled
    if enabled then
        LogInfo("Reactor is now running.")
        redstone.setOutput(sides.top, 15)
    else
        LogInfo("Reactor is now disabled.")
        redstone.setOutput(sides.top, 0)
    end
end

local function GetReactorStatus(layout, reactorSide)
    local status = true
    local erroredSlots = {}
    local additionalReplacements = {} -- If other coolant cells are about to be spent, include them in replacement to avoid unnecessery downtime
    local requiresShutdown = false
    local stacks, count = GetInventoryStacks(reactorSide)

    if layout and stacks then
        if count ~= #layout then
            error("Reactor inventory size does not match layout size. Expected " .. #layout .. " but found " .. count)
        end
    else
        error("Layout or stacks is nil")
    end

    for k, expectedItem in pairs(layout) do
        local reactorSlot = k - 1
        if stacks[reactorSlot].name then
            local isCoolant = IsCoolant(stacks[reactorSlot].name)
            local isFuelRod = IsFuelRod(stacks[reactorSlot].name)

            if expectedItem == 1 then
                if isCoolant then
                    if IsCoolantSpent(stacks[reactorSlot]) then
                        LogError("Coolant Cell at index " .. reactorSlot .. " is spent")
                        table.insert(erroredSlots, k)
                        requiresShutdown = true -- Only spent coolant requires reactor shutdown
                    elseif IsCoolantSpent(stacks[reactorSlot], CoolantCellDamageHysterisisOnReplacement) then
                        table.insert(additionalReplacements, k)
                    end
                else
                    LogError("Expected Coolant Cell at index " .. reactorSlot .. ", but found " .. stacks[reactorSlot].name)
                    table.insert(erroredSlots, k)
                    requiresShutdown = true
                end
            elseif expectedItem == 0 then
                if isFuelRod then
                    if IsFuelRodSpent(stacks[reactorSlot]) then
                        LogError("Fuel Rod at index " .. reactorSlot .. " is spent")
                        table.insert(erroredSlots, k)
                    end
                else
                    LogError("Expected Fuel Rod at index " .. reactorSlot .. ", but found " .. stacks[reactorSlot].name)
                    table.insert(erroredSlots, k)
                    requiresShutdown = true
                end
            end
        else
            LogError("Stack at index " .. reactorSlot .. " is empty")
            table.insert(erroredSlots, k)
            requiresShutdown = true
        end
    end

    if #erroredSlots > 0 then
        status = false
        for _, slotNumber in ipairs(additionalReplacements) do
            LogWarning("Additionally replacing Coolant Cell at index " .. slotNumber)
            table.insert(erroredSlots, slotNumber)
            requiresShutdown = true
        end
    end

    return status, erroredSlots, requiresShutdown
end

local function UpdateSlots(layout, erroredSlots, reactorSide, chestSide)
    for _, slotNumber in ipairs(erroredSlots) do
        local chestInv, _ = GetInventoryStacks(chestSide)
        local reactorSlot = slotNumber
        local expectedItem = layout[slotNumber]

        if expectedItem == 1 then
            for chestSlot, stack in pairs(chestInv) do
                if stack.name and IsCoolant(stack.name) and not IsCoolantSpent(stack, CoolantCellDamageHysterisisOnReplacement) then
                    -- Reactor is off during coolant swap, no need to do anything
                    LogInfo("Swapping Coolant Cell in reactor slot " .. reactorSlot)
                    tp.transferItem(reactorSide, chestSide, 1, reactorSlot)
                    tp.transferItem(chestSide, reactorSide, 1, chestSlot + 1, reactorSlot)
                    break
                end
            end
        elseif expectedItem == 0 then
            for chestSlot, stack in pairs(chestInv) do
                if stack.name and IsFuelRod(stack.name) and not IsFuelRodSpent(stack) then
                    LogInfo("Swapping Fuel Rod in reactor slot " .. reactorSlot)
                    -- No check for success as fuel rods aren't critical for reactor to run
                    tp.transferItem(reactorSide, chestSide, 1, reactorSlot)
                    tp.transferItem(chestSide, reactorSide, 1, chestSlot + 1, reactorSlot)
                    break
                end
            end
        end
    end
end

local wasBufferFull = false

local function IsEUBufferFull()
    if batteryBuffer then
        local storedEU = 0
        local capacity = 0

        for i=1,16 do
            local eu, _ = batteryBuffer.getBatteryCharge(i)
            local max, _ = batteryBuffer.getMaxBatteryCharge(i)
            if eu == nil then break end
            storedEU = storedEU + eu
            capacity = capacity + max
        end

        local storedEUPercent = storedEU / capacity * 100

        if wasBufferFull then
            if storedEUPercent < StoredEUPercentTurnOnThreshold then
                LogInfo("[Battery] Reactor turn on threshold reached. Turning on reactor...", 0x0000FF)
                wasBufferFull = false
            end

            return wasBufferFull
        else
            if storedEUPercent > StoredEUPercentTurnOffThreshold then
                LogInfo("[Battery] Fully Charged. Turning off reactor...", 0x0000FF)
                wasBufferFull = true
            end

            return wasBufferFull
        end
    end

    return false
end

local function Main()
    if IsEUBufferFull() then
        SetReactorState(false)
        return
    end

    local success, status, erroredSlots, requiresShutdown = pcall(GetReactorStatus, SelectedLayout, GetInventorySide("Reactor"))

    if not success then
        SetReactorState(false)
        error("GetReactorStatus failed: " .. status)
    else
        if status then
            LogInfo("Reactor is in good condition. No need to update inventory.")
            SetReactorState(true)
        else
            LogError("Reactor's inventory does not match the expected layout. Updating inventory...")
            if requiresShutdown then SetReactorState(false) end
            UpdateSlots(SelectedLayout, erroredSlots, GetInventorySide("Reactor"), GetInventorySide("barrel"))
        end
    end
end

repeat Main() until event.pull(0.1, "interrupted")
SetReactorState(false)
