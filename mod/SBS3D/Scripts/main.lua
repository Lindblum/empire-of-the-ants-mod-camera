-- SBS3D: half side-by-side stereo 3D for Empire of the Ants.
--
-- The rendering is done by the engine's own stereo path, set up by native\sbs3d.dll (source:
-- native/ in the mod's repository). This script loads the DLL, feeds it the camera's FOV and the
-- distance to the player's ant every frame, and binds the toggle key (F8).
--
-- Works with the FirstPersonCamera mod: when the camera is at the ant's head, the depth follows
-- whatever is straight ahead instead of the distance to the ant.

local UEHelpers = require("UEHelpers")

local MOD = "SBS3D"
local function log(msg) print("[" .. MOD .. "] " .. tostring(msg) .. "\n") end
local function valid(o) return o ~= nil and o.IsValid ~= nil and o:IsValid() end

-- ---------------------------------------------------------------------------------------------
-- Paths and settings

local scriptPath = debug.getinfo(1, "S").source:gsub("^@", "")
local modDir = scriptPath:match("^(.*)[/\\]Scripts[/\\][^/\\]+$") or "."
local settingsPath = modDir .. "\\settings.ini"

local DEFAULTS = {
    Enabled = false,     -- 3D on/off
    ToggleKey = "F8",    -- keyboard shortcut, any UE4SS Key name, or "None"
    Depth = 0.035,       -- strength: eye separation as a fraction of the convergence distance
    Convergence = 0,     -- distance (cm) that appears at screen depth; 0 = distance to the ant
    SwapEyes = false,    -- right image on the left (cross-eyed viewing / inverted depth)
    UIDepth = 0,         -- UI depth: 0 = at the screen, + = in front of it (fraction of half width)
    FirstPersonConvergence = 150, -- 3D in 1st person: distance (cm) that appears at screen depth
}
local ORDER = { "Enabled", "ToggleKey", "Depth", "Convergence", "SwapEyes", "UIDepth", "FirstPersonConvergence" }
local HELP = {
    Enabled = "3D on/off (also the toggle key)",
    ToggleKey = "Keyboard key that turns 3D on and off (UE4SS key name, e.g. F8; None to disable)",
    Depth = "Strength of the 3D: eye separation as a fraction of the convergence distance (0.02 - 0.06)",
    Convergence = "Distance in cm that appears at screen depth; 0 = the distance to the ant",
    SwapEyes = "true = swap the left and right images (if the depth looks inside out)",
    UIDepth = "Depth of the HUD and menus: 0 = at the screen, 0.005 - 0.02 = slightly in front",
    FirstPersonConvergence = "3D in 1st person (FirstPersonCamera mod): distance in cm that appears at screen depth",
}
local S = {}
for k, v in pairs(DEFAULTS) do S[k] = v end

local function parseValue(default, text)
    if type(default) == "boolean" then
        local t = text:lower()
        return t == "true" or t == "1" or t == "on" or t == "yes"
    elseif type(default) == "number" then
        return tonumber(text) or default
    end
    return text
end

local function readFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("a"); f:close()
    return s
end

local function loadSettings()
    local text = readFile(settingsPath)
    if not text then return false end
    for line in text:gmatch("[^\r\n]+") do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k and DEFAULTS[k] ~= nil then S[k] = parseValue(DEFAULTS[k], v) end
    end
    return true
end

