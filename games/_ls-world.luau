-- LS WORLD SUBSYSTEM: environment patches, NoHurtCam, FreeLook, Freecam.
-- Loaded by the core module (games/lifesteal-pvp.luau) with the shared
-- state passed as varargs — this chunk gets its own Luau register budget.
local SHARED = ...
local EZ = SHARED.EZ
local lp = SHARED.lp
local log = SHARED.log
local track = SHARED.track
local RUNNING = SHARED.running()
local Lighting = SHARED.Lighting
local RunService = SHARED.RunService

-- WORLD FEATURES (environment + camera): Fullbright, Clear Water, Time
-- Changer, NoHurtCam. Every patch is restorable — the originals are
-- captured once and written back on disable and on unload.
----------------------------------------------------------------
local Terrain = workspace:FindFirstChildOfClass("Terrain")
local envSaved = nil
local hurtHook = nil
local function applyEnvironment()
    local show = EZ.Flags.Fullbright ~= false
    local cw = EZ.Flags.ClearWater ~= false
    local tc = EZ.Flags.TimeChanger ~= false
    if not envSaved then
        envSaved = {
            brightness = Lighting.Brightness,
            ambient = Lighting.Ambient,
            outdoor = Lighting.OutdoorAmbient,
            clockTime = Lighting.ClockTime,
            waterT = Terrain.WaterTransparency,
            waterR = Terrain.WaterReflectance,
        }
    end
    if show then
        Lighting.Brightness = 2
        Lighting.Ambient = Color3.fromRGB(190, 190, 190)
        Lighting.OutdoorAmbient = Color3.fromRGB(190, 190, 190)
    else
        Lighting.Brightness = envSaved.brightness
        Lighting.Ambient = envSaved.ambient
        Lighting.OutdoorAmbient = envSaved.outdoor
    end
    if cw then
        Terrain.WaterTransparency = 0.85
        Terrain.WaterReflectance = 0
    else
        Terrain.WaterTransparency = envSaved.waterT
        Terrain.WaterReflectance = envSaved.waterR
    end
    if tc then
        Lighting.ClockTime = math.clamp(tonumber(EZ.Flags.TimeChangerTime) or 14.5, 0, 24)
    else
        Lighting.ClockTime = envSaved.clockTime
    end
end

local function applyNoHurtCam()
    local okC, CamFX = pcall(function() return require(lp.PlayerScripts.VLClient.Modules.CameraFX) end)
    if not (okC and CamFX) then return end
    if EZ.Flags.NoHurtCam ~= false then
        if not hurtHook and CamFX.hurt then
            hurtHook = CamFX.hurt
            CamFX.hurt = function() end
        end
    else
        if hurtHook then
            CamFX.hurt = hurtHook
            hurtHook = nil
        end
    end
end

pcall(applyEnvironment)
pcall(applyNoHurtCam)

