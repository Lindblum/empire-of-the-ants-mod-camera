-- FirstPersonCamera: adds a first-person step to the "Camera distance" toggle of the player ant.
--
-- The game's camera (UPlayerCameraController) has three distance presets, ArmLength1-3, and
-- cycles through them in native code when IA_PlayerLookatDist is pressed (C, or clicking the
-- left stick). That cycle can't be extended, so this mod runs its own cycle on top of it: it
-- watches the same keys and, on each press, writes the distance it wants into all three presets,
-- so wherever the game's cycle lands, the camera goes there. Its cycle is the game's three
-- distances in ascending order, with a first-person step before the closest one.
--
-- First person = a near-zero arm (the camera sits at the camera pivot above the ant), with the
-- ant's own model hidden, viewed through a head camera carried by the ant so the view follows
-- its orientation on any surface (see "Head camera").

local UEHelpers = require("UEHelpers")

local KEYS = { "C", "Gamepad_LeftThumbstick" } -- the game's default bindings for Camera distance
local POLL_MS = 30
local FP_ARM = 5             -- arm length in first person (0 might upset the camera's maths)
local FP_FOCUS = 0.0         -- focus offset in first person (depth of field)
local FP_HIDE_DISTANCE = 100000.0 -- hide the ant's model whenever the camera is closer than this
local HEAD_CAMERA = true     -- in first person, view from a camera carried by the ant (see below)
local TURN_LAG_SPEED = 10.0  -- how fast the view eases to each new direction (higher = snappier)
local MOVE_LAG_SPEED = 10.0  -- same for its position, smoothing the body's bob (0 = none)
local TILT_SMOOTH_SECONDS = 0.4 -- how slowly the view follows the ant tilting onto a new surface
local FLAT_DEGREES = 10.0    -- surfaces tilted less than this count as level: no roll from bumps
local FLIP_CONTROLS = true   -- upside down, swap turn / look up-down to match the view
local ZOOM_OUT_SPEED = 600.0 -- the game's zoom-out speed is 200 (zoom-in 600); nil keeps the game's
local FLIP_STRAFE = false    -- also swap strafe: OFF, its input rebuild is the suspect in two crashes
local FLIP_BELOW, UNFLIP_ABOVE = -0.35, -0.15 -- ant up Z: flip below, unflip above (hysteresis)
local PITCH_OFFSET = 0.0     -- degrees added to the look pitch (+ = look further up)
local EYE_FORWARD = 0.7      -- eye position: fraction of the half body length in front of centre
local EYE_UP = 0.8           -- and fraction of the half body height above centre
local BLEND_SECONDS = 0.25   -- view blend when switching in and out of first person

local function log(msg) print("[FirstPersonCamera] " .. tostring(msg) .. "\n") end
local function valid(o) return o ~= nil and o.IsValid and o:IsValid() end

local state = {
    ctrl = nil, addr = nil,  -- the camera controller we manage, and its address
    original = nil,          -- its own settings, read before we change anything
    cycle = nil,             -- list of { arm, focus, fp }
    index = nil,             -- where we are in the cycle (nil until the first press)
    down = {},               -- key -> held last poll
}

-- UEHelpers.GetPlayerController and FindAllOf scan every object in the game: keep what was
-- found, and search for a missing camera at most every SEARCH_SECONDS.
local SEARCH_SECONDS = 1.0
local cache = { pc = nil, searchedAt = -100 }
local function playerController()
    if not valid(cache.pc) then cache.pc = UEHelpers.GetPlayerController() end
    return valid(cache.pc) and cache.pc or nil
end

local function pawnCamera(pc)
    local pawn = pc.Pawn
    if not valid(pawn) then return nil end
    local now = os.clock()
    if now - cache.searchedAt < SEARCH_SECONDS then return nil end
    cache.searchedAt = now
    local list = FindAllOf("PlayerCameraController")
    if not list then return nil end
    for _, c in ipairs(list) do
        if valid(c) then
            local ok, owner = pcall(function() return c:GetOwner() end)
            if ok and valid(owner) and owner:GetAddress() == pawn:GetAddress() then return c end
        end
    end
    return nil
end

-- The camera's own settings. If the mod is reloaded while in first person, the camera still has
-- our first-person values, so the real ones are kept in a shared variable that survives reloads
-- (with the game's known distances as the last resort).
local SHARED_KEY = "FirstPersonCamera_original"
local DEFAULT_ARMS = { 150, 300, 500 }
local function serialize(o)
    return string.format("%d,%d,%d,%g,%g,%g,%g,%s", o.arm[1], o.arm[2], o.arm[3],
        o.focus[1], o.focus[2], o.focus[3], o.hideDistance, tostring(o.hideWhenClose))
end
local function deserialize(s)
    local v = {}
    for x in tostring(s):gmatch("[^,]+") do table.insert(v, x) end
    if #v ~= 8 then return nil end
    return { arm = { tonumber(v[1]), tonumber(v[2]), tonumber(v[3]) },
             focus = { tonumber(v[4]), tonumber(v[5]), tonumber(v[6]) },
             hideDistance = tonumber(v[7]), hideWhenClose = v[8] == "true" }
end

local function readOriginal(c)
    local o = { arm = {}, focus = {} }
    for i = 1, 3 do
        o.arm[i] = c["ArmLength" .. i]
        o.focus[i] = c["FocusOffset" .. i]
    end
    o.hideDistance = c.PlayerModelHideDistance
    o.hideWhenClose = c.HidePawnWhenTooClose
    -- The mod always writes the same distance into all three presets; the game's own differ.
    local ours = o.arm[1] == o.arm[2] and o.arm[2] == o.arm[3]
    if ours then
        local saved
        pcall(function() saved = deserialize(ModRef:GetSharedVariable(SHARED_KEY)) end)
        if saved then
            log("camera still had first-person settings; using the saved originals")
            return saved
        end
        log("camera still had first-person settings; using the game's default distances")
        o.arm = { DEFAULT_ARMS[1], DEFAULT_ARMS[2], DEFAULT_ARMS[3] }
        o.hideDistance, o.hideWhenClose = 0.0, true
        return o
    end
    pcall(function() ModRef:SetSharedVariable(SHARED_KEY, serialize(o)) end)
    return o
end

local function buildCycle(o)
    -- Nearest to farthest, like the game's own presets (150 -> 300 -> 500), first person first.
    local cycle = {}
    for i = 1, 3 do table.insert(cycle, { arm = o.arm[i], focus = o.focus[i] }) end
    table.sort(cycle, function(a, b) return a.arm < b.arm end)
    table.insert(cycle, 1, { arm = FP_ARM, focus = FP_FOCUS, fp = true })
    return cycle
end

local function describe(cycle)
    local parts = {}
    for _, s in ipairs(cycle) do table.insert(parts, s.fp and "first person" or tostring(s.arm)) end
    return table.concat(parts, " -> ")
end

-- Adopt the camera controller of the current pawn (a new one after level loads or respawns).
local function adopt()
    local pc = playerController()
    if not pc then return nil, nil end
    if valid(state.ctrl) and valid(pc.Pawn) then
        local ok, same = pcall(function() return state.ctrl:GetOwner():GetAddress() == pc.Pawn:GetAddress() end)
        if ok and same then return state.ctrl, pc end
    end
    local c = pawnCamera(pc)
    if not valid(c) then return nil, pc end
    if c:GetAddress() ~= state.addr then
        state.ctrl, state.addr = c, c:GetAddress()
        state.original = readOriginal(c)
        state.cycle = buildCycle(state.original)
        state.index = nil
        state.fp = false
        if ZOOM_OUT_SPEED then pcall(function() c.ZoomoutSpeed = ZOOM_OUT_SPEED end) end
        log("camera found; cycle: " .. describe(state.cycle))
    end
    return c, pc
end

local function distance(a, b)
    return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2)
end

-- How far the view is from the ant now. The camera component and its attach component sit
-- together (the log showed 0 between them at every distance), so the distance is measured from
-- the view the player camera manager renders to the ant's actor.
local function viewParts(c)
    local r = {}
    pcall(function() r.ant = c:GetOwner():K2_GetActorLocation() end)
    pcall(function() r.comp = c.m_cameraComponent:K2_GetComponentLocation() end)
    pcall(function() r.attach = c.m_cameraAttachComponent:K2_GetComponentLocation() end)
    pcall(function()
        local pc = playerController()
        local pcm = pc and pc.PlayerCameraManager
        if valid(pcm) then r.view = pcm:GetCameraLocation() end
    end)
    return r
end

local function currentDistance(c)
    local r = viewParts(c)
    local ok, d = pcall(function() return distance(r.view, r.ant) end)
    return ok and d or nil
end

-- Which non-first-person step the camera is closest to now.
local function guessIndex(c)
    local d = currentDistance(c)
    local best, bestDiff = 1, math.huge
    for i, s in ipairs(state.cycle) do
        if not s.fp and d then
            local diff = math.abs(s.arm - d)
            if diff < bestDiff then best, bestDiff = i, diff end
        end
    end
    return best, d
end

local function apply(c, step)
    local arm, focus = step.arm, step.focus
    if step.fp and HEAD_CAMERA then
        -- The head camera does the viewing, so the game's camera aims for the next step, the
        -- closest distance; pressAgain then makes it go there (see "Exit from first person").
        local nxt = state.cycle[state.index % #state.cycle + 1]
        arm, focus = nxt.arm, nxt.focus
    end
    for i = 1, 3 do
        c["ArmLength" .. i] = arm
        c["FocusOffset" .. i] = focus
    end
    if step.fp then
        c.HidePawnWhenTooClose = true
        c.PlayerModelHideDistance = FP_HIDE_DISTANCE
    else
        c.HidePawnWhenTooClose = state.original.hideWhenClose
        c.PlayerModelHideDistance = state.original.hideDistance
    end
end

-- Distance logging: after each press, log where the camera really is a few times as it settles,
-- with the controller's distance-like properties, to see which step the game actually uses.
local DIST_LOG = false
local DIST_LOG_AT = { 0.3, 1.0, 2.5 } -- seconds after the press
local distLog = { due = {}, label = nil }

-- The controller's distance settings (found by listing its properties in an earlier run).
local LOG_PROPS = { "ArmLength1", "ArmLength2", "ArmLength3", "ZoomoutSpeed", "TransitionSpeed" }
local function distanceProps() return LOG_PROPS end

local function fmt(v)
    if type(v) == "number" then return v == math.floor(v) and tostring(v) or string.format("%.1f", v) end
    return tostring(v)
end

local function logDistance(c, when)
    local r = viewParts(c)
    local function d(a, b)
        local ok, v = pcall(distance, a, b)
        return ok and fmt(v) or "?"
    end
    local parts = { string.format("[%s +%.1fs] view-ant %s  component-ant %s  attach-ant %s  view-component %s",
        distLog.label, when, d(r.view, r.ant), d(r.comp, r.ant), d(r.attach, r.ant), d(r.view, r.comp)) }
    for _, name in ipairs(distanceProps(c)) do
        local ok, v = pcall(function() return c[name] end)
        if ok then table.insert(parts, name .. "=" .. fmt(v)) end
    end
    pcall(function()
        local a = c.m_cameraAttachComponent
        if valid(a) then
            local line = "attach " .. a:GetClass():GetFName():ToString()
            local ok, t = pcall(function() return a.TargetArmLength end)
            if ok and type(t) == "number" then line = line .. " TargetArmLength=" .. fmt(t) end
            table.insert(parts, line)
        end
    end)
    log(table.concat(parts, "  "))
end

local function scheduleDistanceLog(c, label)
    if not DIST_LOG then return end
    local now = os.clock()
    distLog.label, distLog.due = label, {}
    for _, t in ipairs(DIST_LOG_AT) do table.insert(distLog.due, { at = now + t, t = t }) end
    logDistance(c, 0)
end

local function tickDistanceLog(c)
    if #distLog.due == 0 or not valid(c) then return end
    local now = os.clock()
    while distLog.due[1] and now >= distLog.due[1].at do
        logDistance(c, distLog.due[1].t)
        table.remove(distLog.due, 1)
    end
end

local function onPress(c)
    if state.index == nil then
        local guess, d = guessIndex(c)
        state.index = guess
        log(string.format("first press: camera was %s from its pivot, taken as step %d", tostring(d and math.floor(d)), guess))
    end
    state.index = state.index % #state.cycle + 1
    local step = state.cycle[state.index]
    if state.fp and not step.fp then
        local r = viewParts(c)
        local okD, d = pcall(distance, r.comp, r.ant)
        log(string.format("leaving first person: game camera at %s cm", okD and string.format("%.0f", d) or "?"))
    end
    local ok, err = pcall(apply, c, step)
    state.fp = ok and step.fp or false
    state.pressAgain = state.fp and HEAD_CAMERA
    if ok then
        log("camera distance -> " .. (step.fp and "first person" or tostring(step.arm)))
        scheduleDistanceLog(c, step.fp and "first person" or tostring(step.arm))
    else
        log("could not set the camera: " .. tostring(err))
    end
end

local function pressed(pc, key)
    local ok, isDown = pcall(function()
        return pc:IsInputKeyDown({ KeyName = UEHelpers.FindOrAddFName(key) })
    end)
    return ok and isDown == true
end


---------------------------------------------------------------------------------------------
-- Upside-down controls. The game steers by its hidden camera, which always keeps world up. The
-- head view follows that camera's direction within the surface, so "forward" matches, but upside
-- down left and right are swapped relative to the ant: strafing, turning and looking up/down all
-- go the wrong way. So while the ant is upside down, the strafe axis of IA_PlayerMove and both
-- axes of IA_PlayerLook are negated, with an Enhanced Input Negate modifier added to each action
-- (named FPC_Flip, so a reloaded mod finds its own again). Enhanced Input copies an action's
-- modifiers when it rebuilds its mappings, so each switch asks for a rebuild.

local FLIP_ACTIONS = {
    { path = "/Game/Data/Input/IA_PlayerMove.IA_PlayerMove", x = true, y = false }, -- strafe only
}
-- Turning and looking up/down are flipped with the game's own camera settings instead (Invert X /
-- Invert Y in UEmpireSettingStorage, which its camera reads). They are only flipped while playing:
-- whenever the game is paused (menus, so the options screen can't save them flipped) they are put
-- back, and the originals are kept in a shared variable in case the mod is reloaded meanwhile.
local INVERT_KEY = "FirstPersonCamera_invert"
local flip = { on = false, mods = nil, invX = nil, invY = nil }

local function flipModifiers()
    if flip.mods then return flip.mods end
    local cls = StaticFindObject("/Script/EnhancedInput.InputModifierNegate")
    if not valid(cls) then return nil end
    local mods = {}
    for _, a in ipairs(FLIP_ACTIONS) do
        local action = StaticFindObject(a.path)
        if valid(action) then
            local m = StaticFindObject(a.path .. ":FPC_Flip")
            if not valid(m) then
                m = StaticConstructObject(cls, action, UEHelpers.FindOrAddFName("FPC_Flip"))
                if valid(m) then
                    m.bX, m.bY, m.bZ = false, false, false
                    local list = action.Modifiers
                    list[#list + 1] = m
                end
            end
            if valid(m) then table.insert(mods, { mod = m, x = a.x, y = a.y, name = action:GetFName():ToString() }) end
        end
    end
    flip.mods = mods
    return mods
end

local function rebuildInput()
    local sub = FindFirstOf("EnhancedInputLocalPlayerSubsystem")
    if not valid(sub) then return false end
    sub:RequestRebuildControlMappings({ bIgnoreAllPressedKeysUntilRelease = false, bForceImmediately = true,
        bNotifyUserSettings = false }, 2) -- RebuildWithFlush: fresh copies of the modifiers
    return true
end

local function settingStorage()
    local st = valid(state.ctrl) and state.ctrl.m_settingStorage or nil
    return valid(st) and st or nil
end

local function setFlip(on)
    if on == flip.on then return end
    flip.on = on
    local parts = {}

    -- Turn and look up/down: the game's invert settings.
    local st = settingStorage()
    if st then
        if on then
            flip.invX, flip.invY = st.m_isInvertedXAxis, st.m_isInvertedYAxis
            pcall(function() ModRef:SetSharedVariable(INVERT_KEY, tostring(flip.invX) .. "," .. tostring(flip.invY)) end)
            st.m_isInvertedXAxis, st.m_isInvertedYAxis = not flip.invX, not flip.invY
        elseif flip.invX ~= nil then
            st.m_isInvertedXAxis, st.m_isInvertedYAxis = flip.invX, flip.invY
            flip.invX, flip.invY = nil, nil
            pcall(function() ModRef:SetSharedVariable(INVERT_KEY, "") end)
        end
        table.insert(parts, string.format("camera invert X %s, Y %s", tostring(st.m_isInvertedXAxis), tostring(st.m_isInvertedYAxis)))
    else
        table.insert(parts, "camera settings not found")
    end

    -- Strafe: OFF. It needed a Negate modifier plus RequestRebuildControlMappings, and the game
    -- crashed twice on 2026-11-12 (04:05 inside UE4SS, 04:20 inside the game) during ceiling tests
    -- that made that call; its bit-field struct argument is the likely culprit. Only switch it
    -- back on to test it on its own.
    if FLIP_STRAFE then
        local mods = flipModifiers()
        if mods and #mods > 0 then
            for _, e in ipairs(mods) do
                e.mod.bX = on and e.x
                e.mod.bY = on and e.y
            end
            table.insert(parts, rebuildInput() and "strafe flipped" or "strafe: input not rebuilt")
        end
    end
    log("upside-down controls " .. (on and "on" or "off") .. ": " .. table.concat(parts, "; "))
end

---------------------------------------------------------------------------------------------
-- Head camera. The game's camera always keeps world up as "up" and is rebuilt every frame, and
-- Lua can't run after it each frame, so first person doesn't patch it. Instead it views from a
-- camera of our own, carried by the ant:
--   ant's body (its model) -> spring arm (length 0, lag) -> camera actor
-- The arm sits at the ant's head and moves with it. Its rotation is set from Lua each poll, in
-- the ant's own frame (its front and up, low-passed, with a dead zone so bumps don't roll it):
--   view = the ant's front, turned by the head look
-- The head look is where the game's camera (turned by the mouse and the right stick) points,
-- relative to the ant's front, measured in the plane of the surface the ant stands on. On flat
-- ground that is the game's camera exactly; on a wall or ceiling "ahead" is the ant's front and
-- "down" is the surface. The engine's lag smooths between polls.
-- The game's camera keeps running unseen (it still hides the model and steers the ant).

local function vec(x, y, z) return { X = x, Y = y, Z = z } end
local function dot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end
local function cross(a, b) return vec(a.Y * b.Z - a.Z * b.Y, a.Z * b.X - a.X * b.Z, a.X * b.Y - a.Y * b.X) end
local function add(a, b) return vec(a.X + b.X, a.Y + b.Y, a.Z + b.Z) end
local function sub(a, b) return vec(a.X - b.X, a.Y - b.Y, a.Z - b.Z) end
local function mul(a, k) return vec(a.X * k, a.Y * k, a.Z * k) end
local function len(a) return math.sqrt(dot(a, a)) end
local function norm(a) local l = len(a) return l > 1e-6 and mul(a, 1 / l) or vec(0, 0, 1) end
local function copy(a) return vec(a.X, a.Y, a.Z) end
local UP = vec(0, 0, 1)

-- Quaternions { w, x, y, z }.
local function qmul(a, b)
    return { a[1] * b[1] - a[2] * b[2] - a[3] * b[3] - a[4] * b[4],
             a[1] * b[2] + a[2] * b[1] + a[3] * b[4] - a[4] * b[3],
             a[1] * b[3] - a[2] * b[4] + a[3] * b[1] + a[4] * b[2],
             a[1] * b[4] + a[2] * b[3] - a[3] * b[2] + a[4] * b[1] }
end
local function qnorm(q)
    local l = math.sqrt(q[1] ^ 2 + q[2] ^ 2 + q[3] ^ 2 + q[4] ^ 2)
    return { q[1] / l, q[2] / l, q[3] / l, q[4] / l }
end
local function qaxis(axis, angle)
    local s = math.sin(angle / 2)
    return { math.cos(angle / 2), axis.X * s, axis.Y * s, axis.Z * s }
end
local function qrot(q, v)
    local r = qmul(qmul(q, { 0, v.X, v.Y, v.Z }), { q[1], -q[2], -q[3], -q[4] })
    return vec(r[2], r[3], r[4])
end
-- The smallest rotation taking unit a to unit b (nil if they are opposite).
local function qfromto(a, b)
    local c = cross(a, b)
    local w = 1 + dot(a, b)
    if w < 1e-6 then return nil end
    return qnorm({ w, c.X, c.Y, c.Z })
end
local function angleBetween(a, b) return math.acos(math.max(-1, math.min(1, dot(a, b)))) end

local rig = nil -- { arm, cam, pawn, body, yaw, up, front, f, look, t }

local function body(c)
    local m = c.m_playerModel
    if valid(m) then return m, "model" end
    return c:GetOwner():K2_GetRootComponent(), "actor"
end

-- The ant's heading in the body's own frame: models are often turned 90 deg from their actor.
local function headingYaw(b, pawn)
    local af = pawn:GetActorForwardVector()
    local x, y = dot(af, b:GetForwardVector()), dot(af, b:GetRightVector())
    local yaw = math.deg(math.atan(y, x))
    return math.floor(yaw / 90 + 0.5) * 90 -- snap: the offset is a modelling choice, not a tilt
end

-- Where the ant's eyes are, in the body's own (unscaled) space: towards the front of its
-- bounds along its heading, and up near the top.
local function eyeLocal(b, yaw)
    local mn, mx = {}, {}
    local ok = pcall(function() b:GetLocalBounds(mn, mx) end)
    if not (ok and mn.X and mx.X) then return vec(0, 0, 40), "default" end
    local cx, cy, cz = (mn.X + mx.X) / 2, (mn.Y + mx.Y) / 2, (mn.Z + mx.Z) / 2
    local ex, ey, ez = (mx.X - mn.X) / 2, (mx.Y - mn.Y) / 2, (mx.Z - mn.Z) / 2
    local hx, hy = math.cos(math.rad(yaw)), math.sin(math.rad(yaw))
    local half = math.abs(hx) * ex + math.abs(hy) * ey -- half length along the heading
    return vec(cx + hx * half * EYE_FORWARD, cy + hy * half * EYE_FORWARD, cz + ez * EYE_UP),
        string.format("bounds %.0fx%.0fx%.0f", ex * 2, ey * 2, ez * 2)
end

local function stopHead(why)
    if not rig then return end
    local r = rig
    rig = nil
    pcall(setFlip, false)
    pcall(function()
        local pc = playerController()
        if pc and valid(r.pawn) then pc:SetViewTargetWithBlend(r.pawn, BLEND_SECONDS, 0, 0, false) end
    end)
    pcall(function() if valid(r.cam) then r.cam:K2_DestroyActor() end end)
    pcall(function() if valid(r.arm) then r.arm:K2_DestroyComponent(r.arm) end end)
    log("head camera off" .. (why and (" (" .. why .. ")") or ""))
end

-- The ant's frame for the view: its up and front, low-passed. Within FLAT_DEGREES of level the
-- up counts as level (bumps don't roll the view); past that it eases in, so upside down is still
-- fully upside down. Near upside down the up is used as it is (no stable axis to ease about).
local function viewUp(u)
    local a = angleBetween(UP, u)
    local flat = math.rad(FLAT_DEGREES)
    if a <= flat then return UP end
    if u.Z < -0.5 then return u end
    local axis = cross(UP, u)
    if len(axis) < 1e-6 then return u end
    return qrot(qaxis(norm(axis), (a - flat) * math.pi / (math.pi - flat)), UP)
end

-- Unit v with its component along unit n removed (nil if v is almost along n).
local function onPlane(v, n)
    local p = sub(v, mul(n, dot(v, n)))
    if len(p) < 0.2 then return nil end
    return norm(p)
end

local function updateHead(c)
    local r = rig
    local game = c.m_cameraComponent
    if not (valid(game) and valid(r.body)) then return end
    local now = os.clock()
    local k = (r.t and 1 - math.exp(-(now - r.t) / TILT_SMOOTH_SECONDS)) or 1
    r.t = now

    -- The ant's up and front (the body's forward turned by its heading offset), low-passed.
    local bf, br = r.body:GetForwardVector(), r.body:GetRightVector()
    local h = math.rad(r.yaw)
    local front = norm(add(mul(bf, math.cos(h)), mul(br, math.sin(h))))
    -- The game turns the model over in a way that can reverse its forward axis (seen on a ceiling:
    -- the view suddenly faced backwards). An ant can't turn round between two polls, so a reversal
    -- of the body's forward is taken as that and undone. The first sign comes from the actor.
    if not r.sign then
        r.sign = dot(front, r.pawn:GetActorForwardVector()) < -0.3 and -1 or 1
    end
    front = mul(front, r.sign)
    if r.front and dot(front, r.front) < -0.2 then
        r.sign = -r.sign
        front = mul(front, -1)
        log("head camera: the body's forward reversed; corrected")
    end
    local up = norm(r.body:GetUpVector())
    r.up = r.up and norm(add(r.up, mul(sub(up, r.up), k))) or up
    if FLIP_CONTROLS then
        local okP, paused = pcall(function() return UEHelpers.GetGameplayStatics():IsGamePaused(r.pawn) end)
        if okP and paused then
            setFlip(false) -- never leave the settings flipped while a menu can save them
        elseif not flip.on and r.up.Z < FLIP_BELOW then setFlip(true)
        elseif flip.on and r.up.Z > UNFLIP_ABOVE then setFlip(false) end
    end
    r.front = r.front and norm(add(r.front, mul(sub(front, r.front), k))) or front

    local u = viewUp(r.up)
    local f = onPlane(r.front, u) or r.f or onPlane(game:GetForwardVector(), u) or vec(1, 0, 0)
    r.f = f
    local right = cross(u, f)

    -- Head look: where the game's camera (turned by the mouse / right stick) points, relative to
    -- the ant's front, measured in the plane the ant stands on; pitch = towards/away from it.
    local g = game:GetForwardVector()
    local gp = onPlane(g, u)
    if gp then r.look = math.atan(dot(cross(f, gp), u), dot(f, gp)) end
    local yaw = r.look or 0
    local pitch = math.asin(math.max(-1, math.min(1, dot(g, u)))) + math.rad(PITCH_OFFSET)

    local cy, sy, cp, sp = math.cos(yaw), math.sin(yaw), math.cos(pitch), math.sin(pitch)
    local d = add(add(mul(f, cp * cy), mul(right, cp * sy)), mul(u, sp))
    local vu = add(add(mul(f, -sp * cy), mul(right, -sp * sy)), mul(u, cp))
    local rot = UEHelpers.GetKismetMathLibrary():MakeRotFromXZ(d, vu)
    r.arm:K2_SetWorldRotation(rot, false, {}, true)

    if now >= (r.reportAt or 0) then
        r.reportAt = now + 3.0
        log(string.format("head camera: ant up (%.2f, %.2f, %.2f), front (%.2f, %.2f, %.2f), look %.0f deg / %.0f deg%s%s",
            u.X, u.Y, u.Z, f.X, f.Y, f.Z, math.deg(yaw), math.deg(pitch),
            flip.on and "; upside down" or "", ""))
    end
end

local function startHead(c)
    stopHead()
    local pc = playerController()
    local pawn = c:GetOwner()
    local b, src = body(c)
    if not (pc and valid(pawn) and valid(b)) then return end
    local game = c.m_cameraComponent
    local yaw = headingYaw(b, pawn)
    local eye, how = eyeLocal(b, yaw)

    local arm = pawn:AddComponentByClass(StaticFindObject("/Script/Engine.SpringArmComponent"), true,
        { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = vec(0, 0, 0), Scale3D = vec(1, 1, 1) }, false)
    if not valid(arm) then log("head camera: could not add the spring arm") return end
    arm:K2_AttachToComponent(b, UEHelpers.FindOrAddFName("None"), 2, 2, 1, false) -- snap to the body
    arm:K2_SetRelativeLocation(eye, false, {}, true) -- body space, so the body's scale applies
    -- Rotation comes from updateHead, not the body. (SetUsingAbsoluteRotation isn't callable
    -- here, so write the flag itself; the world rotation set below re-applies the transform.)
    local okAbs = pcall(function() arm.bAbsoluteRotation = true end)
    if not (okAbs and arm.bAbsoluteRotation == true) then log("head camera: could not make the arm's rotation absolute") end
    arm.TargetArmLength = 0.0
    arm.bDoCollisionTest = false
    arm.bUsePawnControlRotation = false
    arm.bEnableCameraRotationLag = true
    arm.CameraRotationLagSpeed = TURN_LAG_SPEED
    arm.bEnableCameraLag = MOVE_LAG_SPEED > 0
    arm.CameraLagSpeed = MOVE_LAG_SPEED
    arm:K2_SetWorldRotation(game:K2_GetComponentRotation(), false, {}, true)

    local world = pawn:GetWorld()
    local at = arm:K2_GetComponentLocation()
    local cam = world:SpawnActor(StaticFindObject("/Script/Engine.CameraActor"), at, game:K2_GetComponentRotation())
    if not valid(cam) then log("head camera: could not create the camera") arm:K2_DestroyComponent(arm) return end
    cam:K2_AttachToComponent(arm, UEHelpers.FindOrAddFName("SpringEndpoint"), 2, 2, 1, false)
    pcall(function() cam.CameraComponent.FieldOfView = game.FieldOfView end)
    pcall(function() cam.CameraComponent.bConstrainAspectRatio = false end)

    pc:SetViewTargetWithBlend(cam, BLEND_SECONDS, 0, 0, false)
    rig = { arm = arm, cam = cam, pawn = pawn, body = b, yaw = yaw }
    log(string.format("head camera on: carried by the ant's %s, eye (%.0f, %.0f, %.0f) in its frame (%s), heading %d deg, FOV %s",
        src, eye.X, eye.Y, eye.Z, how, yaw, tostring(cam.CameraComponent.FieldOfView)))
end

-- The head camera broke: turn it off for the session and, if in first person, fall back to the
-- game's own camera pulled in close (apply uses the near-zero arm once HEAD_CAMERA is off).
local function headFailed(c, err)
    log("head camera error (turned off): " .. tostring(err))
    HEAD_CAMERA = false
    stopHead()
    if state.fp and valid(c) then pcall(apply, c, state.cycle[state.index]) end
end

-- Called from the poll loop: keep the head camera in line with the first-person setting.
local function keepHead(c, pc)
    if not HEAD_CAMERA then return end
    local want = state.fp and valid(c)
    if rig and not (valid(rig.cam) and valid(rig.arm) and valid(rig.pawn)) then rig = nil end
    if want and not rig then
        local ok, err = pcall(startHead, c)
        if not ok then headFailed(c, err) end
    elseif not want and rig then
        stopHead()
    elseif rig then
        local ok, err = pcall(updateHead, c)
        if not ok then headFailed(c, err) return end
        -- If something else took the view (a cutscene, a menu camera), leave it be; if the view
        -- went back to the ant itself, take it again.
        local okV, vt = pcall(function() return pc and pc:GetViewTarget() end)
        if okV and valid(vt) and vt:GetAddress() == rig.pawn:GetAddress() then
            pc:SetViewTargetWithBlend(rig.cam, 0, 0, 0, false)
        end
    end
end

---------------------------------------------------------------------------------------------
-- Exit from first person. The game's camera only moves to a new distance when the game's own
-- Camera distance action fires: writing ArmLength1-3 alone leaves it where it is. So on entering
-- first person, once the key is released, inject one press of that action: the game's camera
-- then travels to the closest distance behind the head view, and leaving first person eases out
-- from the head to there, instead of zooming in from wherever the camera was.
local LOOKAT_DIST_ACTION = "/Game/Data/Input/IA_PlayerLookatDist.IA_PlayerLookatDist"
local injectBroken = false

local function pressGameToggle()
    local action = StaticFindObject(LOOKAT_DIST_ACTION)
    local sub = FindFirstOf("EnhancedInputLocalPlayerSubsystem")
    if not (valid(action) and valid(sub)) then
        return false, "no " .. (valid(action) and "input subsystem" or "camera distance action")
    end
    sub:InjectInputVectorForAction(action, { X = 1.0, Y = 0.0, Z = 0.0 }, {}, {})
    return true
end

local function anyKeyDown()
    for _, key in ipairs(KEYS) do if state.down[key] then return true end end
    return false
end

local function tickPressAgain(c)
    if not (state.pressAgain and state.fp and valid(c)) or anyKeyDown() then return end
    state.pressAgain = false
    if injectBroken then return end
    local r = viewParts(c)
    local okD, d = pcall(distance, r.comp, r.ant)
    local ok, res, why = pcall(pressGameToggle)
    if ok and res then
        log(string.format("first person: pressed the game's camera distance (camera at %s cm, aiming for %s)",
            okD and string.format("%.0f", d) or "?", tostring(c.ArmLength1)))
    else
        injectBroken = true
        log("first person: could not press the game's camera distance (off): " .. tostring(ok and why or res))
    end
end

local busy = false
local function poll()
    if busy then return end
    busy = true
    local ok, err = pcall(function()
        local c, pc = adopt()
        if not valid(pc) then return end
        for _, key in ipairs(KEYS) do
            local isDown = pressed(pc, key)
            if isDown and not state.down[key] and valid(c) then onPress(c) end
            state.down[key] = isDown
        end
        keepHead(c, pc)
        tickPressAgain(c)
        tickDistanceLog(c)
    end)
    if not ok then log("error: " .. tostring(err)) end
    busy = false
end

-- A reloaded mod may find its flip modifiers still switched on: switch them off.
pcall(function()
    local stale = false
    for _, a in ipairs(FLIP_ACTIONS) do
        local m = StaticFindObject(a.path .. ":FPC_Flip")
        if valid(m) and (m.bX or m.bY) then m.bX, m.bY = false, false stale = true end
    end
    if stale then log("switched off strafe flip modifiers left on by an earlier load") end
    -- And the camera invert settings, if an earlier load left them flipped.
    local saved = ModRef:GetSharedVariable(INVERT_KEY)
    local x, y = tostring(saved or ""):match("^(%a+),(%a+)$")
    if x then
        for _, st in ipairs(FindAllOf("EmpireSettingStorage") or {}) do
            if valid(st) then st.m_isInvertedXAxis, st.m_isInvertedYAxis = x == "true", y == "true" end
        end
        ModRef:SetSharedVariable(INVERT_KEY, "")
        log("put back the camera invert settings left flipped by an earlier load")
    end
end)

if LoopInGameThreadWithDelay then
    LoopInGameThreadWithDelay(POLL_MS, poll)
else
    LoopAsync(POLL_MS, function() ExecuteInGameThread(poll) return false end)
end
log("loaded: press C (or click the left stick) to cycle camera distances, now with first person")
