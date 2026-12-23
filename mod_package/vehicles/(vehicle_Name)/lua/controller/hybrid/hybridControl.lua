-- hybridControl.lua - hybrid supervisory control
-- by NZZ; state transitions and range-extender regulation updated 2026-11-14
-- https://github.com/NiZhaZi/Beamng_Hybrid_and_EV_Mod

-- BeamNG calls updateGFX(dt) to choose the drive state and publish control requests.
-- The engine, motor and gearbox devices use those requests when calculating torque.

local M = {}
local rpmToAV, avToRPM = 0.104719755, 9.549296596425384
local abs, min, max, exp = math.abs, math.min, math.max, math.exp
local proxyEngine, gearbox
local mainMotors, subMotors, motors, directMotors = {}, {}, {}, {}
local enableModes, modeLookup = {}, {}
local config = {}
local motorGearboxTypes = {eatGearbox = true, ectGearbox = true, edtGearbox = true, emtGearbox = true, estGearbox = true}
local validModes = {auto = true, electric = true, hybrid = true, fuel = true}
-- Each key is a selectable brake mode. Its value is the next mode in the button cycle.
local brakeModes = {onePedal = "CRBS", CRBS = "sport", sport = "onePedal"}
local hybridMode, brakeMode, edriveMode
local motorDirection, transmissionDirection = 0, 0
local ifMotorOn, ifGearMotorDrive, enhanceDrive = false, false, false
local startVelocity, connectVelocity, defaultSVelocity, defaultCVelocity
local velocityRangeBegin, velocityRangeEnd
local motorRatio1, motorRatio2
local autoModeStage, pendingStage, pendingTime, stageTime = 0, nil, 0, 0
local autoLowSOCRequested = false
local autoStartHysteresis, autoConnectHysteresis, autoSwitchDelay, autoMinStageTime
local lowSpeed, lowACC, ifLowSpeedActive, assistRequested
local AdvanceAWD, AdAWDDiffRPM, ondemandMaxRPM, ondemandReleaseRPM, AWDMultiplier
local awdActive, subDriveCoef = false, 0
local awdRiseRate, awdFallRate
local regenLevel, defaultRegenLevel = 3, 3
local ifComfortRegen, comfortRegenBegin, comfortRegenEnd
local ecrawlMode, crawlRPM, electricReverse, priusMode
local crawlControlMode, crawlSpeed
local crawlLimiters = {}
local REEVenable, REEVMode, lastTCMode = "off", nil
local REEVRPM, REEVRPMProtect, highEfficientRPM, REEVAV, reevTargetRPM
local reevRiseRate, reevFallRate, reevRampRate, reevThrottleRate, socFilterTime, socDeadband
local lastSOC, filteredSOCRate, reevThrottle = nil, 0, 0
local reevWasActive, ownsEngineLimiter = false, false
local lastEngineLimiterAV
local tcsMultiplier, starterTimer, lastEngineRequest = 1, 0, nil
local batteryName

local function clamp(value, low, high) return min(high, max(low, value)) end
local function approach(value, target, step)
    if value < target then return min(target, value + step) end
    return max(target, value - step)
end
local function ifMotorGearbox() return gearbox and motorGearboxTypes[gearbox.type] == true end

-- The selector takes priority over the gear index so a preselected gear in P or N
-- still gives zero drive direction. Forward and reverse are +1 and -1.
local function getTransmissionDirection()
    if not gearbox then return 0 end
    local mode = gearbox.mode
    if mode == "park" or mode == "neutral" or mode == "P" or mode == "N" then return 0 end
    if mode == "reverse" or mode == "R" then return -1 end
    local gear = gearbox.gearIndex or gearbox.gearRatio or 0
    return gear > 0 and 1 or (gear < 0 and -1 or 0)
end

-- Prefer the configured battery. Both electrics fallbacks are normalized to the same
-- charge fraction (0..1). A missing reading returns nil, distinct from an empty battery.
local function readSOC()
    local storage = energyStorage.getStorage(batteryName)
    if storage and type(storage.remainingRatio) == "number" then return clamp(storage.remainingRatio, 0, 1) end
    if type(electrics.values.remainingpower) == "number" then return clamp(electrics.values.remainingpower, 0, 1) end
    if type(electrics.values.evfuel) == "number" then return clamp(electrics.values.evfuel / 100, 0, 1) end
end