local settingsText = nil
local function saveSettings()
    local t = { "; SBS3D settings. Changes are picked up while the game runs.\n" }
    for _, k in ipairs(ORDER) do t[#t + 1] = "\n; " .. HELP[k] .. "\n" .. k .. " = " .. tostring(S[k]) .. "\n" end
    local f = io.open(settingsPath, "w")
    if not f then log("can't write " .. settingsPath) return end
    f:write(table.concat(t)); f:close()
    settingsText = readFile(settingsPath)
end

if not loadSettings() then saveSettings() end
-- 1.0.0 defaulted ToggleKey to F10, which UE4SS's ConsoleEnablerMod uses to open the console.
if S.ToggleKey == "F10" then S.ToggleKey = "F8" saveSettings() end
settingsText = readFile(settingsPath) or ""
-- add settings that are new in this version to an existing file
for _, k in ipairs(ORDER) do
    if not settingsText:find("\n" .. k .. " =", 1, true) then saveSettings() break end
end

-- ---------------------------------------------------------------------------------------------
-- Native side

local native = { ok = false }
do
    local dll = modDir .. "\\native\\sbs3d.dll"
    local err
    if not (package and package.loadlib) then
        err = "package.loadlib is not available in this UE4SS build"
    else
        local init, e1 = package.loadlib(dll, "sbs3d_init")
        local set, e2 = package.loadlib(dll, "sbs3d_set")
        local status, e3 = package.loadlib(dll, "sbs3d_status")
        if init and set and status then
            native.init, native.set, native.status = init, set, status
        else
            err = "can't load " .. dll .. ": " .. tostring(e1 or e2 or e3)
        end
    end
    if err then log("ERROR: " .. err) end
end

local function initNative()
    if native.ok then return true end
    if not native.init then return false end
    local engine = FindFirstOf("GameEngine")
    if not valid(engine) then return false end
    local ok, res, msg = pcall(native.init, engine:GetAddress())
    native.init = nil   -- one attempt
    if not ok then log("ERROR: native init threw: " .. tostring(res)) return false end
    native.ok = (res == 1)
    log(native.ok and ("3D ready (" .. tostring(msg) .. ")") or ("ERROR: 3D unavailable: " .. tostring(msg)))
    return native.ok
end

-- ---------------------------------------------------------------------------------------------
-- Per-frame camera feed

local FIRST_PERSON_BELOW = 60   -- cm: a camera this close to the ant is a 1st person view
local cam = { pc = nil, conv = nil, at = os.clock(), fpConv = nil, fpAt = nil }

local function playerController()
    if not valid(cam.pc) then cam.pc = UEHelpers.GetPlayerController() end
    return valid(cam.pc) and cam.pc or nil
end

local function dist(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local kslObj = nil
local function ksl()
    if not valid(kslObj) then kslObj = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end
    return kslObj
end
local NO_COLOR = { R = 0, G = 0, B = 0, A = 0 }

-- 1st person: what's straight ahead within FirstPersonConvergence sits at screen depth, so a
-- blade of grass in front of the ant's head isn't doubled.
local function firstPersonConvergence(pcm, pawn)
    local far = math.max(20, S.FirstPersonConvergence)
    local target = far
    -- the camera manager actor faces where the camera looks (GetCameraRotation's result has no
    -- usable fields in this UE4SS build)
    local hit = {}
    local ok, blocked = pcall(function()
        local loc, f = pcm:GetCameraLocation(), pcm:GetActorForwardVector()
        local to = { X = loc.X + f.X * far, Y = loc.Y + f.Y * far, Z = loc.Z + f.Z * far }
        return ksl():LineTraceSingle(pawn, loc, to, 0, false, { pawn }, 0, hit, true, NO_COLOR, NO_COLOR, 0)
    end)
    if ok and blocked then
        if hit.bStartPenetrating then target = 12 else target = math.max(8, hit.Distance) end
    end
    local now = os.clock()
    local k = math.min(1, (now - (cam.fpAt or now)) / 0.2)
    cam.fpAt = now
    cam.fpConv = cam.fpConv and (cam.fpConv + (target - cam.fpConv) * k) or target
    return cam.fpConv
end

local function feed()
    local fov, conv = 90, (S.Convergence > 0 and S.Convergence or 300)
    if S.Enabled then
        local pc = playerController()
        local pcm = pc and pc.PlayerCameraManager
        if valid(pcm) then
            fov = pcm:GetFOVAngle()
            local pawn = pc.Pawn
            if valid(pawn) then
                local d = dist(pcm:GetCameraLocation(), pawn:K2_GetActorLocation())
                if d < FIRST_PERSON_BELOW then
                    conv = firstPersonConvergence(pcm, pawn)
                    cam.conv = nil
                elseif S.Convergence <= 0 then
                    cam.fpConv = nil
                    d = math.min(d, 3000)
                    -- ease towards the new distance (about 0.25 s), so camera cuts don't jolt the depth
                    local now = os.clock()
                    local k = math.min(1, (now - cam.at) / 0.25)
                    cam.at = now
                    cam.conv = cam.conv and (cam.conv + (d - cam.conv) * k) or d
                    conv = cam.conv
                end
            end
        end
    end
    native.set(S.Enabled and 1 or 0, fov, conv, S.Depth * conv, S.SwapEyes and 1 or 0, S.UIDepth)
end

local function setEnabled(v, why)
    if S.Enabled == v then return end
    S.Enabled = v
    saveSettings()
    log("3D " .. (v and "on" or "off") .. " (" .. why .. ")")
end

-- ---------------------------------------------------------------------------------------------
-- UI clipping
--
-- In 3D the DLL paints the UI twice, squeezed into each half. Things the game parks just off
-- screen or that overhang the edge would then show in the other eye's half. Clipping each
-- top-level widget to its bounds keeps every copy inside its own half.

local CLIP_TO_BOUNDS = 1
local clipped = {}      -- address -> { w =, orig = }
local clipAt = 0

local function clipTick()
    local now = os.clock()
    if S.Enabled then
        if now < clipAt then return end
        clipAt = now + 0.5
        for _, w in ipairs(FindAllOf("UserWidget") or {}) do
            if valid(w) and w:IsInViewport() then
                local a = w:GetAddress()
                if not clipped[a] then
                    clipped[a] = { w = w, orig = w.Clipping }
                    if w.Clipping == 0 then w:SetClipping(CLIP_TO_BOUNDS) end
                end
            end
        end
    elseif next(clipped) then
        for _, c in pairs(clipped) do
            if valid(c.w) and c.w.Clipping == CLIP_TO_BOUNDS and c.orig ~= CLIP_TO_BOUNDS then c.w:SetClipping(c.orig) end
        end
        clipped = {}
    end
end

-- ---------------------------------------------------------------------------------------------
-- Options > Video > 3D
--
-- A "3D: On/Off" row at the end of the Video tab, in the Video panel and in the menu's navigation
-- list (UMenu.m_buttons). It is a plain menu button (ButtonWBP, as in the pause and main menus),
-- not a setting row: the settings menu applies and resets its rows by walking the panels and
-- calling each USettingButton's setting (it checks the class first), and a setting row without
-- a real setting behind it crashed the game there (v1 of this row). The game's other rows are
-- never touched or moved: re-adding them rebuilt their choice bars at the wrong size.
-- Presses: a mouse click through the button's OnClick; keyboard / gamepad left, right and confirm
-- while the row is highlighted (the menu highlights the selected row through its background
-- material's "Color": orange, R ~0.7).

local SETTINGS_CLASS = "SettingsMenuWBP_C"
local ROW_PREFIX = "3D: "
local ROW_DESCRIPTION = "Half side-by-side stereo 3D, for 3D TVs, projectors and VR headsets in SBS mode. "
    .. "Also on F8. Depth and other settings: Mods\\SBS3D\\settings.ini."
local IDLE_COLOR = { R = 0.01, G = 0.0, B = 0.0, A = 0.6 } -- the menu's unselected row colour
local ROW_KEYS = { "Left", "Right", "Enter", "SpaceBar", "Gamepad_DPad_Left", "Gamepad_DPad_Right",
    "Gamepad_LeftStick_Left", "Gamepad_LeftStick_Right", "Gamepad_FaceButton_Bottom" }

local menu3d = { menu = nil, row = nil, searchAt = 0, hooked = false, keysWereDown = false, press = false,
    colorName = nil, keys = {} }

local wblObj = nil
local function wbl()
    if not valid(wblObj) then wblObj = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary") end
    return wblObj
end

local function rowLabel() return ROW_PREFIX .. (S.Enabled and "On" or "Off") end
local function labelOf(w)
    local ok, t = pcall(function() return w.m_text:GetText():ToString() end)
    return ok and t or nil
end
local function rowText(row)
    if labelOf(row) ~= rowLabel() then pcall(function() row.m_text:SetText(FText(rowLabel())) end) end
end

local function colorParam()
    menu3d.colorName = menu3d.colorName or UEHelpers.FindOrAddFName("Color")
    return menu3d.colorName
end

-- New buttons show the shared background material (teal) until the menu first highlights them:
-- give ours its own copy in the unselected colour (never edit the shared one).
local function paintRow(row)
    pcall(function()
        local img = row.m_background
        local res = img.Brush.ResourceObject
        if valid(res) and res:GetClass():GetFName():ToString() == "MaterialInstanceDynamic" then return end
        local mid = img:GetDynamicMaterial()
        if valid(mid) then mid:SetVectorParameterValue(colorParam(), IDLE_COLOR) end
    end)
end

local function highlighted(row)
    local ok, yes = pcall(function()
        return row.m_background.Brush.ResourceObject:K2_GetVectorParameterValue(colorParam()).R > 0.3
    end)
    return ok and yes
end

-- The game's menu button class (any ButtonWBP loaded: main menu, pause menu).
local function buttonClass()
    local b = FindFirstOf("ButtonWBP_C")
    return valid(b) and b:GetClass() or nil
end

local function buildRow(m)
    local box = m.m_videoPanel
    local n = box:GetChildrenCount()
    if n == 0 then error("Video panel has no rows") end
    -- after a mod reload the panel may already have our row: take it back
    for i = 0, n - 1 do
        local c = box:GetChildAt(i)
        local label = labelOf(c)
        if label and label:sub(1, #ROW_PREFIX) == ROW_PREFIX then return c end
    end
    local cls = buttonClass()
    if not cls then error("no menu button class loaded yet") end
    local row = wbl():Create(m, cls, m:GetOwningPlayer())
    if not valid(row) then error("can't create the row") end
    local last = box:GetChildAt(n - 1)
    local slot = box:AddChildToVerticalBox(row)
    pcall(function()
        local p = last.Slot.Padding
        slot:SetPadding({ Left = p.Left, Top = 50, Right = p.Right, Bottom = p.Bottom }) -- a group of its own
        slot:SetHorizontalAlignment(last.Slot.HorizontalAlignment)
    end)
    rowText(row)
    log("Options > Video: 3D row added")
    return row
end

-- Keep the row last in the navigation list while the Video tab's rows are the list.
local function syncNav(m, row)
    local list = {}
    m.m_buttons:ForEach(function(_, b) list[#list + 1] = b:get() end)
    local box = m.m_videoPanel
    local isVideo, has = false, false
    for _, x in ipairs(list) do
        if x:GetAddress() == row:GetAddress() then has = true
        elseif box:GetChildIndex(x) >= 0 then isVideo = true end
    end
    if isVideo and not has then m.m_buttons[#list + 1] = row end
end

local function hookClick()
    if menu3d.hooked then return end
    menu3d.hooked = true
    RegisterHook("/Script/Empire.InteractibleWidget:OnClick", function(ctx)
        local r = menu3d.row
        if valid(r) and ctx:get():GetAddress() == r:GetAddress() then menu3d.press = true end
    end)
end

local function keysDown(pc)
    for _, k in ipairs(ROW_KEYS) do
        menu3d.keys[k] = menu3d.keys[k] or { KeyName = UEHelpers.FindOrAddFName(k) }
        local ok, down = pcall(function() return pc:IsInputKeyDown(menu3d.keys[k]) end)
        if ok and down then return true end
    end
    return false
end

local function shownMenu(m)
    local ok, yes = pcall(function() return m:IsInViewport() and m:IsVisible() end)
    return ok and yes
end

local function menuTick()
    local now = os.clock()
    local m = menu3d.menu
    if not valid(m) then
        menu3d.menu, menu3d.row = nil, nil
        if now < menu3d.searchAt then return end
        menu3d.searchAt = now + 0.5
        m = FindFirstOf(SETTINGS_CLASS)
        if not valid(m) then return end
        menu3d.menu = m
    end
    if not shownMenu(m) then menu3d.keysWereDown = false return end
    hookClick()
    if not valid(menu3d.row) then
        if now < menu3d.searchAt then return end
        local ok, row = pcall(buildRow, m)
        if not ok then log("Options > Video: " .. tostring(row)) menu3d.searchAt = now + 2 return end
        menu3d.row = row
    end
    local row = menu3d.row
    syncNav(m, row)
    paintRow(row)
    rowText(row)
    -- presses: a click (hook), or a left / right / confirm key going down on the highlighted row
    local sel = highlighted(row) and m.m_videoPanel:IsVisible()
    local pc = playerController()
    local down = pc and keysDown(pc) or false
    if sel and down and not menu3d.keysWereDown then menu3d.press = true end
    menu3d.keysWereDown = down
    if menu3d.press then
        menu3d.press = false
        -- a key press may also arrive as a click: one toggle per 0.3 s
        if now - (menu3d.toggledAt or -1) > 0.3 then
            menu3d.toggledAt = now
            setEnabled(not S.Enabled, "Options > Video")
            rowText(row)
        end
    end
    if sel then pcall(function() m.m_settingsDescription:SetText(FText(ROW_DESCRIPTION)) end) end
end

-- ---------------------------------------------------------------------------------------------
-- Toggle key and settings file

local keyRequest = false
if S.ToggleKey ~= "None" and S.ToggleKey ~= "" then
    local k = Key[S.ToggleKey]
    if k then RegisterKeyBind(k, function() keyRequest = true end)
    else log("unknown ToggleKey " .. tostring(S.ToggleKey)) end
end

local settingsCheckAt = 0
local function checkSettingsFile()
    local now = os.clock()
    if now < settingsCheckAt then return end
    settingsCheckAt = now + 1.0
    local text = readFile(settingsPath)
    if text and text ~= settingsText then
        settingsText = text
        loadSettings()
        log("settings reloaded")
    end
end

-- ---------------------------------------------------------------------------------------------
-- Main loop (game thread)

local DEV = false
local statusAt = 0
local function tick()
    if not initNative() then return end
    if keyRequest then keyRequest = false; setEnabled(not S.Enabled, "key") end
    checkSettingsFile()
    feed()
    clipTick()
    local ok, err = pcall(menuTick)
    if not ok then log("Options > Video error: " .. tostring(err)) end
    local now = os.clock()
    if DEV and S.Enabled and now >= statusAt then
        statusAt = now + 10
        local q, eyes, w, h, ui = native.status()
        log(string.format("status: queries %d, stereo frames %d, view %dx%d, ui paints %d", q, eyes, w, h, ui))
    end
end

local ticking = false
local function guardedTick()
    if ticking then return end
    ticking = true
    local ok, err = pcall(tick)
    ticking = false
    if not ok then log("tick error: " .. tostring(err)) end
end

if LoopInGameThreadWithDelay then
    LoopInGameThreadWithDelay(16, guardedTick)
else
    local queued = false
    LoopAsync(16, function()
        if not queued then
            queued = true
            ExecuteInGameThread(function() queued = false guardedTick() end)
        end
        return false
    end)
end

log("loaded, 3D " .. (S.Enabled and "on" or "off") .. ", toggle key " .. tostring(S.ToggleKey))
