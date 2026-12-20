if game.GameId ~= 10779163602 then return end

--[[
    LifeSteal PVP — Mine Aura
    Built on EZ-UI-Library (https://github.com/Beastaive22/EZ-UI-Library)
    Executor: Potassium / sUNC

    The SafeMine zone (workspace.SafeMine + sm_* parts in workspace.VL_World.Placed)
    is the game's block-grind area: 4 pockets (PublicMine1/2, RankMine1/2),
    ~272 sm_stone / sm_iron_ore / sm_gold_ore / sm_diamond_ore blocks that
    regenerate about every 10 minutes (Game.World.GlobalResetSeconds = 600).

    The game's own mining is Minecraft-style: hold a block for breakTicks
    (20 ticks/s; iron pickaxe = 0.4 s stone, 0.75 s ores), then send
    BlockBreakStart + BlockBreakFinish. The break is announced up front
    (Start) and confirmed at the end (Finish) — but the server does NOT
    re-check elapsed time when the Finish arrives. Verified live 2026-12-19:
    Start+Finish fired back-to-back on blocks that legitimately take
    0.4-0.75 s are accepted instantly (BlockAck + BlockFx break + part
    removed), in bursts of 12 with zero denies.

    What the server DOES enforce (probed the same day):
      * reach — Game.World.BlockReachBlocks = 4.5 blocks (+ BlockReachTolerance
        of 1); cells beyond that are denied with reason "reach". This script
        only targets blocks within the reach slider, and shrinks its radius
        automatically if a "reach" deny ever comes back.
      * state — Start/Finish on a cell that no longer holds a block is denied
        with reason "state" (harmless; we remember attempted cells for 2 s).
      * rank — the RankMine1/2 pockets need a rank (VIP/SVIP/MVP) or a timed
        Rank Mine Pass (player attributes RankMineAccess / RankMinePassEnd,
        same rule the SafeMineUI HUD uses). Without one the script SKIPS
        rank-pocket blocks entirely instead of firing denials at the server.
    The decompiled client also shows a Net.allow token-bucket on the bstart /
    bfinish keys server-side, with unknown refill rates — so the burst size
    and gap default conservative (8 pairs / 0.25 s ≈ 32 blocks/s peak) and
    any deny pauses the sweep for a second.

    Blocks give their SafeMineReward server-side on break (no drop item;
    the "SafeMineBlocks" leaderboard stat and the zone reward handle it).

    Frostbound Rock (Christmas mini-event, VL.Config.MiniEvents.FrostRock):
    a rock of 50+ frock_* blocks placed in VL_World.Placed (same break
    remotes), MaxHP 250, LifetimeSeconds 180, cash 0.5-1 per block mined,
    keep=true so blocks return after breaking — the Mine Aura sweep farms
    them the same way. A fresh rock spawns periodically ("Frostbound Rock
    has appeared!"); walk into reach and the aura shreds it.

    Every feature defaults OFF, so loading the script is inert until you
    flip a toggle.

    Toggle UI: RightShift
]]

local game = game
local getgenv = getgenv

print("[LS-MINEAURA] starting")
if getgenv().__LS_MINEAURA_LOADED then
    pcall(function() getgenv().__LS_MINEAURA_DESTROY() end)
end

----------------------------------------------------------------
-- Library (canonical EZ-UI-Library setup)
----------------------------------------------------------------
local repo = "https://raw.githubusercontent.com/Beastaive22/EZ-UI-Library/main/"
local EZ = loadstring(game:HttpGet(repo .. "Library.lua"))()
local Icons = loadstring(game:HttpGet(repo .. "addons/Icons.lua"))()
local SaveManager = loadstring(game:HttpGet(repo .. "addons/SaveManager.lua"))()
local ThemeManager = loadstring(game:HttpGet(repo .. "addons/ThemeManager.lua"))()
local QuickBar = loadstring(game:HttpGet(repo .. "addons/QuickBar.lua"))()
local NotifHistory = loadstring(game:HttpGet(repo .. "addons/NotificationHistory.lua"))()

EZ:SetIcons(Icons)
SaveManager:Bind(EZ, "LifeStealMineAuraConfigs")
ThemeManager:Bind(EZ, { File = "LifeStealMineAura_Theme.txt" })
ThemeManager:LoadSaved() -- apply saved theme before the window builds: no colour flash
for name, tbl in EZ.Themes do ThemeManager:AddTheme(name, tbl) end

----------------------------------------------------------------
-- Runtime handles
----------------------------------------------------------------
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local lp = Players.LocalPlayer

local RUNNING = true
local log -- assigned once the Status tab builds its log console
local Conns = {} -- every connection this script owns, dropped on teardown

local function track(conn)
    Conns[#Conns + 1] = conn
    return conn
end

-- WaitForChild with a timeout, falling back to FindFirstChild so a missing
-- tree degrades to a warning instead of hanging the load forever.
local function find(parent, name, timeout)
    if not parent then return nil end
    local ok, child = pcall(function() return parent:WaitForChild(name, timeout or 8) end)
    if ok and child then return child end
    return parent:FindFirstChild(name)
end

local VL = find(ReplicatedStorage, "VL", 15)
local VLRemotes = find(ReplicatedStorage, "VLRemotes", 15)

local BreakStart = VLRemotes and find(VLRemotes, "BlockBreakStart", 5)
local BreakFinish = VLRemotes and find(VLRemotes, "BlockBreakFinish", 5)
local BlockDeny = VLRemotes and find(VLRemotes, "BlockDeny", 5)
local BlockAck = VLRemotes and find(VLRemotes, "BlockAck", 5)
local Attack = VLRemotes and find(VLRemotes, "Attack", 5)
local HitConfirm = VLRemotes and find(VLRemotes, "HitConfirm", 5)

-- Grid math: cell = floor((world - origin) / BlockSize). The origin and
-- block size come from the game's own Game config so a map change cannot
-- silently desync us; the fallbacks are the values live in the map today
-- (BlockSize 3, world 239x239, origin centred on the world and y=0).
local GameConfig
pcall(function() GameConfig = require(VL.Config.Game) end)
local BLOCK = (GameConfig and GameConfig.BlockSize) or 3
local World = GameConfig and GameConfig.World
local WORLD_X = (World and World.SizeX) or 239
local WORLD_Z = (World and World.SizeZ) or 239
local ORIGIN_X = -WORLD_X * BLOCK / 2
local ORIGIN_Z = -WORLD_Z * BLOCK / 2
local REACH_BLOCKS = (World and World.BlockReachBlocks) or 4.5

local function toCell(pos)
    return math.floor((pos.X - ORIGIN_X) / BLOCK),
        math.floor((pos.Y - 0) / BLOCK),
        math.floor((pos.Z - ORIGIN_Z) / BLOCK)
end

local function cellKey(x, y, z)
    return x + z * 1024 + y * 1048576
end

local Placed = workspace:FindFirstChild("VL_World")
Placed = Placed and Placed:FindFirstChild("Placed")
local MineZones = workspace:FindFirstChild("SafeMine")
MineZones = MineZones and MineZones:FindFirstChild("MineZones")

-- Combat helpers. Requiring the client's own modules from an executor thread
-- returns the SAME tables the game's scripts hold, so hitbox math, movement
-- state and the viewmodel swing are the real deal, not copies.
local Grid
pcall(function() Grid = require(VL.Shared.Grid) end)
local Rules
pcall(function() Rules = require(VL.Shared.Rules) end)
local CombatCfg
pcall(function() CombatCfg = require(VL.Config.Combat) end)
local Movement
pcall(function() Movement = require(lp.PlayerScripts.VLClient.Modules.Movement) end)
local Viewmodel
pcall(function() Viewmodel = require(lp.PlayerScripts.VLClient.Modules.Viewmodel) end)
local Mobs
pcall(function() Mobs = require(lp.PlayerScripts.VLClient.Modules.Mobs) end)
local Actors
pcall(function() Actors = require(lp.PlayerScripts.VLClient.Modules.Actors) end)
local REACH_STUDS = (CombatCfg and CombatCfg.ReachBlocks or 3) * BLOCK
-- the client's own prediction refuses targets past (ReachBlocks - 0.15) blocks
local AURA_MAX_STUDS = (CombatCfg and (CombatCfg.ReachBlocks - 0.15) or 2.85) * BLOCK

----------------------------------------------------------------
-- State
----------------------------------------------------------------
local Stats = { fired = 0, accepted = 0, denied = 0, sweeps = 0, reaches = 0, rankSkipped = 0 }
local Bot = { last = {} }

local function botActivity(key, text)
    Bot.last[key] = { text = text, t = os.clock() }
end

-- Every raw break gets a unique seq from a range far away from the client's
-- own counter (which starts at 1), so a manual mine running at the same time
-- can never collide with a session the server is tracking for us.
local SEQ_BASE = 800000000 + math.random(0, 99999999)
local seqN = 0
local Pending = {} -- [seq] = true between Start and its ack/deny

-- Radius shrinks on "reach" denies and never grows back automatically —
-- the slider is the ceiling. Initialized to the slider default so the loop
-- and the deny handler can read it before the first slider callback fires;
-- SaveManager autoload refines it right after the window builds.
local radiusBlocks = 5

-- Cells we fired at (or that denied) recently, so a sweep never re-fires a
-- part whose server-side removal is still in flight (that produces the
-- harmless but noisy "state" denies).
local RecentCell = {} -- [key] = os.clock() until which the cell is skipped

local DenyPauseUntil = 0

-- Kill Aura state. Seqs live in a range far from both the client's own
-- attack counter and the Mine Aura seqs, so HitConfirm echoes can be
-- attributed to us unambiguously.
local Aura = {
    lastFire = 0,
    seq = 0,
    ticks = 0,
    hits = 0,
    rejects = 0,
    damage = 0,
    lastReject = "",
    victimAt = {}, -- [character] = os.clock() of our last accepted hit
    current = nil,
    lastPickDebug = {}, -- [n] = "name: why rejected / picked" — live diagnostics
    lastLoopError = "",
}
local AURA_SEQ_BASE = 500000000

local function alive()
    local char = lp.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    return hum ~= nil and hum.Health > 0
end

local function myRoot()
    local char = lp.Character
    return char and (char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Torso"))
end

local function spectator()
    return lp:GetAttribute("GameMode") == "spectator"
end

-- Rank-mine safety: the RankMine1/2 pockets need a rank (VIP/SVIP/MVP) or a
-- timed RANK MINE PASS. The game's own UI (SafeMineUI) treats
-- RankMineAccess == "rank" as permanent access and "pass" as access until
-- the RankMinePassEnd timestamp (GetServerTimeNow clock); anything else
-- ("none", the default) is locked. The server would deny those breaks, but
-- firing denials at it is pointless noise — the aura just skips them.
local function hasRankAccess()
    local access = lp:GetAttribute("RankMineAccess")
    if access == "rank" then return true end
    if access == "pass" then
        local endsAt = lp:GetAttribute("RankMinePassEnd")
        return type(endsAt) == "number" and endsAt > workspace:GetServerTimeNow()
    end
    return false
end

-- Zone membership from the MineZones attributes (world-stud centers + TopY).
-- Pockets sit 80+ studs apart, so a 20-stud box around a rank center cannot
-- reach another pocket; ground that matches no zone at all (the surface,
-- frost rocks, anywhere outside the mine) is never treated as rank.
local ZoneList = {}
if MineZones then
    for _, zone in ipairs(MineZones:GetChildren()) do
        local kind = zone:GetAttribute("Kind")
        local cx = tonumber(zone:GetAttribute("CenterX"))
        local cz = tonumber(zone:GetAttribute("CenterZ"))
        local top = tonumber(zone:GetAttribute("TopY"))
        if kind and cx and cz then
            ZoneList[#ZoneList + 1] = { name = zone.Name, kind = kind, cx = cx, cz = cz, top = top }
        end
    end
end

local function inRankZone(pos)
    for _, zone in ipairs(ZoneList) do
        if zone.kind == "rank"
            and math.abs(pos.X - zone.cx) <= 20
            and math.abs(pos.Z - zone.cz) <= 20
            and (zone.top == nil or (pos.Y <= zone.top + 2 and pos.Y >= zone.top - 20)) then
            return true
        end
    end
    return false
end

-- Master gate every feature runs behind.
local function active(flag)
    return EZ.Flags.MasterEnable == true and EZ.Flags[flag] == true
end

-- Mineable block families, built from the game's own Blocks config. Parts
-- under VL_World.Placed are named by block id: "sm_<id>" are the SafeMine
-- pocket blocks, "frock_<kind>" are the Frostbound Rock mini-event blocks
-- (cash per block, keep=true so they come back after breaking). Any future
-- event block with a hardness lights up automatically. fixedTicks types
-- (Santa's Gifts, 10 s fixed) are deliberately left out — the server paces
-- those and instant-firing them would only farm denies.
local TargetNames = {}
do
    local BlocksConfig
    pcall(function() BlocksConfig = require(VL.Config.Blocks) end)
    for id, t in pairs(BlocksConfig and BlocksConfig.Types or {}) do
        if type(t) == "table" and t.hardness and not t.unbreakable and t.fixedTicks == nil
            and (t.safeMine ~= nil or t.event == true) then
            TargetNames[id] = true
        end
    end
end

local LastRankSkip = 0
local LastRankNote = 0

local function targets()
    local root = myRoot()
    if not root or not Placed then return {} end
    local maxDist = radiusBlocks * BLOCK
    local origin = root.Position
    local now = os.clock()
    local list = {}
    local rankSkipped = 0
    for _, part in ipairs(Placed:GetChildren()) do
        if part:IsA("BasePart") and part.Parent and TargetNames[part.Name] then
            local d = (part.Position - origin).Magnitude
            if d <= maxDist then
                if inRankZone(part.Position) and not hasRankAccess() then
                    rankSkipped = rankSkipped + 1
                else
                    local x, y, z = toCell(part.Position)
                    local key = cellKey(x, y, z)
                    local untilAt = RecentCell[key]
                    if not untilAt or now >= untilAt then
                        list[#list + 1] = { part = part, x = x, y = y, z = z, key = key, d = d }
                    end
                end
            end
        end
    end
    Stats.rankSkipped = rankSkipped
    if rankSkipped > 0 then
        LastRankSkip = now
        if now - LastRankNote > 0.5 then
            LastRankNote = now
            botActivity("mine", "rank mine locked (no rank/pass) — skipping its blocks")
        end
    end
    return list
end

-- One break: Start then Finish immediately. The server accepted this exact
-- shape live (BlockAck(seq) + BlockFx "break" + part removed) with zero wait.
local function fireBreak(target)
    seqN = seqN + 1
    local seq = SEQ_BASE + seqN
    Pending[seq] = target.key
    RecentCell[target.key] = os.clock() + 2
    local ok1 = pcall(function() BreakStart:FireServer(target.x, target.y, target.z, 3, seq) end)
    local ok2 = pcall(function() BreakFinish:FireServer(target.x, target.y, target.z, seq) end)
    Stats.fired = Stats.fired + 1
    return ok1 and ok2
end

----------------------------------------------------------------
-- Server signals
----------------------------------------------------------------
if BlockAck then
    track(BlockAck.OnClientEvent:Connect(function(seq)
        if Pending[seq] then
            Pending[seq] = nil
            Stats.accepted = Stats.accepted + 1
        end
    end))
end

if BlockDeny then
    track(BlockDeny.OnClientEvent:Connect(function(x, y, z, reason, seq)
        local key = Pending[seq]
        Pending[seq] = nil
        if not key then return end -- someone else's deny (e.g. our own manual mining)
        Stats.denied = Stats.denied + 1
        RecentCell[key] = os.clock() + 1.5
        DenyPauseUntil = os.clock() + 1
        if reason == "reach" then
            -- The slider promised more than the server allows; walk the radius
            -- down to what it accepts instead of hammering denials.
            local nextBlocks = math.max(3, radiusBlocks - 0.5)
            if nextBlocks < radiusBlocks then
                radiusBlocks = nextBlocks
                Stats.reaches = Stats.reaches + 1
                if log then
                    log:Warn(string.format("Server said 'reach' — radius tightened to %.1f blocks", radiusBlocks))
                end
            end
        elseif reason == "protected" then
            if log then log:Warn("Server said 'protected' — that cell is not mineable") end
        end
        botActivity("mine", "deny: " .. tostring(reason))
    end))
end

if HitConfirm then
    track(HitConfirm.OnClientEvent:Connect(function(char, dmg, _, _, info)
        if type(info) ~= "table" then return end
        local q = tonumber(info.q)
        if not q or q < AURA_SEQ_BASE then return end -- the game's own attacks
        if q - AURA_SEQ_BASE > Aura.seq then return end -- stale/unknown seq
        if info.rejected then
            Aura.rejects = Aura.rejects + 1
            Aura.lastReject = tostring(info.reason or info.reject)
            botActivity("aura", "attack rejected: " .. Aura.lastReject)
            if log then log:Warn("Aura attack rejected: " .. Aura.lastReject) end
        else
            Aura.hits = Aura.hits + 1
            Aura.damage = Aura.damage + (tonumber(dmg) or 0)
            if typeof(char) == "Instance" then
                Aura.victimAt[char] = os.clock()
            end
        end
    end))
end

----------------------------------------------------------------
-- Window
----------------------------------------------------------------
local Window = EZ:CreateWindow({
    Title = "LifeSteal PVP",
    SubTitle = "Mine Aura",
    ToggleKey = Enum.KeyCode.RightShift,
    Width = 640,
    Height = 460,
})

QuickBar:Bind(EZ, Window)
NotifHistory:Bind(EZ, Window)

local TabMain = Window:AddTab("Mine", "pickaxe")
local TabCombat = Window:AddTab("Combat", "sword")
local TabMove = Window:AddTab("Move", "wind")
local TabESP = Window:AddTab("ESP", "eye")
local TabStatus = Window:AddTab("Status", "chart-line")

----------------------------------------------------------------
-- MAIN tab
----------------------------------------------------------------
local secCtl = TabMain:AddSection("Control")
local masterHandle
masterHandle = secCtl:AddToggle("MasterEnable", {
    Text = "MASTER ENABLE (nothing runs while this is off)",
    Default = false,
    Callback = function(v)
        if log then log:Info("Master " .. (v and "ENABLED" or "disabled")) end
    end,
})
secCtl:AddKeybind("KeyMaster", {
    Text = "Master enable",
    Default = Enum.KeyCode.F,
    Mode = "Toggle",
    Callback = function(isActive)
        masterHandle:Set(isActive)
    end,
})

local secMine = TabMain:AddSection("Mine Aura")
local fastHandle
fastHandle = secMine:AddToggle("MineAura", {
    Text = "Mine Aura (auto-mines every mine block in range)",
    Default = false,
    Tooltip = "While on, every mineable block within the radius breaks instantly: BlockBreakStart + BlockBreakFinish fired back-to-back, which the server accepts without re-checking the hold time (verified live) — 0.4-0.75 s of mining per block becomes instant. Cells beyond ~5 blocks are denied for reach, so walk around the pocket for full coverage. Rank Mine pockets are skipped unless you own a rank or an active Rank Mine Pass.",
    Callback = function(v)
        if log then log:Info("Mine Aura " .. (v and "ON" or "OFF")) end
    end,
})
secMine:AddButton({
    Text = "Mine all in reach now (one pass)",
    Tooltip = "Breaks everything currently in reach once, whether or not Mine Aura is on. Handy while walking around without running the continuous loop.",
    Callback = function()
        if EZ.Flags.MasterEnable ~= true then
            if log then log:Warn("Master is off — nothing swept") end
            return
        end
        local list = targets()
        for _, target in ipairs(list) do
            fireBreak(target)
        end
        Stats.sweeps = Stats.sweeps + 1
        if log then log:Info(string.format("Sweep: fired %d block(s) in reach", #list)) end
        botActivity("mine", string.format("manual sweep — %d block(s)", #list))
    end,
})
secMine:AddToggle("AutoRegen", {
    Text = "Keep farming after the zone regenerates",
    Default = false,
    Tooltip = "When the pocket is empty the loop idles until the mine's NextRegen timer (about every 10 minutes, GlobalResetSeconds = 600) passes, then sweeps again. Only meaningful while Mine Aura is on.",
    Callback = function(v)
        if log then log:Info("Auto-regen wait " .. (v and "ON" or "OFF")) end
    end,
})

local secTune = TabMain:AddSection("Tuning")
secTune:AddSlider("ReachBlocks", {
    Text = "Break radius",
    Min = 3, Max = 6, Default = 5, Increment = 0.5, Suffix = " blocks",
    Tooltip = "Only cells within this many blocks of your character are fired. The server allows 4.5 blocks + 1 tolerance; it denies anything further with 'reach' (and this script then shrinks its own radius).",
    Callback = function(v)
        radiusBlocks = math.min(tonumber(v) or 5, 6)
    end,
})
secTune:AddSlider("BurstSize", {
    Text = "Blocks per burst",
    Min = 1, Max = 25, Default = 8, Increment = 1,
    Tooltip = "How many Start+Finish pairs may go out per loop tick. 12 in one instant burst was accepted live; 8 keeps headroom under the server's token bucket (whose refill rate is not visible).",
})
secTune:AddSlider("BurstGap", {
    Text = "Gap between bursts",
    Min = 0.05, Max = 1, Default = 0.25, Increment = 0.05, Suffix = "s",
    Tooltip = "Pause after each burst. Any deny pauses the sweep for 1 s on top of this, so if you ever see denies, raise this first.",
})
secTune:AddToggle("LogBreaks", {
    Text = "Log every accepted break",
    Default = false,
    Tooltip = "Off by default — at full speed this floods the log. Denies and sweeps are always logged.",
})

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
secTune:AddToggle("AntiAFK", {
    Text = "Anti-AFK (never kicked for idling)",
    Default = true,
    Callback = setAntiAFK,
})
if EZ.Flags.AntiAFK then setAntiAFK(true) end

secCtl:AddButton({
    Text = "Panic (kill every feature, keep the window)",
    Callback = function() EZ:SetPanic(true) end,
})
secCtl:AddButton({
    Text = "Unload",
    Callback = function() EZ:Destroy() end,
})

----------------------------------------------------------------
-- STATUS tab
----------------------------------------------------------------
local secLog = TabStatus:AddSection("Activity")
log = secLog:AddLog({ Height = 120, MaxLines = 60 })
log:Info("LifeSteal Mine Aura loaded")

local secCounters = TabStatus:AddSection("Counters")
local countersP = secCounters:AddParagraph({ Title = "Session", Content = "-" })
local zoneP = secCounters:AddParagraph({ Title = "Mine Zone", Content = "-" })
local activityP = secCounters:AddParagraph({ Title = "Currently", Content = "starting up..." })

----------------------------------------------------------------
-- COMBAT tab
----------------------------------------------------------------
local secAura = TabCombat:AddSection("Kill Aura")
local auraHandle
auraHandle = secAura:AddToggle("KillAura", {
    Text = "Kill Aura (swing at the nearest valid target in reach)",
    Default = false,
    Tooltip = "Fires the game's own Attack remote at whatever is in sword reach — players and optionally mobs — at the weapon's natural cooldown, so every hit lands at full charge like a real swing. Respects all the protections the server enforces: nobody is attacked inside the safe zone (the middle-of-map spawn square and the mine), spawn-tagged or invulnerable victims are passed over, and combat-tagging lets you keep swinging from the safe zone exactly like the game allows. Hold a sword for best results (5 dmg / 0.625 s vs pickaxe 4 dmg / 0.833 s).",
    Callback = function(v)
        if log then log:Info("Kill Aura " .. (v and "ON" or "OFF")) end
    end,
})
secAura:AddToggle("AuraMobs", {
    Text = "Also attack mobs and training bots (skeletons, zombies...)",
    Default = true,
    Tooltip = "Adds the map's mobs and the VL_Bots training dummies as valid targets — on by default so the aura works the moment you stand next to one. Training bots are the zero-risk practice targets: walk right up to one (within ~8 studs, nearly touching) and the aura shreds it. Skeletons hold at ~13+ studs and only come into melee reach when they attack, so let them come to you.",
})
secAura:AddToggle("AuraCrit", {
    Text = "Auto Crit (crit every swing, no jumping)",
    Default = true,
    Tooltip = "Every swing claims a 3-block fall in the combat payload — the game's own crit condition is 'charged + airborne + falling'. Verified live: the server trusts the claimed state and pays the 1.5x crit damage while you stand completely still. Turn off to use your real state (crit only on actual jumps).",
})
secAura:AddToggle("AuraAutoDummy", {
    Text = "Attack my training dummy anywhere",
    Default = true,
    Tooltip = "Training dummies you placed (VL_TrainingOwner = you) are always valid targets, even inside the safe zone — the game's own rule. Lets you test the aura without leaving spawn.",
})
local secWhitelist = TabCombat:AddSection("Whitelist (never attacked)")
local onlineNames = {}
do
    for _, v in ipairs(Players:GetPlayers()) do
        if v ~= lp then table.insert(onlineNames, v.Name) end
    end
    table.sort(onlineNames)
end
local whitelistHandle
whitelistHandle = secWhitelist:AddDropdown("AuraWhitelist", {
    Text = "Protected players",
    Multi = true,
    Searchable = true,
    AllowEmptySelection = true,
    Values = onlineNames,
    Default = {},
    Tooltip = "Everyone selected here is invisible to the Kill Aura. Names persist in the config even while offline — the aura checks the list, not who is online. Add friends who are not online with the input below.",
})
secWhitelist:AddInput("WhitelistName", {
    Text = "Add a name",
    Placeholder = "username",
    Default = "",
})
secWhitelist:AddButton({
    Text = "Add to whitelist",
    Callback = function()
        local name = (EZ.Flags.WhitelistName or ""):gsub("^%s+", ""):gsub("%s+$", "")
        EZ.Flags.WhitelistName = ""
        if name == "" then
            if log then log:Warn("Type a username first") end
            return
        end
        if whitelistHandle then
            pcall(function() whitelistHandle:AddValues({ name }) end)
            local current = EZ.Flags.AuraWhitelist
            if type(current) ~= "table" then current = {} end
            current[name] = true
            -- write through the handle so the UI row ticks too; Toggle-style
            -- silent semantics do not apply to dropdowns, and the callback
            -- only stores the flag we just wrote
            pcall(function() whitelistHandle:Set(current, true) end)
        end
        if log then log:Info("Whitelisted " .. name .. " — the Kill Aura will never target them") end
    end,
})
secWhitelist:AddToggle("AuraSkipFriends", {
    Text = "Never attack my Roblox friends",
    Default = true,
    Tooltip = "Automatically skips anyone on your Roblox friends list, on top of the manual whitelist above.",
})

local secAuraTune = TabCombat:AddSection("Tuning")
secAuraTune:AddSlider("AuraRange", {
    Text = "Target range",
    Min = 5, Max = 10, Default = 8.5, Increment = 0.5, Suffix = " studs",
    Tooltip = "Server entity reach is 3 blocks (9 studs) + 0.4 tolerance; the game's own client refuses targets past 8.55 studs. 8.5 sits inside both — raising it only buys reach-denied swings.",
})
secAuraTune:AddSlider("AuraCadence", {
    Text = "Attack cadence",
    Min = 1, Max = 1.6, Default = 1.05, Increment = 0.05, Suffix = "x cooldown",
    Tooltip = "Multiplier on the held weapon's cooldown between swings. 1.0 = exactly full charge every hit (max damage, identical pacing to a fast human); damage drops by the charge curve if you go under 1.0. Higher = more human-looking pauses.",
})
secAuraTune:AddToggle("AuraLog", {
    Text = "Log every aura swing",
    Default = false,
    Tooltip = "Off by default — one line per swing floods the log at combat pace. Rejections are always logged.",
})
local secAuraStatus = TabCombat:AddSection("Status")
local auraTargetP = secAuraStatus:AddParagraph({ Title = "Current Target", Content = "-" })
local auraStatsP = secAuraStatus:AddParagraph({ Title = "Combat Session", Content = "-" })

----------------------------------------------------------------
-- MOVE tab (speed)
----------------------------------------------------------------
-- The movement sim reads its speed constants from VL.Config.Game.Movement
-- every frame; that table is shared with the game's own code, so writing
-- the fields directly changes real movement. The patch is client-only (the
-- server just sees your position moving faster) — verified live at x2:
-- ~33 studs/s sprint (16.8 x 2) accepted with no rubber-banding.
local SpeedORIG = GameConfig and GameConfig.Movement and {
    base = GameConfig.Movement.BaseMovementSpeed,
    sprint = GameConfig.Movement.SprintSpeed,
} or { base = 0.1, sprint = 16.8 }

local function applySpeed()
    if not GameConfig or not GameConfig.Movement then return end
    local mult = math.clamp(tonumber(EZ.Flags.SpeedMult) or 2, 1, 5)
    if EZ.Flags.SpeedHack then
        GameConfig.Movement.BaseMovementSpeed = SpeedORIG.base * mult
        GameConfig.Movement.SprintSpeed = SpeedORIG.sprint * mult
    else
        GameConfig.Movement.BaseMovementSpeed = SpeedORIG.base
        GameConfig.Movement.SprintSpeed = SpeedORIG.sprint
    end
end

local secSpeed = TabMove:AddSection("Speed")
secSpeed:AddToggle("SpeedHack", {
    Text = "Speed (patch the movement constants)",
    Default = false,
    Tooltip = "Multiplies the movement sim's walk AND sprint speed. Verified live at x2 (sprint ~34 studs/s) — the server accepted it with no rubber-banding. It is client-only: the server just sees your position moving faster, so anticheat could flag sustained impossible speed if it ever starts checking. If you ever rubber-band, lower the multiplier.",
    Callback = function(v)
        applySpeed()
        if log then log:Info("Speed " .. (v and "ON x" .. tostring(tonumber(EZ.Flags.SpeedMult) or 2) or "OFF")) end
    end,
})
secSpeed:AddSlider("SpeedMult", {
    Text = "Speed multiplier",
    Min = 1, Max = 5, Default = 2, Increment = 0.01, Suffix = "x",
    Tooltip = "1 = normal. Walk (6 studs/s) and sprint (16.8 studs/s) both scale by this. x2 verified live; higher values untested — the server may start rubber-banding you back. Click the value to type an exact number.",
    Callback = function(v)
        if EZ.Flags.SpeedHack then applySpeed() end
    end,
})
local speedP = secSpeed:AddParagraph({ Title = "Speed Patch", Content = "-" })

----------------------------------------------------------------
-- Mine Aura loop
----------------------------------------------------------------
-- Sweep cadence: while enabled, scan → fire up to BurstSize cells → wait
-- BurstGap. When the
-- pocket is empty the loop either idles quietly or (AutoRegen) sleeps until
-- the zone's NextRegen clock and sweeps again.
local function nextRegenAt()
    local best
    if MineZones then
        for _, zone in ipairs(MineZones:GetChildren()) do
            local t = tonumber(zone:GetAttribute("NextRegen"))
            if t and (not best or t < best) then best = t end
        end
    end
    return best
end

task.spawn(function()
    while RUNNING do
        local ok, err = pcall(function()
            if not (active("MineAura") and BreakStart and BreakFinish) then return end
            if not alive() then
                botActivity("mine", "waiting to respawn")
                return
            end
            if spectator() then
                botActivity("mine", "spectator mode — nothing to mine")
                return
            end
            if os.clock() < DenyPauseUntil then
                botActivity("mine", string.format("deny pause — %.1fs left", DenyPauseUntil - os.clock()))
                return
            end

            local list = targets()
            if #list == 0 then
                local regen = nextRegenAt()
                if EZ.Flags.AutoRegen and regen then
                    local now = workspace:GetServerTimeNow()
                    local waitS = regen - now + 3
                    if waitS > 0 then
                        botActivity("mine", string.format("pocket empty — zone regen in %dm %02ds", math.floor(waitS // 60), math.floor(waitS % 60)))
                        return
                    end
                end
                botActivity("mine", "no mine blocks in reach — walk around the pocket")
                return
            end

            local burst = math.floor(math.clamp(tonumber(EZ.Flags.BurstSize) or 8, 1, 25))
            local fired = 0
            for i, target in ipairs(list) do
                if fired >= burst then break end
                fireBreak(target)
                fired = fired + 1
                if EZ.Flags.LogBreaks and log then
                    log:Info(string.format("Broke %s at %d,%d,%d (%.1f studs)", target.part.Name, target.x, target.y, target.z, target.d))
                end
            end
            Stats.sweeps = Stats.sweeps + 1
            botActivity("mine", string.format("burst — %d block(s) fired, %d in reach", fired, #list))
        end)
        if not ok and log then
            log:Error("loop error: " .. tostring(err))
        end
        local gap = math.clamp(tonumber(EZ.Flags.BurstGap) or 0.25, 0.05, 5)
        task.wait(gap)
    end
end)

----------------------------------------------------------------
-- Kill Aura
----------------------------------------------------------------
-- Mirrors the client's own u1.attack() path (Modules.Combat) minus the
-- crosshair requirement: pick the nearest target the ray from the camera
-- to it can reach, then fire the same Attack(target, look, sprint, miss,
-- {o, t, s, q}) shape. The server validates with lag compensation, reach,
-- aim tolerance and its own timing of our attacks, so the payload is sent
-- honestly: real camera origin, look vector straight at the target, real
-- combat state, one attack per full weapon cooldown.
local function auraRayExclude(origin, dir, len)
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    local exclude = {}
    local cam = workspace.CurrentCamera
    if cam then table.insert(exclude, cam) end
    for _, folderName in { "VL_Bots", "VL_Mobs", "VL_LocalFX", "VL_Drops" } do
        local f = workspace:FindFirstChild(folderName)
        if f then table.insert(exclude, f) end
    end
    for _, v in ipairs(Players:GetPlayers()) do
        if v.Character then table.insert(exclude, v.Character) end
    end
    params.FilterDescendantsInstances = exclude
    return workspace:Raycast(origin, dir * len, params)
end

local function auraTargets()
    -- the client's own liveTargets() feeds Actors.list() into its picker —
    -- that list is players PLUS training bots (fake player actors with
    -- .Character). Keep the same source of truth, then add the mobs and a
    -- direct VL_Bots sweep as belt-and-braces, deduped by character.
    local list = {}
    local seen = {}
    local function push(char)
        if typeof(char) == "Instance" and not seen[char] then
            seen[char] = true
            table.insert(list, { c = char })
        end
    end
    if Actors and Actors.list then
        pcall(function()
            for _, v in ipairs(Actors.list()) do
                if v ~= lp then push(v.Character) end
            end
        end)
    end
    if EZ.Flags.AuraMobs then
        if Mobs and Mobs.targets then
            pcall(function()
                for _, t in ipairs(Mobs.targets({})) do
                    push(t.c)
                end
            end)
        end
        local botsFolder = workspace:FindFirstChild("VL_Bots")
        if botsFolder then
            for _, b in ipairs(botsFolder:GetChildren()) do
                push(b)
            end
        end
    end
    if #list == 0 then
        for _, v in ipairs(Players:GetPlayers()) do
            if v ~= lp then push(v.Character) end
        end
    end
    return list
end

local function auraPick(range)
    if not (Rules and Grid) then return nil, { name = "rules/grid missing" } end
    local cam = workspace.CurrentCamera
    if not cam then return nil, { name = "no camera" } end
    local origin = cam.CFrame.Position
    local best, bestD
    local nearInfo = {}
    local debug = {}
    local function debugNote(char, why)
        if #debug < 12 then
            table.insert(debug, char.Name .. ": " .. why)
        end
    end
    for _, t in ipairs(auraTargets()) do
        local char = (typeof(t) == "Instance" and t) or (type(t) == "table" and t.c or nil)
        if typeof(char) == "Instance" then
            local ok, err = pcall(function()
                local hum = char:FindFirstChildOfClass("Humanoid")
                local hrp = (type(t) == "table" and t.hrp) or char:FindFirstChild("HumanoidRootPart")
                if not (hum and hum.Health > 0 and hrp) then
                    debugNote(char, hum and ("dead hp=" .. string.format("%.0f", hum.Health)) or "no humanoid")
                    return
                end
                if char:GetAttribute("VL_VanishHidden") == true then
                    debugNote(char, "vanish-hidden")
                    return
                end
                if char:GetAttribute("Blocking") ~= nil then
                    debugNote(char, "blocking")
                    return
                end -- shield up, hit deflects
                local player = Players:GetPlayerFromCharacter(char)
                if player then
                    local gm = player:GetAttribute("GameMode")
                    if gm == "creative" or gm == "spectator" or player:GetAttribute("Vanished") then
                        debugNote(char, "gm=" .. tostring(gm))
                        return
                    end
                    local wl = EZ.Flags.AuraWhitelist
                    if type(wl) == "table" and wl[player.Name] then
                        debugNote(char, "whitelisted")
                        return
                    end
                    if EZ.Flags.AuraSkipFriends ~= false then -- nil counts as on (default-on)
                        local isFriend = false
                        pcall(function() isFriend = player:IsFriendsWith(lp.UserId) == true end)
                        if isFriend then
                            debugNote(char, "Roblox friend (skipped)")
                            return
                        end
                    end
                elseif not EZ.Flags.AuraMobs then
                    debugNote(char, "mobs toggle off")
                    return
                end
                local dummy = char:GetAttribute("VL_TrainingOwner") == lp.UserId
                if dummy and not EZ.Flags.AuraAutoDummy then
                    debugNote(char, "dummy toggle off")
                    return
                end
                -- nobody inside the safe zone unless it is our own dummy
                if Grid.inSafeZone(hrp.Position) and not dummy then
                    debugNote(char, "in safe zone")
                    return
                end
                local center, half = Rules.hitbox(hrp.Position, Rules.poseOf(char))
                local dir = (hrp.Position - origin).Unit
                local rayD = Rules.rayBox(origin, dir, center, half)
                if not rayD or rayD > math.min(range, AURA_MAX_STUDS) then
                    debugNote(char, string.format("out of reach ray=%s", rayD and string.format("%.1f", rayD) or "nil"))
                    return
                end
                -- solid ground between us and the box kills the swing
                local hit = auraRayExclude(origin, dir, rayD + 1)
                if hit and (hit.Position - origin).Magnitude < rayD - 0.5 then
                    debugNote(char, "LOS blocked by " .. hit.Instance.Name)
                    return
                end
                if rayD < (bestD or math.huge) then
                    best = { char = char, hrp = hrp, d = rayD, look = dir, dummy = dummy }
                    bestD = rayD
                    debugNote(char, string.format("PICKED ray=%.1f", rayD))
                end
            end)
            if not ok then
                debugNote(char, "pick error: " .. tostring(err))
                if log then
                    log:Error("aura pick error: " .. tostring(err))
                end
            end
            -- status helper: remember the closest candidate and why it was not
            -- picked, so the Status tab can say "dead" vs "out of reach"
            local hum = char:FindFirstChildOfClass("Humanoid")
            local hrp = char:FindFirstChild("HumanoidRootPart")
            if hrp then
                local d = (hrp.Position - cam.CFrame.Position).Magnitude
                if d < (nearInfo.d or math.huge) then
                    nearInfo = {
                        name = char.Name,
                        d = d,
                        dead = hum == nil or hum.Health <= 0,
                    }
                end
            end
        end
    end
    Aura.lastPickDebug = debug
    return best, nearInfo
end

local function auraCooldown()
    local cd = 0.625
    pcall(function()
        local State = require(lp.PlayerScripts.VLClient.Modules.State)
        local stats = Rules and Rules.weaponStats(State.held())
        if stats and stats.cooldown then cd = stats.cooldown end
    end)
    return cd
end

local function auraFire(target)
    local cam = workspace.CurrentCamera
    if not cam then return end
    Aura.seq = Aura.seq + 1
    local state
    if EZ.Flags.AuraCrit then
        -- VERIFIED LIVE 2026-12-19: the server trusts the claimed fall state
        -- (s.f / s.g), so claiming a 3-block fall turns every full-charge
        -- swing into the 1.5x crit (4 dmg pickaxe → 6) with no jump at all.
        state = { g = false, f = 1.5, w = false }
    else
        pcall(function()
            state = Movement and Movement.combatState and Movement.combatState() or nil
        end)
    end
    local sprinting = false
    pcall(function()
        sprinting = Movement ~= nil and Movement.sprinting == true
    end)
    Attack:FireServer(target.char, target.look, sprinting, false, {
        o = cam.CFrame.Position,
        t = target.hrp.Position,
        s = state,
        q = AURA_SEQ_BASE + Aura.seq,
    })
    pcall(function()
        if Viewmodel and Viewmodel.swing then Viewmodel.swing() end
    end)
    Aura.lastFire = os.clock()
    Aura.current = { name = target.char.Name, d = target.d, dummy = target.dummy }
    if EZ.Flags.AuraLog and log then
        log:Info(string.format("Swing at %s (%.1f studs)", target.char.Name, target.d))
    end
end

task.spawn(function()
    while RUNNING do
        Aura.ticks = Aura.ticks + 1
        local ok, err = pcall(function()
            if not (active("KillAura") and Attack and Rules and Grid) then return end
            local char = lp.Character
            local hum = char and char:FindFirstChildOfClass("Humanoid")
            local myHrp = char and char:FindFirstChild("HumanoidRootPart")
            if not (hum and hum.Health > 0 and myHrp) then
                Aura.current = nil
                return
            end
            if lp:GetAttribute("GameMode") == "spectator" then return end
            if char:GetAttribute("Blocking") ~= nil then return end -- shield up: swings are refused
            local mult = math.clamp(tonumber(EZ.Flags.AuraCadence) or 1.05, 1, 3)
            if os.clock() - Aura.lastFire < auraCooldown() * mult then return end

            local target, info = auraPick(tonumber(EZ.Flags.AuraRange) or 8.5)
            if not target then
                if info and info.name then
                    Aura.current = {
                        name = info.name .. (info.dead and " — dead, waiting for respawn" or string.format(" — %.0f studs, out of reach", info.d)),
                    }
                else
                    Aura.current = nil
                end
                return
            end
            -- the game's own rule: attacking from the safe zone is refused
            -- unless we are combat-tagged, or the target is our own dummy
            if Grid.inSafeZone(myHrp.Position) then
                local tagged = (lp:GetAttribute("CombatUntil") or 0) > workspace:GetServerTimeNow()
                if not tagged and not target.dummy then
                    Aura.current = { name = "safe zone — swing refused there", d = nil }
                    return
                end
            end
            -- fresh victims shrug a hit off (0.5 s window, like the client's
            -- own tracker) — wait it out instead of burning the swing
            local lastHit = Aura.victimAt[target.char]
            if lastHit and os.clock() - lastHit < (CombatCfg and CombatCfg.HurtInvulnerability or 0.5) + 0.05 then
                return
            end
            auraFire(target)
        end)
        if not ok then
            Aura.lastLoopError = tostring(err)
            if log then
                log:Error("aura loop error: " .. tostring(err))
            end
        end
        task.wait(0.05)
    end
end)

----------------------------------------------------------------
-- ESP
----------------------------------------------------------------
-- Highlight glow + distance-scaled Billboard labels per entity (the 1HPK
-- ESP pattern, rebuilt for this game): players (with hearts/kills/rank),
-- training bots, mobs, ground drops (item name + count + glint). Highlights
-- cap at 28 by distance (Roblox renders ~31 max); labels are pooled per
-- entity and refreshed at 10 Hz. Whitelisted players render in blue with a
-- shield mark instead of being ignored by the ESP.
local ItemsCfg
pcall(function() ItemsCfg = require(VL.Config.Items) end)

local ESP_KINDS = {
    player = { color = Color3.fromRGB(255, 80, 80), hl = Color3.fromRGB(255, 60, 60) },
    safe = { color = Color3.fromRGB(150, 170, 190), hl = Color3.fromRGB(150, 170, 190) },
    friend = { color = Color3.fromRGB(120, 200, 255), hl = Color3.fromRGB(120, 200, 255) },
    bot = { color = Color3.fromRGB(255, 170, 60), hl = Color3.fromRGB(255, 150, 40) },
    mob = { color = Color3.fromRGB(190, 120, 255), hl = Color3.fromRGB(170, 100, 255) },
    drop = { color = Color3.fromRGB(255, 210, 80), hl = Color3.fromRGB(255, 200, 60) },
}

local ESPState = { entries = {}, tracers = {}, lastCleanup = 0 }

local function espEntryDestroy(entry)
    if entry.highlight then pcall(function() entry.highlight:Destroy() end) end
    if entry.ui then pcall(function() entry.ui.container:Destroy() end) end
    ESPState.entries[entry.model] = nil
end

local function espEnsure(model, kind, root)
    local entry = ESPState.entries[model]
    if entry then
        if entry.root and entry.root.Parent == nil then
            entry.root = root
        end
        return entry
    end
    entry = { model = model, kind = kind, root = root, dist = 0, name = "?" }
    ESPState.entries[model] = entry
    return entry
end

local function espCollect()
    local cam = workspace.CurrentCamera
    if not cam then return end
    local myRoot = myRoot()
    if not myRoot then return end
    local origin = myRoot.Position
    local maxDist = math.clamp(tonumber(EZ.Flags.ESPDistance) or 250, 20, 2000)
    local wanted = {}
    -- players
    if EZ.Flags.ESPPlayers then
        for _, v in ipairs(Players:GetPlayers()) do
            if v ~= lp and v.Character then
                local hrp = v.Character:FindFirstChild("HumanoidRootPart")
                local hum = v.Character:FindFirstChildOfClass("Humanoid")
                if hrp and hum then
                    local kind = "player"
                    if Grid and Grid.inSafeZone(hrp.Position) then
                        kind = "safe"
                    else
                        local wl = EZ.Flags.AuraWhitelist
                        if type(wl) == "table" and wl[v.Name] then kind = "friend" end
                        if EZ.Flags.AuraSkipFriends ~= false then
                            local isFriend = false
                            pcall(function() isFriend = v:IsFriendsWith(lp.UserId) == true end)
                            if isFriend then kind = "friend" end
                        end
                    end
                    wanted[v.Character] = {
                        kind = kind, root = hrp, dist = (hrp.Position - origin).Magnitude,
                        name = v.Name, hum = hum, player = v,
                    }
                end
            end
        end
    end
    -- bots + mobs
    if EZ.Flags.ESPBots or EZ.Flags.ESPMobs then
        for _, spec in { { "VL_Bots", EZ.Flags.ESPBots, "bot" }, { "VL_Mobs", EZ.Flags.ESPMobs, "mob" } } do
            local folder = workspace:FindFirstChild(spec[1])
            if folder and spec[2] then
                for _, m in ipairs(folder:GetChildren()) do
                    local hum = m:FindFirstChildOfClass("Humanoid")
                    local root = m:FindFirstChild("HumanoidRootPart")
                    if hum and root and hum.Health > 0 and root.Parent then
                        wanted[m] = {
                            kind = spec[3], root = root, dist = (root.Position - origin).Magnitude,
                            name = m.Name, hum = hum,
                        }
                    end
                end
            end
        end
    end
    -- drops
    if EZ.Flags.ESPDrops then
        local drops = workspace:FindFirstChild("VL_Drops")
        if drops then
            for _, d in ipairs(drops:GetChildren()) do
                if d:IsA("BasePart") and d.Parent then
                    local itemId = d:GetAttribute("Item")
                    local def = itemId and ItemsCfg and ItemsCfg.Defs[itemId]
                    wanted[d] = {
                        kind = "drop", root = d, dist = (d.Position - origin).Magnitude,
                        name = def and def.name or itemId or "item",
                        count = tonumber(d:GetAttribute("Count")) or 1,
                        glint = d:GetAttribute("Glint") == true,
                    }
                end
            end
        end
    end
    -- distance filter
    for model, data in pairs(wanted) do
        if data.dist > maxDist then wanted[model] = nil end
    end
    -- highlight cap: nearest 28
    local sorted, n = {}, 0
    for model, data in pairs(wanted) do
        n = n + 1
        sorted[n] = { model = model, data = data }
    end
    table.sort(sorted, function(a, b) return a.data.dist < b.data.dist end)
    for i, row in ipairs(sorted) do
        row.data.glow = i <= 28 and EZ.Flags.ESPGlow ~= false
    end
    return wanted, myRoot
end

local function espUpdate()
    local wanted, myRoot = espCollect()
    if not wanted or not myRoot then return end
    -- create/update
    for model, data in pairs(wanted) do
        local entry = espEnsure(model, data.kind, data.root)
        entry.kind = data.kind
        entry.dist = data.dist
        entry.name = data.name
        entry.hum = data.hum
        entry.player = data.player
        entry.count = data.count
        entry.glint = data.glint
        -- highlight (capped)
        local existing = model:FindFirstChild("LS_ESP_Glow")
        if data.glow and not existing then
            pcall(function()
                local hl = Instance.new("Highlight")
                hl.Name = "LS_ESP_Glow"
                hl.FillColor = ESP_KINDS[data.kind].hl
                hl.FillTransparency = 0.82
                hl.OutlineColor = ESP_KINDS[data.kind].hl
                hl.OutlineTransparency = 0.05
                hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
                hl.Parent = model
            end)
        elseif not data.glow and existing then
            pcall(function() existing:Destroy() end)
        end
    end
    -- cleanup gone/out-of-range models
    for model, entry in pairs(ESPState.entries) do
        if not wanted[model] then
            espEntryDestroy(entry)
        end
    end
end

-- Per-frame 2D pass (LiquidBounce-style): project the entity's bounding box
-- to a tight screen rect, draw the outline box, a VERTICAL health bar on the
-- left side (fill from the bottom), the name above and info below. All
-- Drawing objects are pooled per entity and hidden when off screen.
-- Per-frame 2D HUD (LiquidBounce-style, Roblox-native): project the entity's
-- bounding box to a tight screen rect and draw the box outline, a VERTICAL
-- health bar on the left side (fill from the bottom), the name above and an
-- info line below — as pooled ScreenGui frames/labels under ONE gui. Roblox
-- GUIs render reliably everywhere; the Drawing text path did not.
local function espGui()
    if ESPState.gui and ESPState.gui.Parent then return ESPState.gui end
    local gui = Instance.new("ScreenGui")
    gui.Name = "LS_ESP_HUD"
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.DisplayOrder = 999
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    local parent = lp:FindFirstChildOfClass("PlayerGui")
    if not parent then
        pcall(function() parent = gethui() end)
    end
    gui.Parent = parent
    ESPState.gui = gui
    return gui
end

local function espUiPool(entry, gui)
    if entry.ui then return entry.ui end
    local container = Instance.new("Frame")
    container.Name = "LS_ESP_Entity"
    container.Size = UDim2.fromScale(1, 1)
    container.BackgroundTransparency = 1
    container.Parent = gui
    local u = { container = container }
    local function frame(z)
        local f = Instance.new("Frame")
        f.BorderSizePixel = 0
        f.Visible = false
        f.ZIndex = z
        f.Parent = container
        return f
    end
    u.box = frame(10)
    -- UIStroke Border mode only renders when the frame's background actually
    -- draws something (Roblox skips the stroke on fully transparent frames).
    -- 0.9 gives the box a subtle fill like real client ESPs and guarantees
    -- the stroke shows; both are recolored per-entity every frame.
    u.box.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
    u.box.BackgroundTransparency = 0.9
    local stroke = Instance.new("UIStroke")
    stroke.Thickness = 2
    stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    stroke.Color = Color3.new(1, 1, 1)
    stroke.Parent = u.box
    u.stroke = stroke
    u.hpbg = frame(9)
    u.hpbg.BackgroundColor3 = Color3.fromRGB(12, 12, 16)
    u.hpbg.BackgroundTransparency = 0.2
    u.hpfill = frame(10)
    u.hpfill.Parent = u.hpbg
    u.name = Instance.new("TextLabel")
    u.name.BackgroundTransparency = 1
    u.name.Font = Enum.Font.GothamBold
    u.name.TextSize = 12
    u.name.TextStrokeTransparency = 0.4
    u.name.TextXAlignment = Enum.TextXAlignment.Center
    u.name.ZIndex = 11
    u.name.Parent = container
    u.info = Instance.new("TextLabel")
    u.info.BackgroundTransparency = 1
    u.info.Font = Enum.Font.Gotham
    u.info.TextSize = 11
    u.info.TextStrokeTransparency = 0.5
    u.info.TextXAlignment = Enum.TextXAlignment.Center
    u.info.ZIndex = 11
    u.info.Parent = container
    entry.ui = u
    return u
end

local function espDrawFrame()
    local cam = workspace.CurrentCamera
    if not cam then return end
    local gui = espGui()
    for model, entry in pairs(ESPState.entries) do
        local root = entry.root
        if not (root and root.Parent) then
            if entry.ui then entry.ui.container.Visible = false end
            continue
        end
        local pos = root.Position
        local halfW, halfH, centerY
        if entry.kind == "drop" then
            local size = root:IsA("BasePart") and root.Size or Vector3.new(1, 1, 1)
            halfW = math.max(size.X, size.Z) / 2 + 0.5
            halfH = size.Y / 2 + 0.5
            centerY = pos.Y
        else
            halfW = 1.6
            halfH = 2.9
            centerY = pos.Y + 0.3
        end
        local minX, minY = math.huge, math.huge
        local maxX, maxY = -math.huge, -math.huge
        local onScreen = false
        for cx = -1, 1, 2 do
            for cy = -1, 1, 2 do
                for cz = -1, 1, 2 do
                    local corner = Vector3.new(pos.X + cx * halfW, centerY + cy * halfH, pos.Z + cz * halfW)
                    local v = cam:WorldToViewportPoint(corner)
                    if v.Z > 0 then
                        onScreen = true
                        if v.X < minX then minX = v.X end
                        if v.X > maxX then maxX = v.X end
                        if v.Y < minY then minY = v.Y end
                        if v.Y > maxY then maxY = v.Y end
                    end
                end
            end
        end
        if not onScreen then
            if entry.ui then entry.ui.container.Visible = false end
            continue
        end
        if maxX - minX < 2 then
            local c = (minX + maxX) / 2
            minX, maxX = c - 1, c + 1
        end
        if maxY - minY < 2 then
            local c = (minY + maxY) / 2
            minY, maxY = c - 1, c + 1
        end
        local w, h = maxX - minX, maxY - minY
        local col = ESP_KINDS[entry.kind].color
        local u = espUiPool(entry, gui)
        u.container.Visible = true
        u.box.Position = UDim2.fromOffset(minX, minY)
        u.box.Size = UDim2.fromOffset(w, h)
        u.stroke.Color = col
        local frac = 1
        if entry.hum then
            frac = math.clamp(entry.hum.Health / math.max(1, entry.hum.MaxHealth), 0, 1)
        end
        local barW = 4
        u.hpbg.Visible = entry.hum ~= nil
        u.hpbg.Position = UDim2.fromOffset(minX - barW - 2, minY)
        u.hpbg.Size = UDim2.fromOffset(barW, h)
        u.hpfill.Visible = entry.hum ~= nil
        u.hpfill.Position = UDim2.fromScale(0, 1 - frac)
        u.hpfill.Size = UDim2.fromScale(1, frac)
        u.hpfill.BackgroundColor3 = Color3.fromRGB(
            math.floor(230 - 150 * frac), math.floor(90 + 150 * frac), 70)
        u.name.Visible = true
        u.name.Position = UDim2.fromOffset(minX - 30, minY - 18)
        u.name.Size = UDim2.fromOffset(w + 60, 14)
        u.name.Text = (entry.kind == "friend" and "[F] " or "") .. tostring(entry.name)
        u.name.TextColor3 = col
        local parts = {}
        if entry.hum then
            if EZ.Flags.ESPStats then
                if entry.player then
                    table.insert(parts, string.format("%d hearts | %d kills", tonumber(entry.player:GetAttribute("Hearts")) or 0, tonumber(entry.player:GetAttribute("TotalKills")) or 0))
                else
                    table.insert(parts, string.format("%d hp", math.floor(entry.hum.Health + 0.5)))
                end
            end
        elseif entry.kind == "drop" then
            table.insert(parts, (entry.glint and "ENCHANTED " or "") .. tostring(entry.name) .. " x" .. tostring(entry.count or 1))
        end
        if EZ.Flags.ESPDistanceOn then
            table.insert(parts, string.format("%d studs", math.floor((entry.dist or 0) + 0.5)))
        end
        u.info.Visible = #parts > 0
        u.info.Position = UDim2.fromOffset(minX - 40, maxY + 1)
        u.info.Size = UDim2.fromOffset(w + 80, 12)
        u.info.Text = table.concat(parts, " | ")
        u.info.TextColor3 = col
    end
end

local function espTracersFrame()
    local drawing = Drawing
    if not (drawing and drawing.new) then return end
    local cam = workspace.CurrentCamera
    if not cam then return end
    local vp = cam.ViewportSize
    local from = Vector2.new(vp.X / 2, vp.Y)
    local want = {}
    if EZ.Flags.ESPTracers then
        for model, entry in pairs(ESPState.entries) do
            local root = entry.root
            if root and root.Parent then
                local pos, onScreen = cam:WorldToViewportPoint(root.Position)
                if onScreen then
                    table.insert(want, { model = model, to = Vector2.new(pos.X, pos.Y) })
                end
            end
        end
        table.sort(want, function(a, b)
            local ea, eb = ESPState.entries[a.model], ESPState.entries[b.model]
            return (ea and ea.dist or 0) < (eb and eb.dist or 0)
        end)
    end
    for i = 1, math.min(#want, 20) do
        local line = ESPState.tracers[i]
        if not line then
            line = drawing.new("Line")
            line.Thickness = 1.5
            ESPState.tracers[i] = line
        end
        local entry = ESPState.entries[want[i].model]
        line.Color = entry and ESP_KINDS[entry.kind].color or Color3.new(1, 1, 1)
        line.From = from
        line.To = want[i].to
        line.Visible = true
    end
    for i = #want + 1, #ESPState.tracers do
        pcall(function() ESPState.tracers[i].Visible = false end)
    end
end

-- ESP UI
local secEsp = TabESP:AddSection("ESP")
secEsp:AddToggle("ESPPlayers", {
    Text = "Players (name · hearts · kills)",
    Default = true,
    Tooltip = "Glow + label on every player. Players inside the safe zone render gray, whitelisted / Roblox friends render blue with a ✓ mark.",
})
secEsp:AddToggle("ESPBots", {
    Text = "Training bots",
    Default = true,
    Tooltip = "Orange glow + hp on the map's training bots.",
})
secEsp:AddToggle("ESPMobs", {
    Text = "Mobs (skeletons, zombies...)",
    Default = true,
    Tooltip = "Purple glow + hp on mobs.",
})
secEsp:AddToggle("ESPDrops", {
    Text = "Drops on the ground",
    Default = true,
    Tooltip = "Gold label with the item name, stack count and a ✨ marker for enchanted (glint) items.",
})
local secEspDisplay = TabESP:AddSection("Display")
secEspDisplay:AddSlider("ESPDistance", {
    Text = "Show within",
    Min = 50, Max = 1200, Default = 250, Increment = 10, Suffix = " studs",
})
secEspDisplay:AddToggle("ESPGlow", {
    Text = "Body glow (highlight tint)",
    Default = false,
    Tooltip = "Tints the actual character model. OFF by default because Roblox renders at most ~31 highlights — beyond that the nearest targets win, which looks like the ESP 'skipping' players. The 2D boxes cover everyone and have no cap.",
})
secEspDisplay:AddToggle("ESPDistanceOn", {
    Text = "Show distance (studs)",
    Default = true,
})
secEspDisplay:AddToggle("ESPStats", {
    Text = "Show hearts/kills on players",
    Default = true,
})
secEspDisplay:AddToggle("ESPTracers", {
    Text = "Tracers (screen-bottom to target)",
    Default = false,
    Tooltip = "Colored lines from the bottom of the screen to each visible target, nearest 20. Needs the executor's Drawing library.",
})

-- sweep artifacts left by crashed previous loads (a load that dies mid-build
-- never runs its own teardown, so orphaned LS_ESP glows/labels pile up)
do
    local function sweep(root)
        if not root then return end
        for _, d in ipairs(root:GetDescendants()) do
            if d.Name == "LS_ESP" or d.Name == "LS_ESP_Glow" then
                pcall(function() d:Destroy() end)
            end
        end
    end
    sweep(workspace)
    for _, v in ipairs(Players:GetPlayers()) do
        if v.Character then sweep(v.Character) end
    end
end

task.spawn(function()
    while RUNNING do
        pcall(espUpdate)
        task.wait(0.1)
    end
end)

local espFrameConn
espFrameConn = RunService.RenderStepped:Connect(function()
    local okD, errD = pcall(espDrawFrame)
    if not okD then
        ESPState.lastDrawError = tostring(errD)
    end
    pcall(espTracersFrame)
end)
track(espFrameConn)

----------------------------------------------------------------
-- Live renderers
----------------------------------------------------------------
task.spawn(function()
    while RUNNING do
        pcall(function()
            local best, bestT, bestKey = nil, 0, nil
            for key, entry in pairs(Bot.last) do
                if entry.t > bestT then best, bestT, bestKey = entry, entry.t, key end
            end
            if best then
                activityP:Set(best.text .. "\n(" .. math.max(0, math.floor(os.clock() - best.t)) .. "s ago — " .. bestKey .. ")")
            else
                activityP:Set("idle — nothing enabled")
            end

            local rankState
            local access = lp:GetAttribute("RankMineAccess")
            if access == "rank" then
                rankState = "unlocked (rank)"
            elseif access == "pass" and type(lp:GetAttribute("RankMinePassEnd")) == "number" then
                local leftP = lp:GetAttribute("RankMinePassEnd") - workspace:GetServerTimeNow()
                rankState = leftP > 0 and string.format("PASS %02d:%02d", math.floor(leftP // 60), math.floor(leftP % 60)) or "EXPIRED"
            else
                rankState = "LOCKED (no rank/pass)"
            end
            countersP:Set(string.format(
                "Fired: %d   Accepted: %d   Denied: %d\nSweeps: %d   Reach shrinks: %d\nRadius: %.1f blocks   Remotes: %s\nRank mine: %s   Locked blocks in reach: %d",
                Stats.fired, Stats.accepted, Stats.denied, Stats.sweeps, Stats.reaches,
                radiusBlocks, (BreakStart and BreakFinish) and "ok" or "MISSING",
                rankState, Stats.rankSkipped))

            local regen = nextRegenAt()
            local smCount = 0
            if Placed then
                for _, part in ipairs(Placed:GetChildren()) do
                    if part:IsA("BasePart") and TargetNames[part.Name] then
                        smCount = smCount + 1
                    end
                end
            end
            if regen then
                local left = regen - workspace:GetServerTimeNow()
                zoneP:Set(string.format(
                    "Mine blocks standing: %d\nZone regen: %s\nPockets: PublicMine 1-2 (free), RankMine 1-2 (rank)",
                    smCount,
                    left > 0 and string.format("%dm %02ds", math.floor(left // 60), math.floor(left % 60)) or "due"))
            else
                zoneP:Set("Mine blocks standing: " .. smCount .. "\nZone regen: unknown")
            end

            if Aura.current then
                auraTargetP:Set(string.format("%s\n%s",
                    Aura.current.name,
                    Aura.current.d and string.format("%.1f studs away", Aura.current.d) or ""))
            else
                auraTargetP:Set("nothing in reach")
            end
            local myHrp2 = myRoot()
            local where = myHrp2 and Grid and Grid.inSafeZone(myHrp2.Position) and " (safe zone)" or ""
            auraStatsP:Set(string.format(
                "Hits: %d   Rejected: %d   Damage: %.0f\nLast reject: %s\nSwings: %d   Cadence: %.2fx%s",
                Aura.hits, Aura.rejects, Aura.damage,
                Aura.lastReject ~= "" and Aura.lastReject or "-",
                Aura.seq, tonumber(EZ.Flags.AuraCadence) or 1.05, where))

            speedP:Set(string.format(
                "Walk: %.1f studs/s   Sprint: %.1f studs/s\nState: %s",
                SpeedORIG.base * (EZ.Flags.SpeedHack and (tonumber(EZ.Flags.SpeedMult) or 2) or 1) * 20,
                SpeedORIG.sprint * (EZ.Flags.SpeedHack and (tonumber(EZ.Flags.SpeedMult) or 2) or 1),
                EZ.Flags.SpeedHack and "PATCHED" or "normal"))
        end)
        task.wait(0.5)
    end
end)

----------------------------------------------------------------
-- Final wiring (AFTER every element exists)
----------------------------------------------------------------
pcall(function()
    QuickBar:Pin("MasterEnable", { Icon = "power" })
    QuickBar:Pin("MineAura", { Icon = "pickaxe" })
    QuickBar:Pin("KillAura", { Icon = "sword" })
    QuickBar:Pin("AutoRegen", { Icon = "refresh-cw" })
    QuickBar:PinButton("Panic Off", { Icon = "octagon-x", Callback = function()
        EZ:SetPanic(false)
    end })
end)

pcall(function() SaveManager:LoadAutoloadConfig() end)

-- Normalize flags SaveManager's older saved configs nil out: autoload
-- replaces the flag table with saved values, so every toggle added after
-- the last config save reads nil even though the UI shows its Default.
-- Fill missing flags back in (UI already matches these values, so this is
-- a pure flag-side sync — no callback/UI state to move).
for _, pair in {
    { "ESPPlayers", true }, { "ESPBots", true }, { "ESPMobs", true }, { "ESPDrops", true },
    { "ESPGlow", true }, { "ESPDistanceOn", true }, { "ESPStats", true }, { "ESPTracers", false },
    { "ESPDistance", 250 }, { "AuraSkipFriends", true }, { "AuraCrit", true },
    { "AuraRange", 8.5 }, { "AuraCadence", 1.05 }, { "SpeedMult", 2 },
} do
    if EZ.Flags[pair[1]] == nil then
        EZ.Flags[pair[1]] = pair[2]
    end
end

radiusBlocks = math.min(tonumber(EZ.Flags.ReachBlocks) or 5, 6)

if log then
    log:Info(string.format("Remotes: %s | VL_World.Placed: %s | MineZones: %s | reach %.1f blocks",
        (BreakStart and BreakFinish) and "ok" or "MISSING",
        Placed and "ok" or "MISSING",
        MineZones and "ok" or "MISSING",
        radiusBlocks))
end
if not (BreakStart and BreakFinish) then
    EZ:Notify({ Title = "LifeSteal Mine Aura", Content = "VLRemotes.BlockBreakStart/Finish not found — are you in LifeSteal PVP?", Duration = 8, Type = "warning" })
end

----------------------------------------------------------------
-- Shutdown
----------------------------------------------------------------
local function destroy()
    RUNNING = false
    for _, conn in ipairs(Conns) do
        pcall(function() conn:Disconnect() end)
    end
    Conns = {}
    setAntiAFK(false)
    -- restore the movement constants no matter how we unload
    if GameConfig and GameConfig.Movement then
        GameConfig.Movement.BaseMovementSpeed = SpeedORIG.base
        GameConfig.Movement.SprintSpeed = SpeedORIG.sprint
    end
    -- tear down the ESP HUD gui
    if ESPState.gui then
        pcall(function() ESPState.gui:Destroy() end)
        ESPState.gui = nil
    end
    -- tear down every ESP artifact
    for _, entry in pairs(ESPState.entries) do
        espEntryDestroy(entry)
    end
    for _, line in pairs(ESPState.tracers) do
        pcall(function() line:Remove() end)
    end
    ESPState.tracers = {}
end

EZ:OnDestroy(function()
    destroy()
    pcall(function() QuickBar:Destroy() end)
    pcall(function() NotifHistory:Destroy() end)
end)

getgenv().__LS_MINEAURA_LOADED = true
getgenv().__LS_MINEAURA_EZ = EZ
getgenv().__LS_MINEAURA_DESTROY = function() pcall(function() EZ:Destroy() end) end
-- live handles for inspection from another script/console
getgenv().__LS_MINEAURA_STATE = {
    Stats = Stats,
    Pending = Pending,
    Aura = Aura,
    radiusBlocks = function() return radiusBlocks end,
    targets = targets,
    fireBreak = fireBreak,
    nextRegenAt = nextRegenAt,
    hasRankAccess = hasRankAccess,
    inRankZone = inRankZone,
    auraPick = auraPick,
    auraFire = auraFire,
    ESPState = ESPState,
    handles = { master = masterHandle, fast = fastHandle, aura = auraHandle, whitelist = whitelistHandle },
}