-- With REEV disabled, track low SOC across drive-mode changes so Auto can resume
-- a pending engine request. A missing SOC sample leaves the latch in its previous state.
local function updateAutoSOCRequest()
    if REEVenable then
        autoLowSOCRequested = false
    else
        -- Use the generator controller's engine-start threshold even when generation is off.
        local generator = rawget(_G, "powerGenerator")
        local threshold = generator and generator.getengineStartSOC and generator.getengineStartSOC()
        if type(threshold) ~= "number" then threshold = config.engineStartSOC or 20 end
        local soc = readSOC()
        if soc then
            -- engineStartSOC is in percent; readSOC returns a 0..1 ratio.
            -- Keep the request through the deadband, including its upper edge.
            if soc <= threshold / 100 then
                autoLowSOCRequested = true
            elseif soc > (threshold + 10) / 100 then
                autoLowSOCRequested = false
            end
        end
    end
    electrics.values.hybridAutoLowSOC = autoLowSOCRequested and 1 or 0
end

-- Drive logic requests the engine every frame. Only retry a start after the starter
-- releases and the retry interval expires.
local function engineMode(state)
    if not proxyEngine then return end
    if electrics.values.ignitionLevel ~= 2 then state = "off" end
    if state == "on" then
        if proxyEngine.isDisabled then return end
        if proxyEngine.ignitionCoef == 0 then proxyEngine:setIgnition(1) end
        if electrics.values.engineRunning ~= 1 and (proxyEngine.outputRPM or 0) <= (proxyEngine.idleRPM or 800) - 50
            and (proxyEngine.starterEngagedCoef or 0) <= 0 and starterTimer <= 0 then
            proxyEngine:activateStarter()
            starterTimer = max(0.1, config.starterRetryDelay or 0.75)
        end
    elseif lastEngineRequest ~= "off" or (proxyEngine.ignitionCoef or 0) > 0 or (proxyEngine.starterEngagedCoef or 0) > 0 then
        proxyEngine:setIgnition(0)
    end
    lastEngineRequest = state
end

-- on1 connects motorShaft devices at motorRatio1. on2 opens them at motorRatio2.
-- on3 uses motorRatio2 for electric drive and can reconnect the shaft for enhanced drive.
local function motorMode(state)
    local ratio, shaftMode
    if state == "on1" then
        ratio, shaftMode = motorRatio1, "connected"
    elseif state == "on2" or state == "on3" then
        local generator = rawget(_G, "powerGenerator")
        local enhanced = state == "on3" and ifMotorGearbox() and generator and generator.getEnhancedDrive and generator.getEnhancedDrive()
        ratio, shaftMode = motorRatio2, enhanced and "connected" or "disconnected"
    elseif state == "off" then
        ratio, shaftMode = 0, "connected"
    else
        return
    end
    for _, motor in ipairs(motors) do
        if motor.type == "motorShaft" then
            if motor.motorRatio ~= ratio then motor:setmotorRatio(ratio) end
            if motor.mode ~= shaftMode then motor:setMode(shaftMode) end
        end
    end
    ifMotorOn = state ~= "off"
end

-- Restart Auto stage timing only on a real mode change. The selected drive mode
-- stays "auto" throughout transitions between its electric and hybrid stages.
local function selectMode(mode, notify)
    if not modeLookup[mode] then
        if notify then guihooks.message(tostring(mode) .. " mode is not available.", 5, "") end
        return false
    end
    if hybridMode ~= mode then
        hybridMode = mode
        autoModeStage, pendingStage, pendingTime, stageTime = 0, nil, 0, 0
        if notify then guihooks.message("Switch to " .. mode .. " mode.", 5, "") end
    end
    electrics.values.hybridMode = mode
    return true
end

