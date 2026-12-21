if game.GameId ~= 10779163602 then return end

--[[
    LifeSteal PVP — Mine Aura · Kill Aura · Auto Eat · Auto Trash · Auto Upgrades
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
local EatStartR = VLRemotes and find(VLRemotes, "EatStart", 5)
local EatFinishR = VLRemotes and find(VLRemotes, "EatFinish", 5)
local EatCancelR = VLRemotes and find(VLRemotes, "EatCancel", 5)
----------------------------------------------------------------
-- Auto Trash engine - integrated verbatim from
-- "Downloads/Roblox Script Projects/LifeSteal PVP/auto-trash.luau"
-- (mechanics verified live 2026-12-20, see that file's header: bin-session
-- true delete via MenuCommand("bin") + BinQuick, invisible-window
-- suppression via getconnections, combat/HP gates, drop-mode boomerang
-- caveat). Service locals and `find` above are the module's own. Do not
-- edit the logic here - edit the source file and re-integrate.
----------------------------------------------------------------
----------------------------------------------------------------
-- Engine (no UI beyond Trash.OnEvent)
----------------------------------------------------------------
-- replace a previous load of this engine (crashed or superseded)
if getgenv().__LS_AUTOTRASH_LOADED then
    pcall(function() getgenv().__LS_AUTOTRASH_DESTROY() end)
end

local Net, Items, State
if VL then
    pcall(function() Net = require(VL.Shared.Net) end)
    pcall(function() Items = require(VL.Config.Items) end)
end
pcall(function() State = require(lp.PlayerScripts.VLClient.Modules.State) end)

local MenuCommand = Net and Net.get and Net.get("MenuCommand")
local BinOpen = Net and Net.get and Net.get("BinOpen")
local BinQuick = Net and Net.get and Net.get("BinQuick")
local BinClose = Net and Net.get and Net.get("BinClose")

local Trash = {
    Config = {
        Enabled = false,     -- master switch (SetEnabled writes this)
        Mode = "bin",        -- "bin" = silent true-delete (default) | "drop" = ground (boomerangs if you stand still)
        DropWhileInCombat = false, -- drop mode only: allow disposing mid-fight
        Cooldown = 30,       -- seconds between automatic sweeps
        MinHealthPct = 30,   -- skip while below this HP
        MaxPerSweep = 12,    -- disposal cap per sweep (token-bucket courtesy)
        Gap = 0.3,           -- min seconds between fires (verify window)
        IncludeHotbar = false,
        KeepEnchanted = true,
        MaxRarity = "common",
        JunkIds = { cobble = true },
        JunkCategories = {},
    },
    Stats = {
        swept = 0, trashed = 0, fired = 0, denied = 0, aborts = 0,
        lastSweep = "-", lastError = "",
        items = {}, -- [itemId] = lifetime count trashed
    },
    OnEvent = nil,
    _loop = nil,
}

local RARITY_RANK = { starter = 0, common = 1, uncommon = 2, rare = 3, epic = 4, ["end"] = 5 }

local function rarityRank(r)
    return RARITY_RANK[r] or 99 -- unknown rarity = keep
end

local function combatTagged()
    local now = workspace:GetServerTimeNow()
    local t1 = lp:GetAttribute("CombatUntil")
    if type(t1) == "number" and t1 > now then return true end
    local char = lp.Character
    local t2 = char and char:GetAttribute("CombatUntil")
    return type(t2) == "number" and t2 > now
end

local function healthPct()
    local char = lp.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hum then return 100 end
    return hum.Health / math.max(1, hum.MaxHealth) * 100
end

local function junkReason(entry, def)
    if not (entry and def) then return nil end -- unknown items are kept
    if def.noDrop then return nil end
    if Trash.Config.KeepEnchanted ~= false and entry.e and next(entry.e) ~= nil then
        return nil
    end
    local floor = Trash.Config.MaxRarity
    if floor and floor ~= "any" then
        local fr = RARITY_RANK[floor]
        if fr and rarityRank(def.rarity) > fr then return nil end
    end
    if Trash.Config.JunkIds and Trash.Config.JunkIds[entry.i] then return "id" end
    if Trash.Config.JunkCategories and def.category
        and Trash.Config.JunkCategories[def.category] then
        return "category"
    end
    return nil
end

function Trash.ItemName(id)
    local def = Items and Items.Defs and Items.Defs[id]
    return (def and def.name) or id
end

-- display-name <-> id mapping for the dropdown (all 82 Items.Defs entries,
-- names verified unique live 2026-12-20). LabelsToIds also accepts raw ids
-- so an older saved config that stored ids keeps working.
local LabelToId
local function labelMap()
    if not LabelToId and Items and Items.Defs then
        LabelToId = {}
        for id, def in pairs(Items.Defs) do
            LabelToId[def.name or id] = id
        end
    end
    return LabelToId
end

function Trash.IdFromLabel(label)
    local m = labelMap()
    if m and m[label] then return m[label] end
    if Items and Items.Defs and Items.Defs[label] then return label end -- already an id
    return nil
end

function Trash.LabelsToIds(selection)
    local out = {}
    if type(selection) ~= "table" then return out end
    for label in pairs(selection) do
        local id = type(label) == "string" and Trash.IdFromLabel(label) or nil
        if id then out[id] = true end
    end
    return out
end

-- every item in the game as display names (dropdown-ready, searchable)
function Trash.AllItemOptions()
    local out = {}
    if Items and Items.Defs then
        for id, def in pairs(Items.Defs) do out[#out + 1] = def.name or id end
        table.sort(out)
    end
    return out
end

function Trash.BagOptions()
    local seen, out = {}, {}
    if State and State.inv then
        for slot = 1, 36 do
            local e = State.inv[slot]
            if e and type(e.i) == "string" and not seen[e.i] then
                seen[e.i] = true
                out[#out + 1] = e.i
            end
        end
        table.sort(out)
    end
    return out
end

function Trash.Preview()
    local out = {}
    if not (State and Items) then return out end
    local first = Trash.Config.IncludeHotbar and 1 or 10
    for slot = first, 36 do -- armor 37+ and offhand are never listed
        local e = State.inv[slot]
        if e and type(e.i) == "string" then
            local why = junkReason(e, Items.Defs[e.i])
            if why then
                out[#out + 1] = {
                    slot = slot, id = e.i, n = tonumber(e.n) or 1,
                    name = Trash.ItemName(e.i), why = why,
                }
            end
        end
    end
    return out
end

----------------------------------------------------------------
-- Bin session: invisible (no window ever renders) + combat-safe
----------------------------------------------------------------
local Suppressed = {}

local function suppressBinOpenUI()
    if type(getconnections) ~= "function" or not BinOpen then return end
    local ok, conns = pcall(getconnections, BinOpen.OnClientEvent)
    if not ok or type(conns) ~= "table" then return end
    for _, c in ipairs(conns) do
        local enabled = false
        pcall(function() enabled = c.Enabled == true end)
        if enabled then
            pcall(function() c:Disable() end)
            Suppressed[#Suppressed + 1] = c
        end
    end
end

function Trash.ForceRestore()
    for _, c in ipairs(Suppressed) do
        pcall(function() c:Enable() end)
    end
    Suppressed = {}
end

-- Opens a suppressed bin session. Returns session table (finish/closed) or
-- nil + err. Every failure path closes the session and restores the UI.
local function openBinSession()
    if not (MenuCommand and BinOpen and BinQuick and BinClose) then
        return nil, "remotes missing"
    end
    if State and State.bin and State.bin.open then
        return nil, "a bin window is already open"
    end
    if combatTagged() then return nil, "combat-tagged" end

    suppressBinOpenUI()

    local sessionPayload, closedByServer = nil, false
    local probeConn = BinOpen.OnClientEvent:Connect(function(payload)
        if type(payload) == "table" then sessionPayload = payload end
    end)
    local closeConn = BinClose.OnClientEvent:Connect(function()
        closedByServer = true
    end)

    local ok = pcall(function() MenuCommand:InvokeServer("bin") end)
    local t0 = os.clock()
    while sessionPayload == nil and not closedByServer and os.clock() - t0 < 4 do
        if combatTagged() then closedByServer = true end
        task.wait(0.1)
    end

    if sessionPayload == nil then
        pcall(function() probeConn:Disconnect() end)
        pcall(function() closeConn:Disconnect() end)
        pcall(function() BinClose:FireServer() end)
        Trash.ForceRestore()
        return nil, closedByServer and "bin refused (combat?)" or "bin did not open"
    end

    return {
        closed = function() return closedByServer end,
        finish = function()
            pcall(function() probeConn:Disconnect() end)
            pcall(function() closeConn:Disconnect() end)
            if not closedByServer then
                pcall(function() BinClose:FireServer() end)
            end
            Trash.ForceRestore()
        end,
    }
end

local function sweepSlotList(list)
    -- which fires an item: bin mode = BinQuick (delete, needs session);
    -- drop mode = State.drop (the game's own throw-out, no session).
    local useBin = Trash.Config.Mode ~= "drop"
    if not useBin and not (State and State.drop) then
        return false, "drop mode unavailable (State missing)"
    end

    local session = nil
    if useBin then
        local err
        session, err = openBinSession()
        if not session then return false, err end
    end

    local trashed, attempted = 0, 0
    for _, j in ipairs(list) do
        if attempted >= (tonumber(Trash.Config.MaxPerSweep) or 12) then break end
        local combatAbort = useBin
            and (session.closed() or combatTagged())
            or (not useBin and Trash.Config.DropWhileInCombat ~= true and combatTagged())
        if combatAbort then
            Trash.Stats.aborts = Trash.Stats.aborts + 1
            break
        end
        local entry = State and State.inv and State.inv[j.slot]
        if entry and entry.i == j.id then
            attempted = attempted + 1
            if useBin then
                pcall(function() BinQuick:FireServer(j.slot, true) end)
            else
                -- the game's own drop path: reads the slot itself, computes
                -- the item signature, predicts locally, fires InvDrop
                pcall(function() State.drop(j.slot, tonumber(j.n) or 1) end)
            end
            Trash.Stats.fired = Trash.Stats.fired + 1
            -- server truth lands via InvSync within the gap; waiting per item
            -- keeps the session honest and catches any silent server deny
            local t1 = os.clock()
            local gone = false
            while os.clock() - t1 < math.max(tonumber(Trash.Config.Gap) or 0.3, 0.15) do
                task.wait(0.05)
                local e2 = State and State.inv and State.inv[j.slot]
                if not e2 or e2.i ~= j.id then gone = true break end
            end
            if gone then
                trashed = trashed + 1
                Trash.Stats.items[j.id] = (Trash.Stats.items[j.id] or 0) + (tonumber(j.n) or 1)
            else
                Trash.Stats.denied = Trash.Stats.denied + 1
            end
        end
    end

    if session then
        session.finish()
    end
    Trash.Stats.trashed = Trash.Stats.trashed + trashed
    return trashed > 0, string.format("%d %s (%d attempted)", trashed,
        Trash.Config.Mode == "drop" and "dropped" or "trashed", attempted)
end

function Trash.SweepOnce()
    local dropInCombat = Trash.Config.Mode == "drop" and Trash.Config.DropWhileInCombat == true
    if combatTagged() and not dropInCombat then return false, "combat-tagged" end
    local hpFloor = tonumber(Trash.Config.MinHealthPct) or 0
    if healthPct() < hpFloor then
        return false, string.format("hp below %d%% — skipped", hpFloor)
    end
    local junk = Trash.Preview()
    if #junk == 0 then return false, "nothing matches the junk rules" end
    local cap = tonumber(Trash.Config.MaxPerSweep) or 12
    if #junk > cap then
        local trimmed = {}
        for i = 1, cap do trimmed[i] = junk[i] end
        junk = trimmed
    end
    local ok, msg = sweepSlotList(junk)
    Trash.Stats.swept = Trash.Stats.swept + 1
    Trash.Stats.lastSweep = msg
    if Trash.OnEvent then pcall(Trash.OnEvent, ok and "sweep" or "warn", msg) end
    return ok, msg
end

function Trash.SweepSlots(slots)
    if type(slots) ~= "table" or #slots == 0 then return false, "no slots given" end
    local list = {}
    for _, s in ipairs(slots) do
        local n = tonumber(s)
        if n and n >= 1 and n <= 40 and math.floor(n) == n then
            local e = State and State.inv and State.inv[n]
            if e then
                list[#list + 1] = { slot = n, id = e.i, n = tonumber(e.n) or 1 }
            end
        end
    end
    if #list == 0 then return false, "given slots are empty" end
    local ok, msg = sweepSlotList(list)
    Trash.Stats.lastSweep = msg
    if Trash.OnEvent then pcall(Trash.OnEvent, ok and "sweep" or "warn", msg) end
    return ok, msg
end

function Trash.SetEnabled(v)
    Trash.Config.Enabled = v == true
    if Trash.OnEvent then
        pcall(Trash.OnEvent, "state", Trash.Config.Enabled and "enabled" or "disabled")
    end
    if Trash.Config.Enabled and not Trash._loop then
        Trash._loop = task.spawn(function()
            while Trash.Config.Enabled do
                local okSweep, msg = pcall(Trash.SweepOnce)
                if not okSweep then
                    Trash.Stats.lastError = tostring(msg)
                    if Trash.OnEvent then pcall(Trash.OnEvent, "warn", msg) end
                end
                local left = math.max(tonumber(Trash.Config.Cooldown) or 30, 5)
                while left > 0 and Trash.Config.Enabled do
                    local step = math.min(left, 0.5)
                    task.wait(step)
                    left = left - step
                end
            end
            Trash._loop = nil
        end)
    end
end

getgenv().__LS_AUTOTRASH_LOADED = true
getgenv().__LS_AUTOTRASH = Trash
getgenv().__LS_AUTOTRASH_DESTROY = function()
    pcall(function() Trash.SetEnabled(false) end)
    pcall(function() Trash.ForceRestore() end)
end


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
-- Auto Eat needs the client's inventory state, the Use module's session flag
-- and the item/hunger configs (same tables the game itself holds).
local InvState
pcall(function() InvState = require(lp.PlayerScripts.VLClient.Modules.State) end)
local UseMod
pcall(function() UseMod = require(lp.PlayerScripts.VLClient.Modules.Use) end)
local ItemsCfg
pcall(function() ItemsCfg = require(VL.Config.Items) end)
local HungerCfg
pcall(function() HungerCfg = require(VL.Config.Hunger) end)
local Mobs
pcall(function() Mobs = require(lp.PlayerScripts.VLClient.Modules.Mobs) end)
local Actors
pcall(function() Actors = require(lp.PlayerScripts.VLClient.Modules.Actors) end)
local REACH_STUDS = (CombatCfg and CombatCfg.ReachBlocks or 3) * BLOCK
-- the client's own prediction refuses targets past (ReachBlocks - 0.15) blocks
local AURA_MAX_STUDS = (CombatCfg and (CombatCfg.ReachBlocks - 0.15) or 2.85) * BLOCK

----------------------------------------------------------------
-- Auto Upgrades engine - integrated verbatim from
-- "Downloads/Roblox Script Projects/LifeSteal PVP/auto-upgrades.luau"
-- (mechanics verified live 2026-12-20, see that file's header: the
-- upgrades modal is unreachable but the Upgrade RemoteFunction is live;
-- the server stops REPLYING after ~2 fast buys while STILL APPLYING them,
-- so fire-once-verify-by-attribute is load-bearing - never blind-retry).
-- Service locals, `find`, `VL` and `Rules` above are the module's own.
-- Do not edit the logic here - edit the source file and re-integrate.
----------------------------------------------------------------
local HttpService = game:GetService("HttpService")
local Net, UpgradesCfg
if VL then
    pcall(function() Net = require(VL.Shared.Net) end)
    pcall(function() UpgradesCfg = require(VL.Config.Upgrades) end)
end----------------------------------------------------------------
-- Engine (no UI beyond Upgrades.OnEvent)
----------------------------------------------------------------
if getgenv().__LS_UPGRADES_LOADED then
    pcall(function() getgenv().__LS_UPGRADES_DESTROY() end)
end


local Upgrade = Net and Net.get and Net.get("Upgrade")

local Upgrades = {
    Config = {
        Enabled = false,
        Cooldown = 15,
        Gap = 2.5,
        VerifyTimeout = 6,
        MaxPerPass = 20, -- hard purchase cap per pass ( runaway guard)
        Order = nil,     -- defaults to UpgradesCfg.Order
        Targets = { strength = 10, merchant = 8 },
    },
    Stats = {
        bought = 0, spent = 0, passes = 0,
        lastBuy = "-", lastError = "",
    },
    OnEvent = nil,
    _loop = nil,
}

local function emit(kind, text)
    if Upgrades.OnEvent then pcall(Upgrades.OnEvent, kind, text) end
end

function Upgrades.Points()
    return tonumber(lp:GetAttribute("KillPoints")) or 0
end

function Upgrades.Levels()
    local ok, t = pcall(function()
        return HttpService:JSONDecode(lp:GetAttribute("Upgrades") or "{}")
    end)
    return (ok and type(t) == "table") and t or {}
end

function Upgrades.BranchLabel(id)
    local def = UpgradesCfg and UpgradesCfg.Defs and UpgradesCfg.Defs[id]
    if not def then return id end
    local nice = { strength = "Strength", agility = "Agility", toughness = "Toughness",
        vitality = "Vitality", merchant = "Merchant", smith = "Smith" }
    local stat = { damage = "damage", speed = "speed", resistance = "damage resist",
        regen = "HP regen", money = "kill money", repair = "repair cost" }
    local pct = (tonumber(def.perLevel) or 0) * 100
    local pstr = (pct == math.floor(pct)) and string.format("%d", pct) or string.format("%.1f", pct)
    local sign = (def.effect == "repair") and "-" or "+"
    return string.format("%s (%s%s%% %s per level)",
        nice[id] or def.name or id, sign, pstr, stat[def.effect] or def.effect or "?")
end

local function branchOrder()
    return Upgrades.Config.Order or (UpgradesCfg and UpgradesCfg.Order) or {}
end

local function fireOnce(id)
    local guid
    pcall(function() guid = HttpService:GenerateGUID(false) end)
    local ok, res = false, nil
    pcall(function() ok, res = Upgrade:InvokeServer(guid, id) end)
    -- the reply is UNRELIABLE (nil after ~2 fast buys while still applying);
    -- callers must verify via the attribute, never trust this return value
    return ok and type(res) == "table" and res.ok == true
end

-- Fire once, then watch the attribute. Never blind-retries.
-- Returns true if the level provably moved.
local function buyOneVerified(id)
    local before = (Upgrades.Levels()[id]) or 0
    local pBefore = Upgrades.Points()
    fireOnce(id)

    local t0 = os.clock()
    while os.clock() - t0 < (tonumber(Upgrades.Config.VerifyTimeout) or 6) do
        task.wait(0.4)
        if (Upgrades.Levels()[id] or 0) > before then return true end
    end

    local pNow = Upgrades.Points()
    local lNow = (Upgrades.Levels()[id] or 0)
    if pNow ~= pBefore or lNow > before then
        -- server applied it; attribute may still be settling
        local t2 = os.clock()
        while os.clock() - t2 < (tonumber(Upgrades.Config.VerifyTimeout) or 6) do
            task.wait(0.4)
            if (Upgrades.Levels()[id] or 0) > before then return true end
        end
        return (Upgrades.Levels()[id] or 0) > before
    end

    -- provably nothing happened: exactly ONE guarded retry
    task.wait(3)
    fireOnce(id)
    local t3 = os.clock()
    while os.clock() - t3 < (tonumber(Upgrades.Config.VerifyTimeout) or 6) do
        task.wait(0.4)
        if (Upgrades.Levels()[id] or 0) > before then return true end
    end
    return (Upgrades.Levels()[id] or 0) > before
end

function Upgrades.Preview()
    local out = {}
    local lv = Upgrades.Levels()
    local points = Upgrades.Points()
    for _, id in ipairs(branchOrder()) do
        local target = tonumber(Upgrades.Config.Targets[id]) or 0
        local level = tonumber(lv[id]) or 0
        local nextCost, blocked = nil, ""
        if target > level then
            local reqOk, reqId, reqLvl = true, nil, nil
            if Rules and Rules.upgradeRequirements then
                reqOk, reqId, reqLvl = Rules.upgradeRequirements(lv, id)
            end
            if not reqOk then
                blocked = string.format("requires %s lvl %s", tostring(reqId), tostring(reqLvl))
            elseif Rules and Rules.upgradeCost then
                nextCost = Rules.upgradeCost(id, level + 1)
                if points < nextCost then
                    blocked = string.format("need %d more pts", nextCost - points)
                end
            end
        end
        out[#out + 1] = {
            id = id, label = Upgrades.BranchLabel(id),
            level = level, target = target,
            nextCost = nextCost, blocked = blocked,
        }
    end
    return out
end

function Upgrades.PassOnce()
    if not (Upgrade and Rules and UpgradesCfg) then
        return false, "remotes/config missing"
    end
    local lv = Upgrades.Levels()
    local bought, spent, passes = 0, 0, 0
    local cap = tonumber(Upgrades.Config.MaxPerPass) or 20

    for _, id in ipairs(branchOrder()) do
        local target = tonumber(Upgrades.Config.Targets[id]) or 0
        while (tonumber(lv[id]) or 0) < target and passes < cap do
            local lvl = (tonumber(lv[id]) or 0) + 1
            local reqOk, reqId, reqLvl = true, nil, nil
            if Rules.upgradeRequirements then
                reqOk, reqId, reqLvl = Rules.upgradeRequirements(lv, id)
            end
            if not reqOk then
                break -- branch blocked by requirement; other branches continue
            end
            local cost = Rules.upgradeCost(id, lvl)
            if Upgrades.Points() < cost then
                break -- out of points for this branch
            end

            if buyOneVerified(id) then
                lv = Upgrades.Levels()
                bought = bought + 1
                spent = spent + cost
                passes = passes + 1
                Upgrades.Stats.bought = bought
                Upgrades.Stats.spent = spent
                Upgrades.Stats.lastBuy = string.format("%s lvl %d (%d pts)", id, lvl, cost)
                emit("buy", string.format("%s -> lvl %d (-%d pts)", id, lvl, cost))
                task.wait(math.max(tonumber(Upgrades.Config.Gap) or 2.5, 1))
            else
                Upgrades.Stats.lastError = string.format("%s lvl %d did not verify", id, lvl)
                emit("warn", Upgrades.Stats.lastError)
                break -- stuck: stop this branch, try the next
            end
        end
    end

    Upgrades.Stats.passes = Upgrades.Stats.passes + 1
    if bought == 0 then
        return false, "nothing affordable / all targets met"
    end
    return true, string.format("%d bought, %d pts spent, %d left", bought, spent, Upgrades.Points())
end

function Upgrades.SetEnabled(v)
    Upgrades.Config.Enabled = v == true
    emit("state", Upgrades.Config.Enabled and "enabled" or "disabled")
    if Upgrades.Config.Enabled and not Upgrades._loop then
        Upgrades._loop = task.spawn(function()
            while Upgrades.Config.Enabled do
                local okPass, msg = pcall(Upgrades.PassOnce)
                if not okPass then
                    Upgrades.Stats.lastError = tostring(msg)
                    emit("warn", msg)
                elseif msg ~= "nothing affordable / all targets met" then
                    emit("sweep", msg)
                end
                local left = math.max(tonumber(Upgrades.Config.Cooldown) or 15, 5)
                while left > 0 and Upgrades.Config.Enabled do
                    local step = math.min(left, 0.5)
                    task.wait(step)
                    left = left - step
                end
            end
            Upgrades._loop = nil
        end)
    end
end

getgenv().__LS_UPGRADES_LOADED = true
getgenv().__LS_UPGRADES = Upgrades
getgenv().__LS_UPGRADES_DESTROY = function()
    pcall(function() Upgrades.SetEnabled(false) end)
end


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

-- Auto Eat state. The bite is done through the off-hand slot (Rules.OFFHAND
-- = 41) so the sword never leaves the main hand: when the off-hand holds the
-- shield, one food stack is swapped in for the bite and the shield goes
-- straight back afterwards. Golden apples are never touched.
local lastPrune = 0

local Eat = {
    state = "idle", -- idle | eating | verify
    swappedFrom = nil, -- hotbar slot whose stack is currently in the off-hand
    displacedId = nil, -- item id the off-hand held before our swap (shield)
    swapInId = nil, -- item id we swapped into the off-hand
    finishAt = 0,
    verifyAt = 0,
    nextAt = 0,
    backoffUntil = 0,
    startCount = 0,
    swapFails = 0,
    eats = 0,
    failed = 0,
    lastError = "",
    lastOffhand = "-",
}

local function alive()
    local char = lp.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    return hum ~= nil and hum.Health > 0
end

-- NoEatSlow: the server sets Character.ItemUseFactor=0.2 for the whole eat
-- session (that is the 20% eat slow). Re-assert 1 locally while the
-- character is flagged as eating. The write is client-local (the server
-- never re-pushed the value mid-session in testing), the same trust model
-- as the Speed patch.
local eatSlowConns = {}
local function setNoEatSlow(enabled)
    for _, conn in ipairs(eatSlowConns) do
        pcall(function() conn:Disconnect() end)
    end
    table.clear(eatSlowConns)
    if not enabled then return end
    local function bind(char)
        if not char then return end
        eatSlowConns[#eatSlowConns + 1] = char:GetAttributeChangedSignal("ItemUseFactor"):Connect(function()
            if char:GetAttribute("Eating") and char:GetAttribute("ItemUseFactor") ~= 1 then
                char:SetAttribute("ItemUseFactor", 1)
            end
        end)
        if char:GetAttribute("Eating") then
            char:SetAttribute("ItemUseFactor", 1)
        end
    end
    bind(lp.Character)
    eatSlowConns[#eatSlowConns + 1] = lp.CharacterAdded:Connect(bind)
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

----------------------------------------------------------------
-- Attack-hook protection: swallow ANY Attack aimed at a protected player
-- (whitelisted or a Roblox friend) before it leaves the client — manual
-- swings, the aura's, scripts, everything. Installed with Potassium's
-- detection-resistant oth.hook; hookmetamethod as the fallback.
local PROTECT = { blocked = 0, installed = false }

local function protectedPlayer(player)
    if not player or player == lp then return false end
    local wl = EZ.Flags.AuraWhitelist
    if type(wl) == "table" and wl[player.Name] then return true end
    if EZ.Flags.AuraSkipFriends ~= false then
        local isFriend = false
        pcall(function() isFriend = player:IsFriendsWith(lp.UserId) == true end)
        if isFriend then return true end
    end
    return false
end

if Attack and oth and oth.hook then
    pcall(function()
        local attackFire = Attack.FireServer
        oth.hook(attackFire, function(self, target, ...)
            if self == Attack then
                PROTECT.seen = (PROTECT.seen or 0) + 1
            end
            if self == Attack and EZ.Flags.ProtectFriends ~= false
                and typeof(target) == "Instance" then
                local p = Players:GetPlayerFromCharacter(target)
                if p and protectedPlayer(p) then
                    PROTECT.blocked = PROTECT.blocked + 1
                    return
                end
            end
            return oth.get_root_callback()(self, target, ...)
        end)
        PROTECT.installed = true
        PROTECT.attackFire = attackFire
    end)
end
if not PROTECT.installed then
    pcall(function()
        local oldNamecall
        oldNamecall = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
            if self == Attack and getnamecallmethod() == "FireServer"
                and EZ.Flags.ProtectFriends ~= false then
                local target = (select(1, ...))
                if typeof(target) == "Instance" then
                    local p = Players:GetPlayerFromCharacter(target)
                    if p and protectedPlayer(p) then
                        PROTECT.blocked = PROTECT.blocked + 1
                        return
                    end
                end
            end
            return oldNamecall(self, ...)
        end))
        PROTECT.installed = true
        PROTECT.oldNamecall = oldNamecall
    end)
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
local TabTrash = Window:AddTab("Trash", "trash-2")
local TabUpg = Window:AddTab("Upgrades", "trending-up")
local TabPerf = Window:AddTab("Perf", "gauge")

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

-- Auto Trash event feed -> the activity log. The engine's sweep loop
-- reports "nothing matches" every Cooldown while idling; that one is
-- skipped here so the log stays readable (the Session panel still shows it).
local TrashNote, TrashNoteAt = "-", 0
Trash.OnEvent = function(kind, text)
    text = tostring(text)
    -- a GATED attempt (combat / eat swap / hp floor) never touched the
    -- server, so retry quickly: the engine re-reads Config.Cooldown every
    -- cycle and clamps to a 5 s floor. Real sweeps restore the full wait.
    if kind == "warn" and (text:find("combat", 1, true) or text:find("eat swap", 1, true) or text:find("hp below", 1, true)) then
        Trash.Config.Cooldown = 5
    else
        Trash.Config.Cooldown = 30
    end
    if kind == "warn" then
        TrashNote, TrashNoteAt = text, os.clock()
        if text ~= "nothing matches the junk rules" then
            log:Warn("Trash: " .. text)
        end
    elseif text ~= "nothing matches the junk rules" then
        log:Info("Trash: " .. text)
    end
end

-- Guard: auto-eat parks the off-hand shield in a bag slot (10-36) for the
-- length of every bite, and a trash sweep scanning the bag would BinQuick
-- it — three shields were lost exactly this way before this guard. Skip
-- sweeps while an eat swap is out or an eat cycle is running; the swap
-- restores within ~2 s and the loop retries after its Cooldown.
do
    local origSweep = Trash.SweepOnce
    Trash.SweepOnce = function()
        if Eat.swappedFrom ~= nil or Eat.state ~= "idle" then
            return false, "eat swap in progress - sweep skipped"
        end
        return origSweep()
    end
end

-- Auto Upgrades event feed -> the activity log (the loop already suppresses
-- its idle "nothing affordable" message, so no extra filtering here)
Upgrades.OnEvent = function(kind, text)
    if kind == "warn" then
        log:Warn("Upgrades: " .. tostring(text))
    else
        log:Info("Upgrades: " .. tostring(text))
    end
end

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
secWhitelist:AddToggle("ProtectFriends", {
    Text = "Impossible to hit protected players (hook)",
    Default = true,
    Tooltip = "Hooks the Attack remote itself (Potassium's detection-resistant oth.hook): any attack aimed at a whitelisted player or a Roblox friend — a manual swing, the aura's, any script's — is swallowed before it leaves your client. Not just skipped: unreachable.",
})

local secAuraTune = TabCombat:AddSection("Tuning")
secAuraTune:AddSlider("AuraRange", {
    Text = "Target range",
    Min = 5, Max = 10, Default = 8.5, Increment = 0.5, Suffix = " studs",
    Tooltip = "Server entity reach is 3 blocks (9 studs) + 0.4 tolerance; the game's own client refuses targets past 8.55 studs. 8.5 sits inside both — raising it only buys reach-denied swings.",
})
secAuraTune:AddSlider("AuraCadence", {
    Text = "Attack cadence",
    Min = 0.85, Max = 1.6, Default = 0.96, Increment = 0.01, Suffix = "x cooldown",
    Tooltip = "Multiplier on the held weapon's cooldown between swings. 0.96 = fastest the server still pays FULL charge for (it grants full charge once elapsed + half a tick reaches the cooldown; verified in Rules.chargeStep) - about 9% more full-charge crits than 1.05. Going lower borrows from the server's 0.06 s early-swing budget, which runs dry and then guts your damage, so 0.96 is the sweet spot. Higher = more human-looking pauses.",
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
-- SURVIVAL tab section (auto eat) — lives in Combat with the auras
----------------------------------------------------------------
local secEat = TabCombat:AddSection("Auto Eat")
secEat:AddToggle("AutoEat", {
    Text = "Auto Eat (eats from the off-hand — sword stays equipped)",
    Default = false,
    Tooltip = "When food drops below the threshold, eats from the off-hand slot so your sword never leaves your main hand. If the off-hand holds your shield, one stack of food is swapped in for the bite and the shield goes straight back — expect ~2 s without the shield per bite. NEVER touches golden apples (they are alwaysEdible, so the server would eat them even when you are full). Eats are refused by the server at full hunger and while combat-tagged, so the loop waits for a calm window and pauses the shield-swap the moment you get tagged.",
    Callback = function(v)
        if log then log:Info("Auto Eat " .. (v and "ON" or "OFF")) end
    end,
})
secEat:AddSlider("EatThreshold", {
    Text = "Eat when food below",
    Min = 6, Max = 19, Default = 17, Increment = 1,
    Tooltip = "Hearts only regenerate while food is 18+, so 17 eats as soon as regen would stall. Lower saves food; higher (18) never lets regen stop.",
})
secEat:AddDropdown("EatPriority", {
    Text = "Food to eat",
    Values = { best = "Best food (steak > bread)", bread = "Bread only", steak = "Steak only" },
    Default = "best",
    Tooltip = "Which stacks auto-eat is allowed to consume. Best picks the highest-hunger food first (steak +8, bread +5). Golden apples are always excluded.",
})
secEat:AddToggle("NoEatSlow", {
    Text = "No eat slowdown (risky)",
    Default = false,
    Tooltip = "The server pins you to 20% speed for the whole 1.6 s bite (sets Character.ItemUseFactor=0.2). This pins it back to 1 locally while you are eating — the override held for a full session in testing, same client-only trick as the Speed toggle. Nothing else changes: the bite still takes 1.6 s. If you ever rubber-band during eats, turn this off first.",
    Callback = function(v)
        setNoEatSlow(v)
        if log then log:Info("No eat slow " .. (v and "ON" or "OFF")) end
    end,
})
local eatP = secEat:AddParagraph({ Title = "Auto Eat", Content = "-" })

----------------------------------------------------------------
-- TRASH tab (auto trash)
----------------------------------------------------------------
local secTrash = TabTrash:AddSection("Auto Trash")
secTrash:AddToggle("TrashEnable", {
    Text = "Auto trash junk",
    Default = false,
    Tooltip = "Silently deletes junk from the bag through the game's own trash-bin session. The bin window never appears, it never runs while combat-tagged or below the HP floor, and hotbar/armor are never touched.",
    Callback = function(v) Trash.SetEnabled(v) end,
})
secTrash:AddButton({
    Text = "Trash once now",
    Tooltip = "One rules-based pass right now (same safety gates).",
    Callback = function()
        local ok, msg = Trash.SweepOnce()
        if log then
            if ok then log:Info("Trash: " .. msg) else log:Warn("Trash: " .. msg) end
        end
    end,
})
secTrash:AddButton({
    Text = "Preview junk (no deletes)",
    Tooltip = "Lists exactly what a pass would trash with the current rules.",
    Callback = function()
        local n = 0
        for _, j in ipairs(Trash.Preview()) do
            n = n + 1
            if log then log:Info(string.format("Trash: would delete slot %d - %s x%d", j.slot, j.name, j.n)) end
        end
        if n == 0 and log then log:Info("Trash: nothing matches the rules right now") end
    end,
})

local secRules = TabTrash:AddSection("Junk rules")
secRules:AddDropdown("TrashMode", {
    Text = "Dispose mode",
    Values = { "bin", "drop" },
    Default = "bin",
    Tooltip = "bin = silent TRUE delete through the game's trash-bin session: nothing on the ground, window suppressed, combat-locked (skips + aborts on the combat tag). drop = State.drop onto the ground (no session at all) - but your own drops get auto-picked-back-up if you stand near them (verified: 6 s boomerang) and anyone can loot them; only real disposal while moving away.",
    Callback = function(v) Trash.Config.Mode = v end,
})
secRules:AddDropdown("TrashJunkIds", {
    Text = "Junk items (always delete)",
    Multi = true, Searchable = true, AllowEmptySelection = true,
    Values = Trash.AllItemOptions(),
    Default = { Cobblestone = true },
    Tooltip = "All 82 items in Items.Defs, by display name. Type to search; tick everything you consider junk.",
    Callback = function(t) Trash.Config.JunkIds = Trash.LabelsToIds(t) end,
})
secRules:AddDropdown("TrashCats", {
    Text = "Junk categories",
    Multi = true, AllowEmptySelection = true,
    Values = { "block", "misc", "food", "tool", "weapon", "book" },
    Default = {},
    Tooltip = "Whole categories (Items.Defs category field).",
    Callback = function(t) Trash.Config.JunkCategories = t end,
})
secRules:AddDropdown("TrashMaxRarity", {
    Text = "Only trash rarity up to",
    Values = { "starter", "common", "uncommon", "rare", "epic", "end", "any" },
    Default = "common",
    Tooltip = "Rarity floor applied on top of the id/category rules. Enchanted items and noDrop items are always kept.",
    Callback = function(v) Trash.Config.MaxRarity = v end,
})
secRules:AddToggle("TrashDropCombat", {
    Text = "Drop even while combat-tagged",
    Default = false,
    Tooltip = "Drop mode only: dumping junk never opens a window, so it is mechanically safe mid-fight - but you are scattering loot around your body and it bounces right back if you stop moving. Off = waits for the combat tag to clear.",
    Callback = function(v) Trash.Config.DropWhileInCombat = v end,
})
secRules:AddToggle("TrashKeepEnchanted", {
    Text = "Never trash enchanted items",
    Default = true,
    Callback = function(v) Trash.Config.KeepEnchanted = v end,
})
secRules:AddToggle("TrashHotbar", {
    Text = "Include hotbar (1-9)",
    Default = false,
    Tooltip = "Off = your PVP loadout on 1-9 can never be deleted by the rules.",
    Callback = function(v) Trash.Config.IncludeHotbar = v end,
})
secRules:AddSlider("TrashMinHP", {
    Text = "Skip while HP below",
    Min = 0, Max = 100, Default = 30, Increment = 5, Suffix = "%",
    Callback = function(v) Trash.Config.MinHealthPct = v end,
})

----------------------------------------------------------------
-- UPGRADES tab (auto upgrades)
----------------------------------------------------------------
local secU = TabUpg:AddSection("Auto Upgrades")
secU:AddToggle("UpgEnable", {
    Text = "Auto-buy pass (targets)",
    Default = false,
    Tooltip = "Runs a spending pass every 15 s toward whatever target levels are configured. The +1 buttons below are the manual path; with no targets set this idles. Buys are verified against the game's own attribute (the server stops replying after a few fast buys but still applies them - the engine never double-buys). Purchases are instant and safe in combat.",
    Callback = function(v) Upgrades.SetEnabled(v) end,
})

local secT = TabUpg:AddSection("Branches (buy +1 level)")
local upgPtsP = secT:AddParagraph({ Title = "Kill Points", Content = "-" })
local upgRowP = {} -- [branch id] = live paragraph handle
local upgStatName = { damage = "damage", speed = "speed", resistance = "damage resist",
    regen = "HP regen", money = "kill money", repair = "repair cost" }
for _, id in ipairs(Upgrades.Config.Order or (UpgradesCfg and UpgradesCfg.Order) or {}) do
    upgRowP[id] = secT:AddParagraph({ Title = Upgrades.BranchLabel(id), Content = "-" })
    secT:AddButton({
        Text = "Buy +1 " .. (Upgrades.BranchLabel(id):match("^[^ (]+") or id),
        Tooltip = "Buys exactly one level of this branch right now, through the engine's verified buy (fire once, then watch the Upgrades attribute - the server stops replying after a few fast buys but still applies them, so nothing is ever double-bought). Instant and safe in combat. Agility needs Strength 1+ first.",
        Callback = function()
            task.spawn(function()
                local lvl = (Upgrades.Levels()[id]) or 0
                local old = Upgrades.Config.Targets[id]
                Upgrades.Config.Targets[id] = lvl + 1 -- brief target bump: the
                -- engine's verified PassOnce path buys exactly this one level
                local ok, msg = Upgrades.PassOnce()
                Upgrades.Config.Targets[id] = old or 0
                if log then
                    if ok then log:Info("Upgrades: " .. msg) else log:Warn("Upgrades: " .. msg) end
                end
            end)
        end,
    })
end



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
-- PERF tab (client FPS + stability)
----------------------------------------------------------------
local Lighting = game:GetService("Lighting")
local flatTouched = {} -- [face] = original transparency
local function setFlatBlocks(on)
    local placed = workspace:FindFirstChild("VL_World") and workspace.VL_World:FindFirstChild("Placed")
    if not placed then return end
    for _, p in ipairs(placed:GetChildren()) do
        if p:IsA("BasePart") then
            for _, c in ipairs(p:GetChildren()) do
                if c:IsA("Decal") or c:IsA("Texture") then
                    if on then
                        if c.Transparency < 1 then
                            flatTouched[c] = c.Transparency
                            c.Transparency = 1
                        end
                    elseif flatTouched[c] ~= nil then
                        c.Transparency = flatTouched[c]
                        flatTouched[c] = nil
                    end
                end
            end
        end
    end
    if not on then flatTouched = {} end
end

local secPerf = TabPerf:AddSection("Game rendering")
local shadowsORIG = Lighting.GlobalShadows
secPerf:AddToggle("PerfNoShadows", {
    Text = "Disable shadows",
    Default = false,
    Tooltip = "Turns Lighting.GlobalShadows off - dynamic shadows are one of the heaviest per-pixel costs in Roblox, especially in a busy PVP scene. Restored when toggled off or on unload.",
    Callback = function(v)
        if v then
            Lighting.GlobalShadows = false
        else
            Lighting.GlobalShadows = shadowsORIG
        end
    end,
})

local fxORIG = {}
local function setPostEffects(disabled)
    for _, d in ipairs(Lighting:GetChildren()) do
        if d:IsA("PostEffect") then
            if disabled then
                if fxORIG[d] == nil then fxORIG[d] = d.Enabled end
                d.Enabled = false
            elseif fxORIG[d] ~= nil then
                d.Enabled = fxORIG[d]
            end
        end
    end
    if not disabled then fxORIG = {} end
end
secPerf:AddToggle("PerfNoFX", {
    Text = "Disable lighting effects (bloom / sun rays / color correction / DoF)",
    Default = false,
    Tooltip = "Disables every PostEffect under Lighting - full-screen post processing costs fill-rate every frame. The game looks flatter but renders faster. Restored when toggled off or on unload.",
    Callback = function(v) setPostEffects(v) end,
})
secPerf:AddToggle("PerfFlatBlocks", {
    Text = "Flat blocks (strip mine block textures)",
    Default = false,
    Tooltip = "Hides the ~2100 texture faces on the mineable blocks (2.1 k live right now, ~5 per block) - they render in the transparent pass with overdraw every frame. A/B measured roughly +10-25% FPS in the mine, scene-dependent. Blocks become solid colors (still recognizable); regenerated blocks get flattened too by the 5 s maintenance scan, and textures return on toggle-off or unload.",
    Callback = function(v) setFlatBlocks(v) end,
})

secPerf:AddToggle("PerfFpsCap", {
    Text = "Raise the FPS cap",
    Default = false,
    Tooltip = "Roblox caps the client at 60 FPS; this replaces the cap with the value below (0 would be uncapped - 240 is the sane default). Only helps up to your monitor's refresh rate.",
    Callback = function(v)
        pcall(function() setfpscap(v and (tonumber(EZ.Flags.PerfFpsVal) or 240) or 60) end)
    end,
})
secPerf:AddSlider("PerfFpsVal", {
    Text = "FPS cap value",
    Min = 60, Max = 360, Default = 240, Increment = 10, Suffix = " fps",
    Callback = function(v)
        if EZ.Flags.PerfFpsCap then pcall(function() setfpscap(v) end) end
    end,
})

local perfP = secPerf:AddParagraph({ Title = "Live", Content = "-" })
local fpsCount = 0
track(RunService.Heartbeat:Connect(function() fpsCount = fpsCount + 1 end))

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
    local whyFor = nil
    local function debugNote(char, why)
        whyFor = why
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
                        why = whyFor,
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
            -- vanilla blocks attack input during an eat and the server's
            -- behaviour for attacks mid-eat is unverified, so the aura waits
            if Eat.state == "eating" or Eat.state == "swapin" then
                Aura.current = nil
                return
            end
            if UseMod and UseMod.isEating and UseMod.isEating() then
                Aura.current = nil
                return
            end
            -- sub-cooldown cadence: the server's chargeStep (Rules) grants
            -- FULL charge once elapsed + half a tick (0.025 s) reaches the
            -- weapon cooldown, so ~0.96x lands every swing at full charge
            -- without touching the overspend budget. Below that each swing
            -- borrows from the 0.06 s ChargeTolerance budget, which
            -- accumulates and starves later swings once exhausted.
            local mult = math.clamp(tonumber(EZ.Flags.AuraCadence) or 0.96, 0.85, 3)
            if os.clock() - Aura.lastFire < auraCooldown() * mult then return end

            local target, info = auraPick(tonumber(EZ.Flags.AuraRange) or 8.5)
            if not target then
                if info and info.name then
                    Aura.current = {
                        name = info.name .. (info.dead and " — dead, waiting for respawn" or string.format(" — %.0f studs, out of reach", info.d) or info.why and string.format(" [%s @ %.0f studs]", info.why, info.d)),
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
-- Auto Eat
----------------------------------------------------------------
-- Verified live 2026-12-20:
--   * EatStart(slot 41) with a sword in the main hand is accepted — the
--     server sets Character.Eating=true / UseHand="off", consumes the item
--     at EatFinish and applies the food. Off-hand eating is a real game
--     feature (ItemUse.Actions.eat.offhand = true, HandOrder main -> off).
--   * Regular food is refused at full hunger (server-side NotHungry check).
--   * EatFinish before ~1.4 s (EatTime 1.6 - EatTolerance 0.2) is refused,
--     so every cycle waits the honest 1.6 s + a sync buffer.
--   * During a session the server sets Character.ItemUseFactor=0.2 — the
--     20% eat slow. NoEatSlow pins it back to 1 locally while Eating is
--     set (same client-only trust model as the speed patch).
-- Golden apples are alwaysEdible, so the server would accept them even at
-- full hunger and waste them — auto-eat therefore refuses every item whose
-- def has food.alwaysEdible.

local OFFHAND = (Rules and Rules.OFFHAND) or 41
local EAT_TIME = (HungerCfg and HungerCfg.EatTime) or 1.6

local function foodStat()
    local ok, v = pcall(function() return InvState.stat("Food") end)
    return (ok and tonumber(v)) or 20
end

local function offhandItem()
    local inv = InvState and InvState.inv
    local it = inv and inv[OFFHAND]
    return it, (it and ItemsCfg) and ItemsCfg.Defs[it.i] or nil
end

local function combatTagged()
    local now = workspace:GetServerTimeNow()
    if (lp:GetAttribute("CombatUntil") or 0) > now then return true end
    local char = lp.Character
    return (char and char:GetAttribute("CombatUntil") or 0) > now
end

-- auto-eat only touches plain hunger food (never alwaysEdible = gapples)
local function isEatFood(def, id)
    if not (def and def.food) then return false end
    if def.food.alwaysEdible then return false end
    local mode = EZ.Flags.EatPriority or "best"
    if mode == "bread" then return id == "bread" end
    if mode == "steak" then return id == "steak" end
    return true
end

-- highest hunger value wins; a bigger stack breaks ties (fewer swaps)
local function bestFoodSlot()
    if not (InvState and ItemsCfg) then return nil end
    local inv = InvState.inv
    local selected = InvState.selected
    local best, bestScore
    for slot = 1, 40 do
        if slot ~= OFFHAND and slot ~= selected then
            local it = inv[slot]
            local def = it and ItemsCfg.Defs[it.i]
            if it and isEatFood(def, it.i) then
                local score = (def.food.hunger or 0) * 1000 + (it.n or 1)
                if not bestScore or score > bestScore then
                    best, bestScore = slot, score
                end
            end
        end
    end
    return best
end

-- hand the displaced item (usually the shield) its slot back. Only touches
-- slots still holding what we displaced, so a user who rearranged their
-- inventory never gets their items shuffled by us.
local function eatRestore()
    if not (Eat.swappedFrom and InvState) then return end
    local inv = InvState.inv
    local off = inv[OFFHAND]
    if off ~= nil and Eat.swapInId and off.i ~= Eat.swapInId then
        -- someone else's item is in the off-hand now — leave their layout alone
        Eat.swappedFrom = nil
        Eat.displacedId = nil
        Eat.swapInId = nil
        return
    end
    local src = inv[Eat.swappedFrom]
    if src and Eat.displacedId and src.i == Eat.displacedId then
        local ok
        pcall(function() ok = InvState.predictMove(Eat.swappedFrom, OFFHAND, nil) end)
        if ok then
            Eat.swappedFrom = nil
            Eat.displacedId = nil
            Eat.swapInId = nil
        end
    else
        Eat.swappedFrom = nil
        Eat.displacedId = nil
        Eat.swapInId = nil
    end
end

local function eatBegin()
    if not (EatStartR and EatFinishR and EatCancelR) then
        Eat.lastError = "eat remotes missing"
        return false
    end
    local it = offhandItem()
    if not it then return false end
    Eat.startCount = it.n or 1
    EatStartR:FireServer(OFFHAND)
    Eat.state = "eating"
    Eat.finishAt = os.clock() + EAT_TIME + 0.15
    return true
end

task.spawn(function()
    while RUNNING do
        local ok, err = pcall(function()
            local now = os.clock()
            local offIt = offhandItem()
            Eat.lastOffhand = offIt and (offIt.i .. " x" .. tostring(offIt.n or 1)) or "-"

            if not active("AutoEat") then
                if Eat.state == "eating" then
                    pcall(function() EatCancelR:FireServer() end)
                end
                if Eat.state ~= "idle" or Eat.swappedFrom then
                    Eat.state = "idle"
                    eatRestore()
                end
                return
            end

            if Eat.state == "eating" then
                -- if the player starts their own eat, let the game's session
                -- own the bite instead of racing it
                if UseMod and UseMod.isEating and UseMod.isEating() then
                    pcall(function() EatCancelR:FireServer() end)
                    Eat.state = "idle"
                    return
                end
                if not alive() then
                    pcall(function() EatCancelR:FireServer() end)
                    Eat.state = "idle"
                    eatRestore()
                    Eat.backoffUntil = now + 2
                    return
                end
                if now >= Eat.finishAt then
                    EatFinishR:FireServer()
                    Eat.state = "verify"
                    Eat.verifyAt = now + 1.5
                end
                return
            end

            if Eat.state == "verify" then
                -- the server's inventory sync can lag the Finish by a beat,
                -- so poll: success the moment the stack shrinks, refusal only
                -- once the whole window passed with no shrink
                local it = offhandItem()
                local count = it and (it.n or 0) or 0
                if count < Eat.startCount then
                    Eat.eats = Eat.eats + 1
                    Eat.lastError = ""
                    if count == 0 and Eat.swappedFrom then
                        eatRestore() -- stack finished: shield goes back now
                    end
                    Eat.state = "idle"
                    return
                end
                if now < Eat.verifyAt then return end
                Eat.failed = Eat.failed + 1
                Eat.lastError = "bite refused — backing off"
                eatRestore()
                Eat.backoffUntil = now + 5
                Eat.state = "idle"
                return
            end

            -- state == "idle"
            if now < Eat.backoffUntil then return end
            if not alive() then return end
            if UseMod and UseMod.isEating and UseMod.isEating() then return end
            if combatTagged() then
                if Eat.swappedFrom then eatRestore() end -- combat: shield time
                return
            end

            local threshold = tonumber(EZ.Flags.EatThreshold) or 17
            if foodStat() >= threshold then
                if Eat.swappedFrom then eatRestore() end
                return
            end

            if now < Eat.nextAt then return end -- swap landing / eat retry gate

            local it, def = offhandItem()
            if it and isEatFood(def, it.i) then
                if not eatBegin() then
                    Eat.backoffUntil = now + 2
                end
                return
            end

            -- a swap we already made has not landed: the server refused the move
            if Eat.swappedFrom then
                Eat.swapFails = Eat.swapFails + 1
                if Eat.swapFails >= 3 then
                    Eat.lastError = "swap not landing — backing off"
                    eatRestore()
                    Eat.swapFails = 0
                    Eat.backoffUntil = now + 5
                    return
                end
            end

            -- off-hand has no usable food: swap the best stack in
            local src = bestFoodSlot()
            if not src then
                if Eat.swappedFrom then eatRestore() end
                Eat.lastError = "no food matching the filter"
                return
            end
            local offNow = offhandItem()
            Eat.displacedId = offNow and offNow.i or nil
            local srcIt = InvState.inv[src]
            Eat.swapInId = srcIt and srcIt.i or nil
            local moved
            pcall(function() moved = InvState.predictMove(src, OFFHAND, nil) end)
            if moved then
                Eat.swappedFrom = src
                Eat.nextAt = now + 0.3
                Eat.swapFails = 0
            else
                Eat.lastError = "swap refused"
                Eat.backoffUntil = now + 2
            end
        end)
        if not ok then
            Eat.lastError = tostring(err)
        end
        task.wait(0.1)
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
    if entry.d then
        for _, obj in pairs(entry.d) do
            pcall(function() obj:Remove() end)
        end
        entry.d = nil
    end
    -- the v3.1 HUD pools are ROBLOX INSTANCES (entry.ui.container Frame and
    -- its children) — they have no :Remove(); without this the container
    -- survived every entry cleanup and any entity that left while its box
    -- was on screen froze there forever (espEntryDestroy was a no-op for
    -- HUD entries: nothing has written entry.d since the ScreenGui rewrite).
    if entry.ui then
        pcall(function() entry.ui.container:Destroy() end)
        entry.ui = nil
    end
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
    -- (no highlights: Roblox caps them at ~31; the drawn body fill below is
    -- the body ESP and has no cap)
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
    -- HP number running vertically alongside the bar (rotated -90 so it
    -- reads bottom-to-top like the fill direction)
    u.hptext = Instance.new("TextLabel")
    u.hptext.Name = "hptext"
    u.hptext.BackgroundTransparency = 1
    u.hptext.Font = Enum.Font.GothamBold
    u.hptext.TextSize = 10
    u.hptext.TextStrokeTransparency = 0.5
    u.hptext.TextXAlignment = Enum.TextXAlignment.Center
    u.hptext.TextYAlignment = Enum.TextYAlignment.Center
    u.hptext.Rotation = -90
    u.hptext.AnchorPoint = Vector2.new(0.5, 0.5)
    u.hptext.TextColor3 = Color3.new(1, 1, 1)
    u.hptext.ZIndex = 11
    u.hptext.Visible = false
    u.hptext.Parent = container
    entry.ui = u
    return u
end

local function espDrawFrame()
    local cam = workspace.CurrentCamera
    if not cam then return end
    local gui = espGui()
    local camC = cam.CFrame
    for model, entry in pairs(ESPState.entries) do
        local root = entry.root
        if not (root and root.Parent) then
            if entry.ui and entry.ui.container.Visible then
                entry.ui.container.Visible = false
                entry._lw = nil
            end
            continue
        end
        local pos = root.Position
        -- projection cache: an entity that (and a camera that) has not moved
        -- since the last frame reuses its screen rect for free
        local cache = entry._dc
        local minX, minY, maxX, maxY, onScreen
        if cache and cache.cam == camC and cache.pos == pos then
            minX, minY, maxX, maxY, onScreen = cache.minX, cache.minY, cache.maxX, cache.maxY, cache.on
        else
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
            minX, minY = math.huge, math.huge
            maxX, maxY = -math.huge, -math.huge
            onScreen = false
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
            entry._dc = { cam = camC, pos = pos, minX = minX, minY = minY, maxX = maxX, maxY = maxY, on = onScreen }
        end
        if not onScreen then
            if entry.ui and entry.ui.container.Visible then
                entry.ui.container.Visible = false
                entry._lw = nil -- stale cache would suppress the redraw
            end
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
        local frac = 1
        if entry.hum then
            frac = math.clamp(entry.hum.Health / math.max(1, entry.hum.MaxHealth), 0, 1)
        end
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
        local infoText = table.concat(parts, " | ")
        local hpText = entry.hum and string.format("%d/%d",
            math.floor(entry.hum.Health + 0.5), math.floor(entry.hum.MaxHealth + 0.5)) or nil
        local nameText = (entry.kind == "friend" and "[F] " or "") .. tostring(entry.name)
        -- write-skip: a pixel-identical box with identical text costs zero
        -- property writes — the expensive part of this loop
        local rx, ry = math.floor(minX + 0.5), math.floor(minY + 0.5)
        local rw, rh = math.floor(w + 0.5), math.floor(h + 0.5)
        local lw = entry._lw
        if not lw or lw.x ~= rx or lw.y ~= ry or lw.w ~= rw or lw.h ~= rh
            or lw.col ~= col or lw.frac ~= frac or lw.hpt ~= hpText
            or lw.info ~= infoText or lw.name ~= nameText then
            u.container.Visible = true
            u.box.Position = UDim2.fromOffset(minX, minY)
            u.box.Size = UDim2.fromOffset(w, h)
            u.stroke.Color = col
            local barW = 4
            u.hpbg.Visible = entry.hum ~= nil
            u.hpbg.Position = UDim2.fromOffset(minX - barW - 2, minY)
            u.hpbg.Size = UDim2.fromOffset(barW, h)
            u.hpfill.Visible = entry.hum ~= nil
            u.hpfill.Position = UDim2.fromScale(0, 1 - frac)
            u.hpfill.Size = UDim2.fromScale(1, frac)
            u.hpfill.BackgroundColor3 = Color3.fromRGB(
                math.floor(230 - 150 * frac), math.floor(90 + 150 * frac), 70)
            u.hptext.Visible = entry.hum ~= nil
            if entry.hum then
                u.hptext.Text = hpText
                u.hptext.TextColor3 = u.hpfill.BackgroundColor3
                u.hptext.Position = UDim2.fromOffset(minX - barW - 10, minY + h / 2)
                u.hptext.Size = UDim2.fromOffset(h, 14)
            end
            u.name.Visible = true
            u.name.Position = UDim2.fromOffset(minX - 30, minY - 18)
            u.name.Size = UDim2.fromOffset(w + 60, 14)
            u.name.Text = nameText
            u.name.TextColor3 = col
            u.info.Visible = #infoText > 0
            u.info.Position = UDim2.fromOffset(minX - 40, (minY + h) + 1)
            u.info.Size = UDim2.fromOffset(w + 80, 12)
            u.info.Text = infoText
            u.info.TextColor3 = col
            entry._lw = { x = rx, y = ry, w = rw, h = rh, col = col, frac = frac,
                hpt = hpText, info = infoText, name = nameText }
        end
    end
end

-- Per-part body fill: every blocky body part (VLM_Skin_* on players/bots,
-- all visual parts on mobs) gets its own filled Drawing Square projected
-- from the part's real CFrame/Size — the fill follows the BODY, part by
-- part, and Drawing objects have no engine cap (Highlights do: ~31).
local function espPartPool(entry)
    if not entry.partDraws then entry.partDraws = {} end
    return entry.partDraws
end

local function espBodyParts(entry)
    local model = entry.model
    if not (model and model.Parent) then return nil end
    local mesh = model:FindFirstChild("VL_Mesh")
    local parts = {}
    if mesh then
        for _, c in ipairs(mesh:GetChildren()) do
            if c:IsA("BasePart") and string.sub(c.Name, 1, 9) == "VLM_Skin_" then
                parts[#parts + 1] = c
            end
        end
    end
    if #parts == 0 then
        for _, c in ipairs(model:GetChildren()) do
            if c:IsA("BasePart") and c.Name ~= "HumanoidRootPart" and c.Name ~= "VL_Collider" then
                parts[#parts + 1] = c
            end
        end
    end
    return parts
end

local partTick = 0
local function espPartsFrame()
    if not (Drawing and Drawing.new) then return end
    partTick = partTick + 1
    if partTick % 2 == 0 then return end -- 30 Hz is plenty for body fills
    local cam = workspace.CurrentCamera
    if not cam then return end
    local wantFill = EZ.Flags.BodyFill ~= false
    local camC = cam.CFrame
    for model, entry in pairs(ESPState.entries) do
        if entry.kind == "drop" then continue end
        local root = entry.root
        local active = wantFill and root and root.Parent
        if not active then
            if not entry._phidden then
                for part, sq in pairs(espPartPool(entry)) do
                    pcall(function() sq.Visible = false end)
                end
                entry._phidden = true
            end
            continue
        end
        entry._phidden = nil
        local pos = root.Position
        -- whole-entry skip: a still entity in a still camera has identical
        -- part rects — zero projections and zero writes for it
        local pc = entry._pc
        if pc and pc.cam == camC and pc.pos == pos and pc.kind == entry.kind then
            continue
        end
        entry._pc = { cam = camC, pos = pos, kind = entry.kind }
        local col = entry.color or ESP_KINDS[entry.kind].color
        -- body parts are cached; the mesh only changes on respawn/equip
        local bp = entry._bp
        if not bp or os.clock() - bp.at > 1 then
            local scanned = espBodyParts(entry)
            if bp and #scanned ~= bp.n then
                entry._pc = nil -- mesh changed: force one full redraw
            end
            bp = { parts = scanned, at = os.clock(), n = #scanned }
            entry._bp = bp
        end
        local parts = bp.parts
        local seen = {}
        local pool = espPartPool(entry)
        if parts then
            for _, part in ipairs(parts) do
                seen[part] = true
                local cf, size = part.CFrame, part.Size
                local minX, minY = math.huge, math.huge
                local maxX, maxY = -math.huge, -math.huge
                local onScreen = false
                for cx = -1, 1, 2 do
                    for cy = -1, 1, 2 do
                        for cz = -1, 1, 2 do
                            local corner = (cf * CFrame.new(size.X / 2 * cx, size.Y / 2 * cy, size.Z / 2 * cz)).Position
                            local v = cam:WorldToViewportPoint(corner)
                            if v.Z > 0.1 then
                                onScreen = true
                                if v.X < minX then minX = v.X end
                                if v.X > maxX then maxX = v.X end
                                if v.Y < minY then minY = v.Y end
                                if v.Y > maxY then maxY = v.Y end
                            end
                        end
                    end
                end
                local sq = pool[part]
                if not onScreen then
                    if sq and sq.Visible then pcall(function() sq.Visible = false end) end
                    continue
                end
                if not sq then
                    local ok, obj = pcall(function()
                        local s = Drawing.new("Square")
                        s.Filled = true
                        s.Thickness = 1
                        s.Transparency = 0.72
                        s.Visible = false
                        return s
                    end)
                    if ok and obj then
                        sq = obj
                        pool[part] = sq
                    else
                        continue
                    end
                end
                minX, minY = math.floor(minX), math.floor(minY)
                maxX, maxY = math.floor(maxX), math.floor(maxY)
                local pw = entry._pw
                if not pw then pw = {} entry._pw = pw end
                local last = pw[part]
                if not last or last.x ~= minX or last.y ~= minY or last.w ~= (maxX - minX) or last.col ~= col then
                    sq.Position = Vector2.new(minX, minY)
                    sq.Size = Vector2.new(maxX - minX, maxY - minY)
                    sq.Color = col
                    sq.Visible = true
                    pw[part] = { x = minX, y = minY, w = maxX - minX, col = col }
                end
            end
        end
        for part, sq in pairs(pool) do
            if not seen[part] or not part.Parent then
                pcall(function() sq:Remove() end)
                pool[part] = nil
                if entry._pw then entry._pw[part] = nil end
            end
        end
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
            line.Transparency = 0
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
secEspDisplay:AddToggle("BodyFill", {
    Text = "Body fill (per body part, no cap)",
    Default = true,
    Tooltip = "Draws a translucent colored square over every body part — head, torso, arms, legs — so the fill follows the body instead of one big rectangle. Drawn with the Drawing API, which has no engine cap: EVERY target in range gets it (Roblox Highlights cap at ~31, which is why this is drawn instead).",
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
    -- stale HUD guis from older (ScreenGui-era) loads
    for _, v in ipairs(Players:GetPlayers()) do
        local pg = v:FindFirstChildOfClass("PlayerGui")
        if pg then
            for _, g in ipairs(pg:GetChildren()) do
                if g.Name == "LS_ESP_HUD" then pcall(function() g:Destroy() end) end
            end
        end
    end
    -- stale chams highlights on characters (the chams build never cleaned them)
    local function sweepHighlights(root)
        if not root then return end
        for _, d in ipairs(root:GetDescendants()) do
            if d.Name == "LS_ESP_Glow" then pcall(function() d:Destroy() end) end
        end
    end
    sweepHighlights(workspace)
    for _, v in ipairs(Players:GetPlayers()) do
        if v.Character then sweepHighlights(v.Character) end
    end
    -- stale Drawing objects from broken generations (kill the whole cache
    -- BEFORE this instance draws anything; we are the only Drawing user)
    pcall(cleardrawcache)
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
    pcall(espPartsFrame)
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
                "Fired: %d   Accepted: %d   Denied: %d\nSweeps: %d   Reach shrinks: %d\nRadius: %.1f blocks   Remotes: %s\nRank mine: %s   Locked blocks in reach: %d\nTrash: %d trashed, %d denied   last: %s\nPoints: %d   Upgrades: %d bought, %d spent   last: %s\nTrash note: %s",
                Stats.fired, Stats.accepted, Stats.denied, Stats.sweeps, Stats.reaches,
                radiusBlocks, (BreakStart and BreakFinish) and "ok" or "MISSING",
                rankState, Stats.rankSkipped,
                Trash.Stats.trashed, Trash.Stats.denied, Trash.Stats.lastSweep,
                Upgrades.Points(), Upgrades.Stats.bought, Upgrades.Stats.spent,
                Upgrades.Stats.lastBuy,
                (os.clock() - TrashNoteAt < 120) and TrashNote or "-"))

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

            eatP:Set(string.format(
                "State: %s   Off-hand: %s\nEats: %d   Refused: %d   Threshold: %d\nSlow override: %s\n%s",
                Eat.state,
                Eat.lastOffhand,
                Eat.eats, Eat.failed,
                tonumber(EZ.Flags.EatThreshold) or 17,
                EZ.Flags.NoEatSlow and "ON (risky)" or "off",
                Eat.lastError ~= "" and ("note: " .. Eat.lastError) or "no issues"))

            do -- Auto Upgrades live rows: points + level / current % / next cost
                local upgPts = Upgrades.Points()
                upgPtsP:Set("Points: " .. upgPts)
                local lv = Upgrades.Levels()
                for id, handle in pairs(upgRowP) do
                    local def = UpgradesCfg.Defs and UpgradesCfg.Defs[id]
                    local lvl = tonumber(lv[id]) or 0
                    local maxL = tonumber(def and def.maxLevel) or 10
                    local pct = (tonumber(def and def.perLevel) or 0) * lvl * 100
                    local pstr = (pct == math.floor(pct)) and string.format("%d", pct)
                        or string.format("%.1f", pct)
                    local stat = upgStatName[def and def.effect] or (def and def.effect) or "?"
                    local sign = (def and def.effect) == "repair" and "-" or "+"
                    local line
                    if lvl >= maxL then
                        line = string.format("lvl %d/%d  ·  %s%s%% %s  ·  MAXED", lvl, maxL, sign, pstr, stat)
                    else
                        local cost = Rules.upgradeCost and Rules.upgradeCost(id, lvl + 1)
                        local blocked = ""
                        if Rules.upgradeRequirements then
                            local reqOk, reqId, reqLvl = Rules.upgradeRequirements(lv, id)
                            if not reqOk then
                                blocked = string.format("  ·  needs %s lvl %s", tostring(reqId), tostring(reqLvl))
                            end
                        end
                        if blocked == "" and cost then
                            local left = upgPts - cost
                            line = string.format("lvl %d/%d  ·  %s%s%% %s  ·  next lvl: %d pts%s",
                                lvl, maxL, sign, pstr, stat, cost,
                                left < 0 and string.format(" (need %d more)", -left) or "")
                        else
                            line = string.format("lvl %d/%d  ·  %s%s%% %s%s",
                                lvl, maxL, sign, pstr, stat, blocked)
                        end
                    end
                    pcall(function() handle:Set(line) end)
                end
            end
            local fps = fpsCount * 2 -- renderers tick every 0.5 s
            fpsCount = 0
            perfP:Set(string.format("FPS: %d   Entities: %d\nCap: %s   Shadows: %s   FX: %s",
                fps,
                (function() local n = 0; for _ in pairs(ESPState.entries) do n = n + 1 end return n end)(),
                EZ.Flags.PerfFpsCap and (tonumber(EZ.Flags.PerfFpsVal) or 240) or "60 (Roblox)",
                Lighting.GlobalShadows and "on" or (EZ.Flags.PerfNoShadows and "OFF" or "on"),
                EZ.Flags.PerfNoFX and "OFF" or "on"))

            -- housekeeping: stale keys would otherwise grow unbounded over a
            -- long session (RecentCell during mining, dead characters in the
            -- aura's invulnerability tracker pin old character instances)
            if os.clock() - (lastPrune or 0) > 5 then
                lastPrune = os.clock()
                if EZ.Flags.PerfFlatBlocks then
                    pcall(setFlatBlocks, true) -- flatten blocks that regenerated
                end
                local nowC = os.clock()
                for key, untilT in pairs(RecentCell) do
                    if nowC > untilT then RecentCell[key] = nil end
                end
                for char, t in pairs(Aura.victimAt) do
                    if nowC - t > 10 or char.Parent == nil then Aura.victimAt[char] = nil end
                end
            end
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
    { "BodyFill", true }, { "ESPDistanceOn", true }, { "ESPStats", true }, { "ESPTracers", false },
    { "ESPDistance", 250 }, { "AuraSkipFriends", true }, { "AuraCrit", true },
    { "AuraRange", 8.5 }, { "AuraCadence", 0.96 }, { "SpeedMult", 2 }, { "ProtectFriends", true },
    { "AutoEat", false }, { "EatThreshold", 17 }, { "EatPriority", "best" }, { "NoEatSlow", false },
} do
    if EZ.Flags[pair[1]] == nil then
        EZ.Flags[pair[1]] = pair[2]
    end
end

-- Auto Trash: re-sync the engine from the normalized flags (the snippet's
-- own post-autoload block - same nil-flag problem the loop above fixes)
Trash.Config.Mode = EZ.Flags.TrashMode or "bin"
Trash.Config.JunkIds = Trash.LabelsToIds(EZ.Flags.TrashJunkIds or { Cobblestone = true })
Trash.Config.JunkCategories = EZ.Flags.TrashCats or {}
Trash.Config.MaxRarity = EZ.Flags.TrashMaxRarity or "common"
Trash.Config.KeepEnchanted = EZ.Flags.TrashKeepEnchanted ~= false
Trash.Config.DropWhileInCombat = EZ.Flags.TrashDropCombat == true
Trash.Config.IncludeHotbar = EZ.Flags.TrashHotbar == true
Trash.Config.MinHealthPct = EZ.Flags.TrashMinHP or 30
Trash.Config.JunkIds.shield = nil -- auto-eat parks the off-hand shield in a
-- bag slot during every bite; a bag-slot shield is never safe to trash
if EZ.Flags.TrashEnable == true then
    Trash.SetEnabled(true)
end

-- Auto Upgrades: the +1 buttons replaced the target sliders, so auto mode
-- starts with no targets (inert until targets are set) instead of silently
-- buying toward the engine defaults. Still honor UpgEnable if a config
-- autoloads it ON.
Upgrades.Config.Targets = {}
if EZ.Flags.UpgEnable == true then
    Upgrades.SetEnabled(true)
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
    -- unhook the attack protection
    pcall(function()
        if PROTECT.attackFire and oth and oth.unhook then
            oth.unhook(PROTECT.attackFire)
        end
    end)
    pcall(function()
        if PROTECT.oldNamecall then
            hookmetamethod(game, "__namecall", PROTECT.oldNamecall)
        end
    end)
    -- restore the movement constants no matter how we unload
    if GameConfig and GameConfig.Movement then
        GameConfig.Movement.BaseMovementSpeed = SpeedORIG.base
        GameConfig.Movement.SprintSpeed = SpeedORIG.sprint
    end
    -- stop any eat session, hand the off-hand back, drop the slow override
    pcall(function() if EatCancelR then EatCancelR:FireServer() end end)
    Eat.state = "idle"
    eatRestore()
    setNoEatSlow(false)
    -- stop auto trash + restore any suppressed bin UI listeners
    pcall(function()
        if getgenv().__LS_AUTOTRASH_DESTROY then getgenv().__LS_AUTOTRASH_DESTROY() end
    end)
    -- stop auto upgrades
    pcall(function()
        if getgenv().__LS_UPGRADES_DESTROY then getgenv().__LS_UPGRADES_DESTROY() end
    end)
    -- restore the perf toggles
    pcall(function() Lighting.GlobalShadows = shadowsORIG end)
    pcall(function() setPostEffects(false) end)
    pcall(function() setfpscap(60) end)
    pcall(function() setFlatBlocks(false) end)
    -- tear down the ESP HUD gui
    if ESPState.gui then
        pcall(function() ESPState.gui:Destroy() end)
        ESPState.gui = nil
    end
    -- tear down every ESP artifact
    for _, entry in pairs(ESPState.entries) do
        espEntryDestroy(entry)
        if entry.partDraws then
            for _, sq in pairs(entry.partDraws) do
                pcall(function() sq:Remove() end)
            end
        end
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
    PROTECT = PROTECT,
    Eat = Eat,
    Trash = Trash,
    Upgrades = Upgrades,
    handles = { master = masterHandle, fast = fastHandle, aura = auraHandle, whitelist = whitelistHandle },
}