local secWorldEnv = TabWorld:AddSection("Environment")
secWorldEnv:AddToggle("Fullbright", {
    Text = "Fullbright",
    Default = false,
    Tooltip = "Full ambient lighting — see inside the dark mine pockets and night areas. Restores the original lighting when disabled or unloaded.",
    Callback = applyEnvironment,
})
secWorldEnv:AddToggle("ClearWater", {
    Text = "Clear water",
    Default = false,
    Tooltip = "Makes water transparent so you can see through it. Restores when disabled or unloaded.",
    Callback = applyEnvironment,
})
secWorldEnv:AddToggle("TimeChanger", {
    Text = "Time changer",
    Default = false,
    Tooltip = "Pins the world clock to your chosen time of day (client-side). Restores when disabled or unloaded.",
    Callback = applyEnvironment,
})
secWorldEnv:AddSlider("TimeChangerTime", {
    Text = "Time of day",
    Min = 0, Max = 24, Default = 14.5, Increment = 0.5, Suffix = "h",
    Tooltip = "The world clock time while Time Changer is on.",
    Callback = applyEnvironment,
})
local secWorldCam = TabWorld:AddSection("Camera")
secWorldCam:AddToggle("NoHurtCam", {
    Text = "NoHurtCam (no camera flinch)",
    Default = false,
    Callback = applyNoHurtCam,
    Tooltip = "Replaces the game's hurt handler so the camera flinch never plays. Note: the hurt direction indicator runs through the same handler and is suppressed with it.",
})
secWorldCam:AddToggle("FreeLook", {
    Text = "FreeLook (hold LeftAlt to look around)",
    Default = false,
    Tooltip = "While holding LeftAlt: your camera becomes a free mouse orbit and your movement CONTINUES in the direction it was going (the movement sim's yaw is frozen at the press-time value and re-applied every frame, so the mouse can't steer you). Release LeftAlt to snap the camera back. Minecraft F5-style recon without stopping.",
})
secWorldCam:AddToggle("Freecam", {
    Text = "Freecam (detached camera fly)",
    Default = false,
    Tooltip = "Detaches the camera: WASD flies it through walls, Space/LeftShift for up/down, mouse looks around. Your character stays put (anchored) — the server sees you standing still. Toggle off to return to your character.",
})
SHARED.Freecam = Freecam
local Freecam = { on = false, pos = nil, yaw = 0, pitch = 0, lockedYaw = 0, lockedPitch = 0 }
SHARED.freecamSet = freecamSet
SHARED.freecamRestore = function()
        pcall(function()
            if origIsKeyDown then
                local fcUIS2 = game:GetService("UserInputService")
                hookfunction(fcUIS2.IsKeyDown, origIsKeyDown)
            end
        end)
    end
local origIsKeyDown
local function freecamSet(on)
    local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
    if on then
        local cam = workspace.CurrentCamera
        Freecam.pos = cam and cam.CFrame.Position
        local okY, y = pcall(function() return CamFX.yaw() end)
        Freecam.lockedYaw = (okY and typeof(y) == "number") and y or 0
        Freecam.lockedPitch = 0
        Freecam.yaw = Freecam.lockedYaw
        Freecam.pitch = 0
        if myHrp then myHrp.Anchored = true end
        Freecam.on = true
    else
        Freecam.on = false
        if myHrp then myHrp.Anchored = false end
    end
end
do
    local fcUIS = game:GetService("UserInputService")
    -- the movement sim reads UIS:IsKeyDown directly: while freecam is on,
    -- the hook feeds it "no keys held" so the anchored character stays put,
    -- and our own WASD state table drives the camera flight instead.
    local myKeys = {}
    local WASD = {
        [Enum.KeyCode.W] = true, [Enum.KeyCode.A] = true,
        [Enum.KeyCode.S] = true, [Enum.KeyCode.D] = true,
        [Enum.KeyCode.Space] = true, [Enum.KeyCode.LeftShift] = true,
    }
    pcall(function()
        origIsKeyDown = hookfunction(fcUIS.IsKeyDown, function(self, key)
            if Freecam.on and WASD[key] then return false end
            return origIsKeyDown(self, key)
        end)
    end)
    track(fcUIS.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.Keyboard and WASD[input.KeyCode] then
            myKeys[input.KeyCode] = true
        end
    end))
    track(fcUIS.InputEnded:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.Keyboard then
            myKeys[input.KeyCode] = nil
        end
    end))
    -- the locked yaw re-apply at FIRST priority (before the game's mouse
    -- handler and camera render) so the anchored character doesn't spin
    pcall(function()
        RunService:BindToRenderStep("LS_FC_Yaw", Enum.RenderPriority.First.Value + 1, function()
            if not Freecam.on then return end
            pcall(function() CamFX.setLook(Freecam.lockedYaw, Freecam.lockedPitch) end)
        end)
    end)
    pcall(function()
        RunService:BindToRenderStep("LS_Freecam", Enum.RenderPriority.Camera.Value + 1, function()
            if not Freecam.on then return end
            local cam = workspace.CurrentCamera
            if not cam then return end
            cam.CFrame = CFrame.new(Freecam.pos) * CFrame.Angles(Freecam.pitch, Freecam.yaw, 0)
        end)
    end)
    track(RunService.Heartbeat:Connect(function()
        if not Freecam.on then return end
        local basis = CFrame.Angles(Freecam.pitch, Freecam.yaw, 0)
        local look, right = basis.LookVector, basis.RightVector
        local move = Vector3.zero
        if myKeys[Enum.KeyCode.W] then move = move + look end
        if myKeys[Enum.KeyCode.S] then move = move - look end
        if myKeys[Enum.KeyCode.D] then move = move + right end
        if myKeys[Enum.KeyCode.A] then move = move - right end
        if myKeys[Enum.KeyCode.Space] then move = move + Vector3.new(0, 1, 0) end
        if myKeys[Enum.KeyCode.LeftShift] then move = move - Vector3.new(0, 1, 0) end
        if move.Magnitude > 0 then
            Freecam.pos = Freecam.pos + move.Unit * 42 * 0.016
        end
    end))
    track(fcUIS.InputChanged:Connect(function(input)
        if not Freecam.on then return end
        if input.UserInputType == Enum.UserInputType.MouseMovement then
            pcall(function() CamFX.setLook(Freecam.lockedYaw, Freecam.lockedPitch) end)
            Freecam.yaw = Freecam.yaw - input.Delta.X * 0.25
            Freecam.pitch = math.clamp(Freecam.pitch - input.Delta.Y * 0.25, -1.55, 1.55)
        end
    end))
