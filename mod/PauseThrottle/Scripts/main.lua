-- PauseThrottle: caps the frame rate while the game is paused.
--
-- A paused game still draws every frame (the scene behind the menu, the menu itself), and with
-- VSync off and no frame limit it draws them as fast as the machine allows, at full CPU/GPU
-- load for a picture that doesn't change.
--
-- v1 set t.MaxFPS only; pausing was detected but usage didn't change. The engine ignores
-- t.MaxFPS when it runs on a custom time step, and the game ships one (T5CustomFixedFrameRate,
-- with its own FrameRate). So while paused this mod caps every limiter it finds:
--   * the engine's custom time step (FrameRate, and bShouldBlock so it sleeps between frames)
--   * the engine's fixed frame rate, if that is on
--   * t.MaxFPS
-- and puts each back on resume. It also logs the measured frame rate before and after.

local UEHelpers = require("UEHelpers")

local PAUSED_FPS = 30
local CHECK_MS = 250
local MEASURE_AFTER_SECONDS = 2.0

local function log(msg) print("[PauseThrottle] " .. tostring(msg) .. "\n") end
local function valid(o) return o ~= nil and o.IsValid and o:IsValid() end

local pcCache = nil
local function world()
    -- UEHelpers.GetPlayerController scans every object, so only call it when the cached one is gone.
    if not valid(pcCache) then pcCache = UEHelpers.GetPlayerController() end
    if not valid(pcCache) then return nil end
    local w = pcCache:GetWorld()
    return valid(w) and w or nil
end

local function isPaused(w)
    local gs = UEHelpers.GetGameplayStatics()
    local ok, paused = pcall(function() return gs:IsGamePaused(w) end)
    if ok and paused then return true, "paused" end
    local okD, dilation = pcall(function() return gs:GetGlobalTimeDilation(w) end)
    if okD and type(dilation) == "number" and dilation < 0.01 then return true, "time stopped" end
    return false
end

---------------------------------------------------------------------------------------------
-- Frame rate measurement: a 1 ms game-thread loop runs at most once per frame, so its run count
-- per second is the frame rate (or close to it).

local frames, windowStart, measured = 0, os.clock(), nil
local function countFrame() frames = frames + 1 end
local function updateMeasure()
    local now = os.clock()
    if now - windowStart >= 1.0 then
        measured = frames / (now - windowStart)
        frames, windowStart = 0, now
    end
end
local function fpsText() return measured and string.format("%.0f fps", measured) or "? fps" end

---------------------------------------------------------------------------------------------
-- Limiters

local function cvar()
    local ok, v = pcall(function() return UEHelpers.GetKismetSystemLibrary():GetConsoleVariableFloatValue("t.MaxFPS") end)
    return ok and v or nil
end
local function setCvar(w, v)
    UEHelpers.GetKismetSystemLibrary():ExecuteConsoleCommand(w, string.format("t.MaxFPS %g", v), nil)
end

local function readRate(cts)
    local ok, n, d = pcall(function() return cts.FrameRate.Numerator, cts.FrameRate.Denominator end)
    if ok then return n, d end
    return nil
end
local function writeRate(cts, n, d)
    pcall(function() cts.FrameRate.Numerator = n cts.FrameRate.Denominator = d end)
    local rn, rd = readRate(cts)
    if rn ~= n or rd ~= d then
        pcall(function() cts.FrameRate = { Numerator = n, Denominator = d } end)
    end
    rn, rd = readRate(cts)
    return rn == n and rd == d
end

local saved = nil -- what we changed, to put back; nil while nothing is changed
local measureAt = nil

local function cap(w, why)
    local engine = UEHelpers.GetEngine()
    local s, notes = {}, {}

    local cts = valid(engine) and engine.CustomTimeStep or nil
    if valid(cts) then
        local n, d = readRate(cts)
        local name = cts:GetClass():GetFName():ToString()
        if n and d and d ~= 0 then
            local block = nil
            pcall(function() block = cts.bShouldBlock end)
            s.cts, s.ctsRate, s.ctsBlock = cts, { n, d }, block
            local ok = writeRate(cts, PAUSED_FPS, 1)
            pcall(function() cts.bShouldBlock = true end)
            table.insert(notes, string.format("time step %s %g fps (block %s) -> %s", name, n / d,
                tostring(block), ok and (PAUSED_FPS .. " fps") or "NOT changed"))
        else
            table.insert(notes, "time step " .. name .. " (no frame rate field)")
        end
    else
        table.insert(notes, "no custom time step")
    end

    if valid(engine) then
        local okF, fixed = pcall(function() return engine.bUseFixedFrameRate end)
        local okS, smooth = pcall(function() return engine.bSmoothFrameRate end)
        if okF and fixed then
            s.fixed = engine.FixedFrameRate
            pcall(function() engine.FixedFrameRate = PAUSED_FPS end)
            table.insert(notes, string.format("fixed frame rate %g -> %g", s.fixed, engine.FixedFrameRate))
        end
        table.insert(notes, "fixed " .. tostring(okF and fixed) .. ", smooth " .. tostring(okS and smooth))
    end

    local before = cvar() or 0
    s.cvar = before
    setCvar(w, PAUSED_FPS)
    table.insert(notes, string.format("t.MaxFPS %s -> %s", tostring(before), tostring(cvar())))

    saved = s
    measureAt = os.clock() + MEASURE_AFTER_SECONDS
    log(string.format("%s (running at %s): %s", why, fpsText(), table.concat(notes, "; ")))
end

local function uncap(w)
    local s = saved
    saved, measureAt = nil, nil
    if valid(s.cts) then
        writeRate(s.cts, s.ctsRate[1], s.ctsRate[2])
        if s.ctsBlock ~= nil then pcall(function() s.cts.bShouldBlock = s.ctsBlock end) end
    end
    if s.fixed then pcall(function() UEHelpers.GetEngine().FixedFrameRate = s.fixed end) end
    setCvar(w, s.cvar)
    log("resumed: limits put back (paused at " .. fpsText() .. ")")
end

local busy = false
local function tick()
    if busy then return end
    busy = true
    local ok, err = pcall(function()
        updateMeasure()
        local w = world()
        if not w then return end
        local paused, why = isPaused(w)
        if paused and not saved then
            cap(w, why)
        elseif not paused and saved then
            uncap(w)
        elseif saved and measureAt and os.clock() >= measureAt then
            measureAt = nil
            log("paused, now running at " .. fpsText())
        end
    end)
    busy = false
    if not ok then log("error: " .. tostring(err)) end
end

if LoopInGameThreadWithDelay then
    LoopInGameThreadWithDelay(1, countFrame)
    LoopInGameThreadWithDelay(CHECK_MS, tick)
else
    LoopAsync(CHECK_MS, function() ExecuteInGameThread(tick) return false end)
end
log("loaded: frame rate is capped at " .. PAUSED_FPS .. " while the game is paused")