local function setMode(mode) return selectMode(mode, true) end
local function rollingMode(direction)
    if not direction or direction == 0 or #enableModes == 0 then return end
    local index = 1
    for i, mode in ipairs(enableModes) do if mode == hybridMode then index = i; break end end
    setMode(enableModes[(index - 1 + (direction > 0 and 1 or -1)) % #enableModes + 1])
end

local function changeRegen(change)
    regenLevel = clamp(regenLevel + change, 0, 5)
    guihooks.message("Energy Recovery Level is " .. regenLevel, 5, "")
end

local function switchBrakeMode(mode)
    mode = mode or brakeModes[brakeMode] or "onePedal"
    if not brakeModes[mode] then return false end
    brakeMode = mode
    gui.message({txt = brakeMode .. " mode on"}, 5, "", "")
    return true
end

local function setecrawlMode(value)
    if type(value) == "boolean" then ecrawlMode = value else ecrawlMode = not ecrawlMode end
    gui.message({txt = "E-Crawl " .. (ecrawlMode and "On" or "Off")}, 5, "", "")
end

local function setPartTimeDriveMode(mode)
    edriveMode = (mode == "partTime" or mode == "fullTime") and mode or "off"
    local text = edriveMode == "partTime" and "EV part-time drive on" or (edriveMode == "fullTime" and "EV full-time drive on" or "subMotors off")
    gui.message({txt = text}, 5, "", "")
end

local function enhanceDriveMode()
    if ifGearMotorDrive then
        enhanceDrive = not enhanceDrive
        guihooks.message(enhanceDrive and "Enhance Drive on" or "Enhance Drive off", 5, "")
    end
end

-- Key bindings supply a speed change in km/h. Move both thresholds together to
-- preserve the gap between starting the engine and connecting it.
local function changeAutoVelocity(amount)
    if amount then
        local gap = connectVelocity - startVelocity
        startVelocity = max(0, startVelocity + amount / 3.6)
        connectVelocity = startVelocity + gap
    else
        startVelocity, connectVelocity = defaultSVelocity, defaultCVelocity
    end
    guihooks.message("Engine Intervention Velocity is " .. math.floor(startVelocity * 3.6 + 0.5) .. " km/h", 5, "")
end

local function isElectricReverse()
    return electricReverse and transmissionDirection == -1 and hybridMode ~= "fuel"
end

-- Either low speed or low acceleration qualifies for forward-drive assist.
-- Between 70% and 80% throttle the previous request holds while that condition applies.
local function updateAssistRequest()
    local values = electrics.values
    local demand = clamp(input.throttle or values.throttle or 0, 0, 1)
    local low = abs(values.airspeed or 0) <= lowSpeed or abs(values.accXSmooth or 0) <= lowACC
    if not ifLowSpeedActive or isElectricReverse() or transmissionDirection <= 0 then
        assistRequested = false
    elseif demand > 0.8 and low then
        assistRequested = true
    elseif demand < 0.7 or not low then
        assistRequested = false
    end
end

local function engineReady()
    return proxyEngine and not proxyEngine.isDisabled and (electrics.values.engineRunning == 1
        or (proxyEngine.outputRPM or 0) >= (proxyEngine.idleRPM or 800) * 0.9)
end

-- Stage 0 means Auto has no active stage. Stage 1 allows electric traction and a
-- generator request. Stage 2 requests the engine with the hybrid clutch open.
-- Stage 3 requests engine coupling. The second return value can bypass the dwell timers.
local function chooseAutoStage()
    local speed = abs(electrics.values.airspeed or 0)
    -- Neutral, park and electric reverse take priority over low SOC and pedal demand.
    if isElectricReverse() or transmissionDirection == 0 then return 1, true end
    if autoLowSOCRequested or assistRequested then return 3, true end
    if autoModeStage == 0 then
        return speed >= connectVelocity and 3 or (speed >= startVelocity and 2 or 1), true
    elseif autoModeStage == 3 and speed >= connectVelocity - autoConnectHysteresis then
        return 3, false
    elseif speed >= connectVelocity then
        return 3, false
    elseif speed >= startVelocity or (autoModeStage >= 2 and speed >= max(0, startVelocity - autoStartHysteresis)) then
        return 2, false
    end
    return 1, false
end

local function updateAutoStage(dt)
    stageTime = stageTime + dt
    local wanted, immediate = chooseAutoStage()
    -- Keep the requested stage visible while engine readiness or timing delays the transition.
    electrics.values.hybridAutoRequestedStage = wanted
    -- Start the engine with the wheel-side motor shaft disconnected before engaging.
    if wanted == 3 and not engineReady() then wanted = 2 end
    if wanted == autoModeStage then
        pendingStage, pendingTime = nil, 0
    else
        -- pendingTime measures how long this candidate has persisted. stageTime
        -- measures time in the current stage, including time before the candidate appeared.
        if pendingStage ~= wanted then pendingStage, pendingTime = wanted, 0 end
        pendingTime = pendingTime + dt
        if immediate or (pendingTime >= autoSwitchDelay and stageTime >= autoMinStageTime) then
            autoModeStage, stageTime = wanted, 0
            pendingStage, pendingTime = nil, 0
        end
    end
end

local function updateDriveMode(dt)
    local values = electrics.values
    if modeLookup[values.hybridMode] and values.hybridMode ~= hybridMode then selectMode(values.hybridMode, false) end
    values.hybridMode = hybridMode
    local generatorOn = values.powerGeneratorMode == "on" and ifMotorGearbox()
    local engineState, motorState, connected = "off", "on3", false
    REEVMode = "off"
    values.electricReverse = isElectricReverse() and 1 or 0

    if values.ignitionLevel ~= 2 then
        autoModeStage = 0
        motorState = "off"
    elseif hybridMode == "fuel" then
        autoModeStage = 0
        engineState, motorState, connected = "on", "off", true
    elseif hybridMode == "hybrid" and not isElectricReverse() then
        autoModeStage = 0
        engineState, motorState, connected = "on", "on1", true
    else
        if hybridMode == "auto" then updateAutoStage(dt) else autoModeStage = 0 end
        if hybridMode == "auto" and autoModeStage >= 2 then
            engineState = "on"
            connected = autoModeStage == 3
            motorState = connected and "on1" or "on2"
        elseif generatorOn then
            -- Request range-extender operation during electric traction.
            -- updateRangeExtender applies the REEVenable gate to RPM regulation.
            REEVMode = "on"
            engineState, motorState = priusMode and "off" or "on", "on2"
        end
    end

    values.autoModeStage = autoModeStage
    if hybridMode ~= "auto" then values.hybridAutoRequestedStage = 0 end
    -- hybridClutch is the requested engagement fraction. A fully pressed clutch pedal opens it.
    values.hybridClutch = connected and (1 - clamp(values.clutch or 0, 0, 1)) or 0
    motorMode(motorState)
    engineMode(engineState)
end

local function updateMotorDirections()
    local values = electrics.values
    local speed = abs(values.airspeed or 0)
    local inRange = (not velocityRangeBegin or speed >= velocityRangeBegin) and (not velocityRangeEnd or speed <= velocityRangeEnd)
    if hybridMode == "auto" and speed <= connectVelocity then inRange = true end
    motorDirection = ifMotorOn and inRange and values.ignitionLevel == 2 and transmissionDirection or 0
    values.motorDirection = motorDirection
    values.gearName = gearbox and gearbox.mode or values.gearName
    -- motorDirection carries the signed direction. gearDirection carries the enhanced-drive flag.
    values.gearDirection = enhanceDrive and 1 or 0
    for _, motor in ipairs(motors) do
        if motor.type == "electricMotor" then motor.motorDirection = motorDirection end
    end
end

-- Another controller can replace the temporary limiter. Release it only while it
-- still holds the last value this controller wrote.
local function releaseEngineLimiter()
    if ownsEngineLimiter and proxyEngine and proxyEngine.tempRevLimiterAV == lastEngineLimiterAV then proxyEngine:resetTempRevLimiter() end
    ownsEngineLimiter = false
    lastEngineLimiterAV = nil
end

-- reevTargetRPM is the range extender's setpoint. REEVAV is the rate-limited
-- command sent to the engine in rad/s. The reevRPM signal reports that command in RPM.
local function updateRangeExtender(dt)
    local values = electrics.values
    local active = REEVenable and REEVMode == "on" and ifMotorGearbox() and proxyEngine ~= nil
    if active then
        local soc = readSOC()
        local ceiling = max(1, (proxyEngine.maxRPM or 6000) - REEVRPMProtect)
        local floor = min(ceiling, max(proxyEngine.idleRPM or 800, highEfficientRPM))
        -- Seed the filter on entry so SOC changes while the extender was off do not affect this run.
        if not reevWasActive then
            reevTargetRPM = clamp(max(REEVRPM, floor), floor, ceiling)
            REEVAV = clamp(REEVRPM, min(proxyEngine.idleRPM or 800, ceiling), ceiling) * rpmToAV
            lastSOC, filteredSOCRate, reevThrottle = soc, 0, 0
        end
        -- Filter the SOC change per second. Net discharge raises the RPM target,
        -- net charge lowers it, and small changes within the deadband leave it steady.
        if soc and lastSOC and dt > 0 then
            local rate = (soc - lastSOC) / dt
            local alpha = socFilterTime > 0 and (1 - exp(-dt / socFilterTime)) or 1
            filteredSOCRate = filteredSOCRate + (rate - filteredSOCRate) * alpha
            if filteredSOCRate < -socDeadband then
                reevTargetRPM = reevTargetRPM + reevRiseRate * dt
            elseif filteredSOCRate > socDeadband then
                reevTargetRPM = reevTargetRPM - reevFallRate * dt
            end
        end
        lastSOC = soc
        reevTargetRPM = clamp(reevTargetRPM, floor, ceiling)
        REEVAV = approach(REEVAV, reevTargetRPM * rpmToAV, reevRampRate * rpmToAV * dt)
        -- Apply the ceiling immediately if vehicle parameters change at runtime.
        REEVAV = min(REEVAV, ceiling * rpmToAV)
        proxyEngine:setTempRevLimiter(REEVAV)
        ownsEngineLimiter = true
        lastEngineLimiterAV = REEVAV
        -- Prius mode passes pedal demand through. Other REEV setups ramp toward full
        -- throttle and regulate engine speed with the temporary limiter above.
        reevThrottle = priusMode and clamp(values.throttle or 0, 0, 1) or approach(reevThrottle, 1, reevThrottleRate * dt)
        values.reevTargetRPM = reevTargetRPM
        values.reevRPM = REEVAV * avToRPM
        values.tcsActive2 = 0
        tcsMultiplier = 1
    else
        releaseEngineLimiter()
        lastSOC, filteredSOCRate = nil, 0
        -- On a vehicle with a motor gearbox, the engine also reads reevThrottle during
        -- normal driving. Start with pedal demand before applying slip reduction or EV cutoff.
        reevThrottle = clamp(values.throttle or 0, 0, 1)
        if ifMotorGearbox() and values.tcs == 0 and values.ignitionLevel == 2 then
            local wheelSpeed, airSpeed = abs(values.wheelspeed or 0) * 3.6, abs(values.airspeed or 0) * 3.6
            local slipping = wheelSpeed > 1 and airSpeed > 0.5 and wheelSpeed > airSpeed * 1.5
            tcsMultiplier = clamp(tcsMultiplier + (slipping and -1.2 or 0.6) * dt, 0.01, 1)
            reevThrottle = reevThrottle * tcsMultiplier
            values.tcsActive2 = slipping and 1 or 0
        else
            tcsMultiplier = 1
            values.tcsActive2 = 0
        end
        values.reevTargetRPM, values.reevRPM = 0, 0
        if values.ignitionLevel ~= 2 or (hybridMode == "electric") or (hybridMode == "auto" and autoModeStage == 1) or isElectricReverse() then
            reevThrottle = 0
        end
    end
    reevWasActive = active
    values.reevThrottle = reevThrottle
    values.reevmode = active and "on" or "off"
    local tractionControl = rawget(_G, "HybridTC")
    if tractionControl and tractionControl.updateMotor and lastTCMode ~= values.reevmode then
        tractionControl.updateMotor(values.reevmode)
        lastTCMode = values.reevmode
    end
end

local function getAverageMotorRPM(list)
    if #list == 0 then return 0 end
    local rpm = 0
    for _, motor in ipairs(list) do rpm = rpm + (motor.outputAV1 or 0) * avToRPM end
    return rpm / #list
end

-- Part-time AWD compares average shaft RPM after scaling the secondary axle by
-- AWDMultiplier. The lower release threshold keeps small RPM changes from cycling AWD.
local function updateAWD(dt)
    local values = electrics.values
    local difference = abs(getAverageMotorRPM(mainMotors) - getAverageMotorRPM(subMotors) * AWDMultiplier)
    if edriveMode == "fullTime" then
        awdActive = true
    elseif edriveMode ~= "partTime" or #subMotors == 0 then
        awdActive = false
    elseif assistRequested or difference >= ondemandMaxRPM then
        awdActive = true
    elseif difference <= ondemandReleaseRPM then
        awdActive = false
    end
    subDriveCoef = approach(subDriveCoef, awdActive and 1 or 0, (awdActive and awdRiseRate or awdFallRate) * dt)
    local throttle = motorDirection ~= 0 and clamp(values.throttle or 0, 0, 1) or 0
    values.subThrottle = throttle * subDriveCoef
    values.subThrottle1, values.subThrottle2 = values.subThrottle, values.subThrottle
    if AdvanceAWD and #subMotors == 2 then
        -- subMotorNames order defines left then right. Cut throttle on the faster side.
        local left = abs((subMotors[1].outputAV1 or 0) * avToRPM)
        local right = abs((subMotors[2].outputAV1 or 0) * avToRPM)
        if left - right >= AdAWDDiffRPM then values.subThrottle1 = 0
        elseif right - left >= AdAWDDiffRPM then values.subThrottle2 = 0 end
    end
end

-- Each entry records the limiter set for that motor, so a newer setting survives cleanup.
local function releaseCrawlLimiters()
    for motor, limit in pairs(crawlLimiters) do
        if motor.tempRevLimiterAV == limit then motor:resetTempRevLimiter() end
    end
    crawlLimiters = {}
end

-- Both return values use rad/s in shaft-RPM mode and m/s in road-speed mode.
local function getCrawlSpeedAndLimit()
    if crawlControlMode == "rpm" then
        local fastestAV = 0
        for _, motor in ipairs(mainMotors) do fastestAV = max(fastestAV, abs(motor.outputAV1 or 0)) end
        return fastestAV, crawlRPM * rpmToAV
    end
    -- Road-speed control avoids dependence on final-drive ratio and tire size.
    -- Check both signals so wheelspin or a locked wheel cannot request more drive.
    local values = electrics.values
    local speed
    if type(values.wheelspeed) == "number" then speed = abs(values.wheelspeed) end
    if type(values.airspeed) == "number" then speed = max(speed or 0, abs(values.airspeed)) end
    return speed, crawlSpeed
end

-- Crawl takes over mainThrottle with both pedals released. Its command tapers over
-- the final 20% of the target speed. updateRegen uses the returned active flag.
local function updateCrawl()
    local values = electrics.values
    local speed, limit = getCrawlSpeedAndLimit()
    local active = ecrawlMode and limit > 0 and speed ~= nil and #mainMotors > 0 and motorDirection ~= 0
        and (input.throttle or 0) == 0 and (values.brake or 0) <= 0
    local crawlThrottle = 0
    for _, motor in ipairs(mainMotors) do motor.electricsThrottleName = "mainThrottle" end
    if (not active or crawlControlMode ~= "rpm") and next(crawlLimiters) then releaseCrawlLimiters() end
    if active then
        if crawlControlMode == "rpm" then
            for _, motor in ipairs(mainMotors) do
                if motor.setTempRevLimiter then
                    if motor.tempRevLimiterAV ~= limit then motor:setTempRevLimiter(limit) end
                    crawlLimiters[motor] = limit
                end
            end
        end
        -- Absolute speed gives the same taper and cutoff in forward and reverse.
        -- Do not impose the legacy 25 RPM shaft limiter in road-speed mode.
        crawlThrottle = clamp((limit - speed) / max(limit * 0.2, 1e-6), 0, 1)
    end
    values.mainThrottle = motorDirection ~= 0 and (active and crawlThrottle or clamp(values.throttle or 0, 0, 1)) or 0
    return active
end

-- At or below the comfort threshold, scale regen with shaft RPM and use
-- comfortRegenEnd as the minimum fraction of the cap.
local function regenFactor(motor)
    if not ifComfortRegen then return 1 end
    local fraction = abs(motor.outputAV1 or 0) * avToRPM / max(1, motor.maxRPM or 1)
    if fraction > comfortRegenBegin then return 1 end
    return max(comfortRegenEnd, fraction)
end

-- Calculate a regen cap from each motor's saved baseline, then apply the selected
-- brake mode. Secondary motors yield their regen request during throttle or crawl.
local function updateRegen(crawling)
    for _, motor in ipairs(mainMotors) do motor.wantedRegenTorque1 = motor.originalRegenTorque * regenFactor(motor) * regenLevel end
    for _, motor in ipairs(subMotors) do
        motor.wantedRegenTorque1 = ((electrics.values.throttle or 0) > 0 or crawling) and 0 or motor.originalRegenTorque * regenFactor(motor) * regenLevel
    end
    local brake = clamp(input.brake or 0, 0, 1)
    for _, motor in ipairs(motors) do
        local wanted = motor.wantedRegenTorque1 or 0
        motor.maxWantedRegenTorque = brakeMode == "sport" and wanted * brake or (brakeMode == "CRBS" and wanted * min(1, brake * 2) or wanted)
    end
    -- CRBS reaches the requested regen cap at half pedal. Above that point, the
    -- remaining pedal travel maps to the full 0..1 service-brake request.
    if brakeMode == "CRBS" and brake > 0.5 and #motors > 0 then electrics.values.brake = (brake - 0.5) * 2 end
end

-- Stage selection consumes this frame's SOC and assist requests. Compute motor
-- direction before AWD and crawl, then pass the crawl result into regen blending.
local function updateGFX(dt)
    dt = max(0, dt or 0)
    starterTimer = max(0, starterTimer - dt)
    transmissionDirection = getTransmissionDirection()
    updateAutoSOCRequest()
    updateAssistRequest()
    updateDriveMode(dt)
    updateMotorDirections()
    updateRangeExtender(dt)
    updateAWD(dt)
    local crawling = updateCrawl()
    updateRegen(crawling)
end

local function collectMotors(names)
    local result, seen = {}, {}
    for _, name in ipairs(names or {}) do
        local motor = powertrain.getDevice(name)
        if motor and not seen[motor] then
            seen[motor] = true
            -- Save the baseline before reset clears the working cap. Reuse it
            -- when the same device appears in another group.
            motor.originalRegenTorque = motor.originalRegenTorque or motor.maxWantedRegenTorque or 0
            motor.wantedRegenTorque1 = 0
            result[#result + 1] = motor
        end
    end
    return result
end

local function defaultMode()
    if modeLookup[config.defaultMode] then return config.defaultMode end
    return modeLookup.hybrid and "hybrid" or enableModes[1]
end

-- Reset operates on the devices collected during init. Release owned limiters
-- and clear pending requests before publishing the initial control signals.
local function reset(jbeamData)
    config = jbeamData or config
    REEVenable = config.REEVenable ~= false
    autoLowSOCRequested = false
    releaseEngineLimiter()
    releaseCrawlLimiters()
    defaultRegenLevel = clamp(config.defaultRegenLevel or 3, 0, 5)
    regenLevel = defaultRegenLevel
    brakeMode = brakeModes[config.defaultBrakeMode] and config.defaultBrakeMode or "onePedal"
    edriveMode = config.defaultEAWDMode or "partTime"
    AdvanceAWD = config.AdvanceAWD == true and #subMotors == 2
    ifComfortRegen = config.ifComfortRegen ~= false
    ecrawlMode = config.ecrawlMode == true
    ifGearMotorDrive = config.ifGearMotorDrive == true and ifMotorGearbox()
    enhanceDrive, ifMotorOn, assistRequested, awdActive = false, false, false, false
    motorDirection, transmissionDirection, subDriveCoef = 0, 0, 0
    autoModeStage, pendingStage, pendingTime, stageTime = 0, nil, 0, 0
    startVelocity, connectVelocity = defaultSVelocity, defaultCVelocity
    REEVMode, lastTCMode, reevWasActive = "off", nil, false
    REEVAV, reevTargetRPM = REEVRPM * rpmToAV, REEVRPM
    lastSOC, filteredSOCRate, reevThrottle = nil, 0, 0
    tcsMultiplier, starterTimer, lastEngineRequest = 1, 0, nil
    for _, motor in ipairs(motors) do motor.wantedRegenTorque1, motor.maxWantedRegenTorque = 0, 0 end
    for _, motor in ipairs(directMotors) do motor.wantedRegenTorque1, motor.maxWantedRegenTorque = 0, 0 end
    for _, motor in ipairs(mainMotors) do motor.electricsThrottleName = "mainThrottle" end
    for index, motor in ipairs(subMotors) do motor.electricsThrottleName = AdvanceAWD and ("subThrottle" .. index) or "subThrottle" end
    local values = electrics.values
    values.motorDirection, values.gearDirection, values.electricReverse = 0, 0, 0
    values.mainThrottle, values.subThrottle, values.subThrottle1, values.subThrottle2 = 0, 0, 0, 0
    values.reevThrottle, values.reevmode, values.autoModeStage, values.hybridClutch = 0, "off", 0, 0
    values.reevTargetRPM, values.reevRPM, values.tcsActive2, values.hybridAutoRequestedStage = 0, 0, 0, 0
    values.hybridAutoLowSOC = 0
    hybridMode = nil
    selectMode(defaultMode(), false)
end

local function init(jbeamData)
    config = jbeamData or {}
    proxyEngine, gearbox = powertrain.getDevice("mainEngine"), powertrain.getDevice("gearbox")
    enableModes, modeLookup = {}, {}
    for _, key in ipairs({"electricMode", "autoMode", "hybridMode", "fuelMode"}) do
        local mode = config[key]
        if validModes[mode] and not modeLookup[mode] then
            enableModes[#enableModes + 1], modeLookup[mode] = mode, true
        end
    end
    if #enableModes == 0 then enableModes, modeLookup = {"hybrid"}, {hybrid = true} end
    -- These JBeam thresholds are in km/h. Convert to m/s for comparisons with airspeed.
    local startKph = max(0, config.startVelocity or 36)
    local connectKph = max(startKph + 0.1, config.connectVelocity or (startKph + 5))
    defaultSVelocity, defaultCVelocity = startKph / 3.6, connectKph / 3.6
    velocityRangeBegin = config.velocityRangeBegin and config.velocityRangeBegin / 3.6
    velocityRangeEnd = (config.velocityRangeEnd or config.velocityRangEnd)
    velocityRangeEnd = velocityRangeEnd and velocityRangeEnd / 3.6
    motorRatio1, motorRatio2 = config.motorRatio1 or 1, config.motorRatio2 or 1
    autoStartHysteresis = max(0, config.autoStartHysteresis or 5) / 3.6
    autoConnectHysteresis = min(max(0, config.autoConnectHysteresis or 2) / 3.6, defaultCVelocity - defaultSVelocity)
    autoSwitchDelay, autoMinStageTime = max(0, config.autoSwitchDelay or 0.3), max(0, config.autoMinStageTime or 0.5)
    lowSpeed, lowACC = max(0, config.lowSpeed or 0.08) / 3.6, max(0, config.lowACC or 2)
    ifLowSpeedActive = config.ifLowSpeedActive == true
    AdAWDDiffRPM = max(0, config.AdAWDDiffRPM or 250)
    ondemandMaxRPM = max(0, config.ondemandMaxRPM or 50)
    ondemandReleaseRPM = clamp(config.ondemandReleaseRPM or ondemandMaxRPM * 0.7, 0, ondemandMaxRPM)
    AWDMultiplier = config.AWDMultiplier or 1
    awdRiseRate, awdFallRate = max(0.01, config.awdRiseRate or 5), max(0.01, config.awdFallRate or 8)
    comfortRegenEnd = clamp(config.comfortRegenEnd or 0.15, 0, 1)
    -- Existing JBeam files use the spellings comfortRegenBegine and highEfficentRPM.
    comfortRegenBegin = clamp(config.comfortRegenBegine or 0.75, comfortRegenEnd, 1)
    crawlRPM = max(0, config.crawlRPM or 25)
    crawlControlMode = config.crawlControlMode == "rpm" and "rpm" or "speed"
    -- Preserve an old explicit zero/off setting unless a road-speed target is supplied.
    crawlSpeed = max(0, config.crawlSpeedKph or (config.crawlRPM == 0 and 0 or 5)) / 3.6
    electricReverse, priusMode = config.electricReverse ~= false, config.priusMode == true
    REEVRPM, REEVRPMProtect = max(1, config.REEVRPM or 3000), max(0, config.REEVRPMProtect or 0)
    highEfficientRPM = max(0, config.highEfficentRPM or 3500)
    reevRiseRate, reevFallRate = max(0, config.REEVRPMRiseRate or 120), max(0, config.REEVRPMFallRate or 120)
    reevRampRate, reevThrottleRate = max(1, config.REEVRPMRampRate or 600), max(0.01, config.REEVThrottleRiseRate or 2)
    -- Convert the SOC deadband from percentage points per second to a fraction per second.
    socFilterTime, socDeadband = max(0, config.REEVSOCFilterTime or 0.5), max(0, config.REEVSOCDeadband or 0.001) / 100
    batteryName = config.energyStorage or "mainBattery"
    if proxyEngine and ifMotorGearbox() then proxyEngine.electricsThrottleName = "reevThrottle" end
    -- Crawl reads the main group. AWD compares the main and secondary groups.
    -- motorNames lists the devices that receive the final regen caps each frame.
    mainMotors = collectMotors(config.mainMotorNames or {"mainMotor"})
    subMotors = collectMotors(config.subMotorNames or {"subMotor"})
    motors = collectMotors(config.motorNames)
    if #mainMotors == 0 and #subMotors == 0 then mainMotors = motors end
    directMotors = collectMotors(config.directMotorNames)
    reset(config)
end

local function initSecondStage() selectMode(defaultMode(), false) end
-- Other controllers can set AWD, regen level or drive mode directly through this entry point.
local function setParameters(parameters)
    if parameters.awd then edriveMode = parameters.awd end
    if type(parameters.regen) == "number" then regenLevel = clamp(parameters.regen, 0, 5) end
    if parameters.hybridMode then setMode(parameters.hybridMode) end
end

M.setMode = setMode
M.setPartTimeDriveMode = setPartTimeDriveMode
M.rollingMode = rollingMode
M.setecrawlMode = setecrawlMode
M.switchBrakeMode = switchBrakeMode
M.reduceRegen = function() changeRegen(-1) end
M.enhanceRegen = function() changeRegen(1) end
M.getRegenLevel = function() return regenLevel end
M.changeAutoVelocity = changeAutoVelocity
M.enhanceDriveMode = enhanceDriveMode
M.init = init
M.initSecondStage = initSecondStage
M.reset = reset
M.onInit = function() end
M.onReset = reset
M.setParameters = setParameters
M.new = function() end
M.updateGFX = updateGFX

rawset(_G, "hybridControl", M)
return M