end

----------------------------------------------------------------
-- FREELOOK engine: (1) a Heartbeat re-applies the locked yaw/pitch to
-- the game's camera state every frame so neither the mouse input nor the
-- movement sim can steer the locked direction, (2) a RenderStep override
-- at Camera+1 paints a free mouse orbit AFTER the game's own camera
-- render (which would otherwise stomp it), (3) UIS mouse deltas drive
-- the free orbit, and (4) the keyboard keeps working naturally because
-- the sim's yaw never changes.
----------------------------------------------------------------

----------------------------------------------------------------
-- TRAJECTORIES (Vape-style): render the predicted arrow arc while you
-- draw the bow — the server's own arrow physics (SpeedPerPower 3,
-- gravity 0.05/tick²) simulated ahead, 2-tick segments.
----------------------------------------------------------------
do
    local trajLines = {}
    track(RunService.RenderStepped:Connect(function()
        local show = EZ.Flags.Trajectories ~= false
        local ch = lp.Character
        local drawStart = ch and ch:GetAttribute("Drawing")
        local held = ch and ch:GetAttribute("HeldItem")
        local cam = workspace.CurrentCamera
        if not (show and cam and ch and drawStart and held) then
            for _, line in ipairs(trajLines) do
                if line.Visible then line.Visible = false end
            end
            return
        end
        local okR, Ranged = pcall(function() return require(lp.PlayerScripts.VLClient.Modules.Ranged) end)
        local bowItem = okR and Ranged and Ranged.Bow and Ranged.Bow.Item
        if held ~= bowItem then
            for _, line in ipairs(trajLines) do
                if line.Visible then line.Visible = false end
            end
            return
        end
        local now = workspace:GetServerTimeNow()
        local power = math.clamp((now - drawStart) * 20 / 20, 0, 1)
        local speed = 3 * power
        if speed < 0.3 then
            for _, line in ipairs(trajLines) do
                if line.Visible then line.Visible = false end
            end
            return
        end
        local myHrp = ch:FindFirstChild("HumanoidRootPart")
        if not myHrp then return end
        local pos = myHrp.Position + Vector3.new(0, 1.5, 0)
        local dir = cam.CFrame.LookVector
        local vel = dir * speed
        for i = 1, 20 do
            if not trajLines[i] then
                local line = Drawing.new("Line")
                line.Thickness = 1.5
                line.Transparency = 0.8
                line.Visible = false
                trajLines[i] = line
            end
            local p1 = pos
            pos = pos + vel * 2 -- 2 ticks per segment
            vel = Vector3.new(vel.X, vel.Y - 0.05 * 2, vel.Z)
            local v1 = cam:WorldToViewportPoint(p1)
            local v2 = cam:WorldToViewportPoint(pos)
            local line = trajLines[i]
            if v1.Z > 0 and v2.Z > 0 then
                line.From = Vector2.new(v1.X, v1.Y)
                line.To = Vector2.new(v2.X, v2.Y)
                line.Color = Color3.fromRGB(255, 220, 120)
                line.Visible = true
            else
                line.Visible = false
            end
        end
    end))
end
----------------------------------------------------------------
local FreeLook = { on = false, active = false, lockedYaw = 0, lockedPitch = 0, freeYaw = 0, freePitch = 0 }
local FLKEY = Enum.KeyCode.LeftAlt
local okFx, CamFX = pcall(function() return require(lp.PlayerScripts.VLClient.Modules.CameraFX) end)
if okFx and CamFX and CamFX.setLook and CamFX.yaw then
    local flUIS = game:GetService("UserInputService")
    local function flEye()
        local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
        return myHrp and myHrp.Position + Vector3.new(0, 1.5, 0) or nil
    end
    -- the locked yaw re-apply runs at FIRST priority — before the game's
    -- own mouse handler and camera render read the state each frame. A
    -- Heartbeat raced them and lost most frames, which is why the body
    -- turned with the camera before.
    pcall(function()
        RunService:BindToRenderStep("LS_FL_Yaw", Enum.RenderPriority.First.Value + 1, function()
            if not FreeLook.active then return end
            pcall(function() CamFX.setLook(FreeLook.lockedYaw, FreeLook.lockedPitch) end)
        end)
    end)
    track(flUIS.InputChanged:Connect(function(input)
        if not (FreeLook.on and FreeLook.active) then return end
        if input.UserInputType == Enum.UserInputType.MouseMovement then
            -- immediately re-lock the sim yaw after the game's own mouse
            -- handler moved it, then accumulate the free orbit
            pcall(function() CamFX.setLook(FreeLook.lockedYaw, FreeLook.lockedPitch) end)
            FreeLook.freeYaw = FreeLook.freeYaw - input.Delta.X * 0.25
            FreeLook.freePitch = math.clamp(FreeLook.freePitch - input.Delta.Y * 0.25, -1.55, 1.55)
        end
    end))
    track(flUIS.InputBegan:Connect(function(input)
        if not FreeLook.on then return end
        if input.KeyCode == FLKEY and not FreeLook.active then
            FreeLook.active = true
            local okY, curYaw = pcall(function() return CamFX.yaw() end)
            FreeLook.lockedYaw = (okY and typeof(curYaw) == "number") and curYaw or 0
            local cam = workspace.CurrentCamera
            local lv = cam and cam.CFrame.LookVector or Vector3.new(0, 0, -1)
            FreeLook.lockedPitch = math.deg(math.asin(math.clamp(lv.Y, -1, 1)))
            FreeLook.freeYaw = FreeLook.lockedYaw
            FreeLook.freePitch = math.asin(math.clamp(lv.Y, -1, 1))
        end
    end))
    track(flUIS.InputEnded:Connect(function(input)
        if input.KeyCode == FLKEY and FreeLook.active then
            FreeLook.active = false
        end
    end))
    pcall(function()
        RunService:BindToRenderStep("LS_FreeLook", Enum.RenderPriority.Camera.Value + 1, function()
            if not (FreeLook.on and FreeLook.active) then return end
            local cam = workspace.CurrentCamera
            local eye = flEye()
            if not (cam and eye) then return end
            cam.CFrame = CFrame.new(eye) * CFrame.Angles(FreeLook.freePitch, math.rad(FreeLook.freeYaw), 0)
        end)
    end)
end

local secWorldMove = TabWorld:AddSection("Movement")
-- Anti-AFK: the mine grind is exactly where Roblox's idle kick would find you.
local idledConnections = {}
local function setAntiAFK(enabled)
    if enabled then
        for _, conn in ipairs(getconnections(lp.Idled)) do
            if conn.Enabled then
                conn:Disable()
                table.insert(idledConnections, conn)
            end
        end
        if log then log:Info("Anti-AFK: idle kick blocked (" .. #idledConnections .. " handler(s))") end
    else
        for _, conn in ipairs(idledConnections) do
            pcall(function() conn:Enable() end)
        end
        idledConnections = {}
        if log then log:Info("Anti-AFK: disabled — Roblox idle kick restored") end
    end
end
secWorldMove:AddToggle("AntiAFK", {
    Text = "Anti-AFK (never kicked for idling)",
    Default = true,
    Callback = setAntiAFK,
})
if EZ.Flags.AntiAFK then setAntiAFK(true) end
SHARED.setAntiAFK = setAntiAFK