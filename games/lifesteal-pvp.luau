-- GameId (universe) 10779163602 = the original "[⚔️] LifeSteal PVP!";
-- 10792941680 = the 2026-12-22 relaunch "[⚔️BACK] Lifesteal PVP" (same VL
-- framework, remotes and client modules - verified live). Accept both.
if game.GameId ~= 10792941680 and game.GameId ~= 10779163602 then return end

-- Blacklist gate (2026-12-27): usernames listed in the repo's blacklist.txt
-- cannot load the hub at all — checked BEFORE anything builds. A failed or
-- empty fetch is fail-open (nobody gets locked out because GitHub hiccuped).
-- The file is edited by the owner on GitHub and takes effect on next load.
do
    local okList, listSrc = pcall(function()
        return game:HttpGet("https://raw.githubusercontent.com/Beastaive22/EZ-UI-Library/main/blacklist.txt")
    end)
    if okList and type(listSrc) == "string" and #listSrc > 0 then
        local me = string.lower(game:GetService("Players").LocalPlayer.Name)
        for entry in string.gmatch(listSrc, "[^\r\n]+") do
            entry = string.lower((entry:gsub("%s+", "")))
            if entry ~= "" and string.sub(entry, 1, 1) ~= "#" and entry == me then
                return
            end
        end
    end
end

--[[
    LifeSteal PVP — Mine Aura · Kill Aura · Auto Eat · Auto Trash · Auto Upgrades · Market Sniper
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
-- Auto Trash engine v2 - re-integrated from
-- "Downloads/Roblox Script Projects/LifeSteal PVP/auto-trash.luau"
-- (2026-12-22 rewrite: the ticked junk list is the ONLY decision -
-- no whitelist mode, no auto-junk, no rarity floor, no enchanted
-- keep, no shield strip. Bin true-delete when calm; waits out the
-- combat tag instead of dropping. Bulk guard now syncs the UI
-- toggle. Mechanics re-verified live 2026-12-22, see the source
-- file header for the full inventory/trash mechanics doc.)
-- Service locals, find and VL above are the module's own.
-- Do not edit the logic here - edit the source file and re-integrate.
----------------------------------------------------------------
----------------------------------------------------------------
-- Engine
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
local InvSync = Net and Net.get and Net.get("InvSync")

local Trash = {
    Config = {
        Enabled = false,
        DropWhileTagged = true, -- user rule: in combat the bin is locked, throw junk on the ground
        ScanEvery = 2,          -- fallback full-scan cadence (the event feed is primary)
        MaxPerSweep = 40,       -- bin deletes per disposal (a full bag needs ~27)
        DropCap = 12,           -- ground drops per disposal (loot scatter cap)
        IncludeHotbar = false,
        MinHealthPct = 0,       -- bin mode has no window; HP gate off by default
        BulkGuardMax = 40,      -- verified disposals/60s backstop (0 = off)
        KeepEnchanted = true,   -- enchanted items are NEVER auto-trashed while on
        JunkIds = { cobble = true },
        JunkCategories = {},
    },
    Stats = {
        swept = 0, trashed = 0, fired = 0, denied = 0, aborts = 0,
        combatDrops = 0, events = 0, instant = 0,
        lastSweep = "-", lastError = "",
        items = {},           -- [itemId] = lifetime count disposed
        recentlyDropped = {}, -- [itemId] = os.clock() of the last drop (re-drop skip)
    },
    Queue = {},  -- [slot] = os.clock() when the junk arrived (event feed)
    OnEvent = nil,
    _uiSync = nil,
    _loop = nil,
    _conn = nil,
}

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

local function eatingNow()
    local char = lp.Character
    if char and char:GetAttribute("Eating") then return true end
    return false
end

-- THE decision. Ticked id or ticked category = junk. Enchanted items are
-- kept while KeepEnchanted is on (user rule: enchanted = keep). noDrop and
-- unknown defs are hard-kept (starter kit safety).
local function junkReason(entry, def)
    if not (entry and def) then return nil end
    if def.noDrop then return nil end
    if Trash.Config.KeepEnchanted ~= false and entry.e and next(entry.e) ~= nil then
        return nil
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
    if Items and Items.Defs and Items.Defs[label] then return label end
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
-- Bin session: invisible (no window ever renders)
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
    -- stale-session recovery vs manual-bin respect: if State.bin.open is
    -- true, close ONCE and re-check. If it clears, it was a stale mirror of
    -- a server force-closed session; if it stays open, a REAL session is
    -- live (probably the user's own manual bin) - never force-close that.
    if State and State.bin and State.bin.open then
        pcall(function() BinClose:FireServer() end)
        local tStale = os.clock()
        while State and State.bin and State.bin.open and os.clock() - tStale < 1 do
            task.wait(0.1)
        end
        if State and State.bin and State.bin.open then
            return nil, "a bin session is already open (manual bin?)"
        end
    end

    suppressBinOpenUI()

    local sessionPayload, closedByServer = nil, false
    local probeConn = BinOpen.OnClientEvent:Connect(function(payload)
        if type(payload) == "table" then sessionPayload = payload end
    end)
    local closeConn = BinClose.OnClientEvent:Connect(function()
        closedByServer = true
    end)

    -- the invoke runs DETACHED: a RemoteFunction that never replies (server
    -- lag spike) would otherwise hang the sweep loop forever on this yield
    -- (2026-12-22: the whole loop was found suspended exactly here). The
    -- session state comes from the BinOpen event below, not from the return.
    task.spawn(function()
        pcall(function() MenuCommand:InvokeServer("bin") end)
    end)
    local t0 = os.clock()
    while sessionPayload == nil and not closedByServer and os.clock() - t0 < 8 do
        if combatTagged() then closedByServer = true end
        -- lag: our BinOpen probe may miss the event while the session is
        -- real - the State module's own mirror is the truth
        if State and State.bin and State.bin.open then sessionPayload = sessionPayload or {} end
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

local function sweepSlotList(list, modeOverride)
    -- bin = BinQuick true delete (needs a session); drop = State.drop
    local mode = modeOverride or "bin"
    local useBin = mode ~= "drop"
    if not useBin and not (State and State.drop) then
        return false, "drop mode unavailable (State missing)", 0, 0
    end

    local session = nil
    if useBin then
        local err
        session, err = openBinSession()
        if not session then return false, err, 0, 0 end
    end

    local cap = useBin and (tonumber(Trash.Config.MaxPerSweep) or 40)
        or (tonumber(Trash.Config.DropCap) or 12)

    -- burst firing: fire the whole list with tiny spacing, then ONE
    -- reconcile window counts what the server actually accepted. Refused
    -- stacks stay in the bag and the next feed/scan re-throws them.
    local trashed, attempted = 0, 0
    local spacing = useBin and 0.12 or 0.1
    local fired = {}
    for _, j in ipairs(list) do
        if attempted >= cap then break end
        if useBin and (session.closed() or combatTagged()) then
            Trash.Stats.aborts = Trash.Stats.aborts + 1
            break
        end
        local entry = State and State.inv and State.inv[j.slot]
        if entry and entry.i == j.id then
            if not useBin then
                -- drop boomerang: the server re-picks your own drops up
                -- while you stand still; re-drop what came home after a
                -- short skip (10 s - the user wants the bag EMPTY of junk)
                local lastDrop = Trash.Stats.recentlyDropped[j.id]
                if lastDrop and os.clock() - lastDrop < 10 then
                    continue
                end
            end
            attempted = attempted + 1
            if useBin then
                pcall(function() BinQuick:FireServer(j.slot, true) end)
            else
                pcall(function() State.drop(j.slot, tonumber(j.n) or 1) end)
                Trash.Stats.recentlyDropped[j.id] = os.clock()
            end
            fired[#fired + 1] = { slot = j.slot, id = j.id, n = tonumber(j.n) or 1 }
            Trash.Stats.fired = Trash.Stats.fired + 1
            task.wait(spacing)
        end
    end

    local t1 = os.clock()
    while os.clock() - t1 < 0.9 do
        task.wait(0.1)
        local allGone = true
        for _, f in ipairs(fired) do
            local e2 = State and State.inv and State.inv[f.slot]
            if e2 and e2.i == f.id then allGone = false end
        end
        if allGone then break end
    end
    for _, f in ipairs(fired) do
        local e2 = State and State.inv and State.inv[f.slot]
        if not e2 or e2.i ~= f.id then
            trashed = trashed + 1
            Trash.Stats.items[f.id] = (Trash.Stats.items[f.id] or 0) + f.n
        else
            Trash.Stats.denied = Trash.Stats.denied + 1
        end
    end

    if session then
        session.finish()
    end
    Trash.Stats.trashed = Trash.Stats.trashed + trashed
    return trashed > 0, string.format("%d %s (%d attempted)", trashed,
        mode == "drop" and "dropped" or "trashed", attempted), trashed, attempted
end

-- deduped event reporting: idle gates log once per state change, not every
-- scan (the activity log stays readable)
local function report(ok, msg)
    if ok then
        Trash._lastWarn = nil
        if Trash.OnEvent then pcall(Trash.OnEvent, "sweep", msg) end
        return true, msg
    end
    if msg == Trash._lastWarn then return false, msg end
    Trash._lastWarn = msg
    if Trash.OnEvent then pcall(Trash.OnEvent, "warn", msg) end
    return false, msg
end

-- Shared disposal path for both the event feed and the full scan: mode
-- selection (bin when calm, drop when tagged if allowed), gates, bulk guard.
function Trash.runDisposal(list)
    local tagged = combatTagged()
    local mode = "bin"
    if tagged then
        if Trash.Config.DropWhileTagged and os.clock() >= (Trash.Config.CombatHoldUntil or 0) then
            mode = "drop"
            Trash.Stats.combatDrops = (Trash.Stats.combatDrops or 0) + 1
        else
            return report(false, "bin locked: combat-tagged - waiting for calm")
        end
    end
    if eatingNow() then return report(false, "eating - sweep skipped") end
    local hpFloor = tonumber(Trash.Config.MinHealthPct) or 0
    if hpFloor > 0 and healthPct() < hpFloor then
        return report(false, string.format("hp below %d%% - skipped", hpFloor))
    end
    local ok, msg, count, attempted = sweepSlotList(list, mode)
    Trash.Stats.swept = Trash.Stats.swept + 1
    Trash.Stats.lastSweep = msg
    -- BULK CIRCUIT BREAKER: counts VERIFIED disposals only. When it trips,
    -- the toggle checkbox is synced OFF via Trash._uiSync - the v1 bug was
    -- the engine dying silently while the UI still showed "on".
    if (tonumber(count) or 0) > 0 then
        local bulkMax = tonumber(Trash.Config.BulkGuardMax) or 40
        if bulkMax > 0 then
            Trash.Stats.bulk = Trash.Stats.bulk or {}
            local bw = Trash.Stats.bulk
            local nowClock = os.clock()
            for i = #bw, 1, -1 do
                if nowClock - bw[i] > 60 then table.remove(bw, i) end
            end
            for _ = 1, count do bw[#bw + 1] = nowClock end
            if #bw >= bulkMax then
                Trash.Stats.bulk = {}
                local guardMsg = string.format(
                    "BULK GUARD: %d+ items disposed in 60s - auto trash STOPPED. Check the junk list, re-enable it in the Trash tab.",
                    bulkMax)
                if Trash.OnEvent then pcall(Trash.OnEvent, "warn", guardMsg) end
                Trash.SetEnabled(false)
                return false, guardMsg
            end
        end
    end
    -- combat-drop calibration: two consecutive all-denied tagged DROP
    -- disposals (attempted > 0, nothing stayed gone) mean the server refuses
    -- drops mid-combat - pause instead of spamming refused fires
    if tagged and mode == "drop" then
        if (tonumber(count) or 0) > 0 then
            Trash._combatDropFails = 0
        elseif (tonumber(attempted) or 0) > 0 then
            Trash._combatDropFails = (Trash._combatDropFails or 0) + 1
            if Trash._combatDropFails >= 2 then
                Trash._combatDropFails = 0
                Trash.Config.CombatHoldUntil = os.clock() + 60
                if Trash.OnEvent then
                    pcall(Trash.OnEvent, "warn",
                        "server refuses drops while combat-tagged - pausing 60s")
                end
            end
        end
    end
    return report(ok, msg)
end

function Trash.SweepOnce()
    if not (State and Items) then return report(false, "State/Items missing") end
    local junk = Trash.Preview()
    if #junk == 0 then
        return report(false, "nothing in the bag matches the junk list")
    end
    local tagged = combatTagged()
    local cap = tagged and (tonumber(Trash.Config.DropCap) or 12)
        or (tonumber(Trash.Config.MaxPerSweep) or 40)
    if #junk > cap then
        local trimmed = {}
        for i = 1, cap do trimmed[i] = junk[i] end
        junk = trimmed
    end
    return Trash.runDisposal(junk)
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

----------------------------------------------------------------
-- EVENT FEED: the game's own inventory change channel
-- InvSync fires (changes, clearAll, selected, ackSeq) where changes is
-- { [slotNumber] = entry or nil }. Every junk arrival is queued here
-- within ~0.1 s of the server knowing about it.
----------------------------------------------------------------
function Trash.OnInvSync(changes, clearAll)
    if not Trash.Config.Enabled then return end
    if type(changes) ~= "table" or not (State and Items) then return end
    local first = Trash.Config.IncludeHotbar and 1 or 10
    for slot, entry in pairs(changes) do
        local s = tonumber(slot)
        if s and s >= first and s <= 36 and type(entry) == "table" and type(entry.i) == "string" then
            local def = Items.Defs[entry.i]
            if junkReason(entry, def) then
                if not Trash.Queue[s] then
                    Trash.Queue[s] = os.clock()
                    Trash.Stats.events = Trash.Stats.events + 1
                end
            end
        end
    end
end
if InvSync then
    Trash._conn = InvSync.OnClientEvent:Connect(Trash.OnInvSync)
end

function Trash.SetEnabled(v)
    v = (v == true)
    -- idempotence is load-bearing: the EZ toggle's Set() ALWAYS fires its
    -- callback (Library.lua toggle:Set has no silent flag), so _uiSync ->
    -- Set -> Callback -> SetEnabled would recurse forever without this
    -- early return (observed: C stack overflow, loop thread born suspended)
    if Trash.Config.Enabled == v and (not v or Trash._loop) then return end
    Trash.Config.Enabled = v
    if Trash.OnEvent then
        pcall(Trash.OnEvent, "state", Trash.Config.Enabled and "enabled" or "disabled")
    end
    if Trash._uiSync then pcall(Trash._uiSync, Trash.Config.Enabled) end
    if Trash.Config.Enabled and not Trash._loop then
        Trash._loop = task.spawn(function()
            local lastScan = 0
            while Trash.Config.Enabled do
                Trash._loopBeat = os.clock() -- liveness probe for external checks
                local didWork = false
                -- 1) EVENT PATH: drain the junk queue (instant reaction)
                if next(Trash.Queue) then
                    local tagged = combatTagged()
                    local canDispose = not tagged
                        or (Trash.Config.DropWhileTagged == true
                            and os.clock() >= (Trash.Config.CombatHoldUntil or 0))
                    local oldest = math.huge
                    for _, t in pairs(Trash.Queue) do
                        if t < oldest then oldest = t end
                    end
                    if canDispose and os.clock() - oldest >= 0.4 then
                        -- 0.4 s debounce: kill-loot bursts become ONE disposal
                        local list = {}
                        for slot in pairs(Trash.Queue) do
                            Trash.Queue[slot] = nil
                            local e = State and State.inv and State.inv[slot]
                            if e and type(e.i) == "string" then
                                local def = Items and Items.Defs[e.i]
                                if junkReason(e, def) then
                                    list[#list + 1] = {
                                        slot = slot, id = e.i,
                                        n = tonumber(e.n) or 1,
                                        name = Trash.ItemName(e.i),
                                    }
                                end
                            end
                        end
                        if #list > 0 then
                            Trash.Stats.instant = Trash.Stats.instant + #list
                            pcall(Trash.runDisposal, list)
                            didWork = true
                        end
                    elseif not canDispose then
                        -- tagged and drops not allowed: keep queued, flush
                        -- the moment the tag clears (checked every 0.1 s)
                        report(false, "bin locked: combat-tagged - waiting for calm")
                    end
                end
                -- 2) FALLBACK: full scan every ScanEvery seconds
                if not didWork
                    and os.clock() - lastScan >= (tonumber(Trash.Config.ScanEvery) or 2) then
                    lastScan = os.clock()
                    pcall(Trash.SweepOnce)
                end
                task.wait(0.1)
            end
            Trash._loop = nil
        end)
    end
end

getgenv().__LS_AUTOTRASH_LOADED = true
getgenv().__LS_AUTOTRASH = Trash
getgenv().__LS_AUTOTRASH_DESTROY = function()
    if Trash._conn then pcall(function() Trash._conn:Disconnect() end) end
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
-- ADMIN CONTROL (2026-12-27). Two halves:
-- (1) RECEIVER (runs for every user): listens on the RBXGeneral chat
--     channel for natural-language phrases authored by the owner's userId
--     and executes them LOCALLY — teleport to owner, full lockdown freeze
--     (anchor + blind overlay + storage lock), force-drop an item / armor /
--     everything, storage lock, remote kill switch. The phrases are plain
--     chat sentences ("where are you", "can i get your netherite_sword");
--     an optional trailing word targets one player, no name = every script
--     user. Everything is client-local and escapable by rejoining.
-- (2) PANEL (owner only): the Admin tab, built later in the file, sends
--     the same phrases via TextChannel:SendAsync.
-- The author is validated by immutable userId, never by display text, so
-- nobody can fake a command by typing the owner's name.
----------------------------------------------------------------
local function adminMain()
    local ADMIN_UID = 7875524160
    -- Encoded control channel: commands are short random-looking strings —
    -- "<actionChar><targetHash4>[<itemHash6>]<noise>" — built by the owner's
    -- panel, decoded by every user's receiver. Nothing readable in chat: no
    -- action words, no player names (the receiver hashes every online name
    -- to resolve the target). The trailing noise char is random so the same
    -- command never looks alike twice. Hashes are djb2 mod 2^32 on the
    -- lowercase input. The action letters are uncommon word-openers so the
    -- owner's casual chat practically never decodes by accident (and then
    -- the 4-char hash still has to match an online player).
    local ACTIONS = {
        q = "tp", x = "freeze", d = "release", j = "dropall",
        v = "drop", k = "lock", w = "unlock", z = "kill",
    }
    local function ezHash(s, chars)
        local h = 5381
        for i = 1, #s do
            h = (h * 33 + string.byte(s, i)) % 4294967296
        end
        return string.sub(string.format("%08x", h), 1, chars or 4)
    end
    local NOISE = "abcdefghijklmnopqrstuvwxyz0123456789"
    local function noiseChar()
        local i = math.random(1, #NOISE)
        return NOISE:sub(i, i)
    end
    local function encode(action, target, item)
        local cmd
        for ch, act in pairs(ACTIONS) do
            if act == action then cmd = ch break end
        end
        if not cmd then return nil end
        local out = cmd .. ezHash(string.lower(target or "all"), 4)
        if action == "drop" then
            out = out .. ezHash(string.lower(item or ""), 6)
        end
        return out .. noiseChar()
    end
    local A = { encode = encode, isOwner = lp.Name == "kizzyskrim", conns = {} }
    getgenv().__LS_ADMIN = A

    local ItemsDefs
    pcall(function() ItemsDefs = require(VL.Config.Items).Defs end)

    -- per-session control state + the keep-tidy loop (re-anchors after a
    -- respawn, closes any storage session that opens while locked/frozen)
    local ctl = { frozen = false, locked = false }
    local blindGui
    local loopThread

    local function stopLoop()
        if loopThread then pcall(function() task.cancel(loopThread) end) loopThread = nil end
    end
    local function startLoop()
        stopLoop()
        loopThread = task.spawn(function()
            while ctl.frozen or ctl.locked do
                pcall(function()
                    local ch = lp.Character
                    local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
                    if ctl.frozen and hrp and not hrp.Anchored then hrp.Anchored = true end
                    if (ctl.frozen or ctl.locked) and State then
                        if State.bin and State.bin.open and VLRemotes then
                            local bin = VLRemotes:FindFirstChild("BinClose")
                            if bin then bin:FireServer() end
                        end
                        if State.storage and State.storage.index and VLRemotes then
                            local inv = VLRemotes:FindFirstChild("InvClose")
                            if inv then inv:FireServer() end
                        end
                    end
                end)
                task.wait(0.25)
            end
        end)
    end

    local function setBlind(on)
        if on then
            if not blindGui or not blindGui.Parent then
                blindGui = Instance.new("ScreenGui")
                blindGui.Name = "EZ_Blind"
                blindGui.IgnoreGuiInset = true
                blindGui.DisplayOrder = 2147483647
                blindGui.ResetOnSpawn = false
                local cover = Instance.new("Frame")
                cover.Size = UDim2.fromScale(1, 1)
                cover.BackgroundColor3 = Color3.new(0, 0, 0)
                cover.BorderSizePixel = 0
                cover.Active = true
                cover.Parent = blindGui
            end
            local parent = lp:FindFirstChildOfClass("PlayerGui")
            if not parent then pcall(function() parent = gethui() end) end
            if parent then blindGui.Parent = parent end
            blindGui.Enabled = true
        elseif blindGui then
            blindGui.Enabled = false
        end
    end

    local function setFrozen(on)
        ctl.frozen = on
        local ch = lp.Character
        local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
        if hrp then hrp.Anchored = on end
        setBlind(on)
        if on then startLoop() else stopLoop() end
    end

    local function setLocked(on)
        ctl.locked = on
        if on then startLoop() else stopLoop() end
    end

    local function tpToOwner()
        local owner = Players:GetPlayerByUserId(ADMIN_UID)
        local oHrp = owner and owner.Character and owner.Character:FindFirstChild("HumanoidRootPart")
        local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
        if oHrp and myHrp then
            getgenv().__LS_LAST_LOCAL_TP = os.clock()
            myHrp.CFrame = oHrp.CFrame + oHrp.CFrame.LookVector * 3
        end
    end

    local function dropSlots(slots)
        if not (State and State.inv) then return 0 end
        local n = 0
        for _, slot in ipairs(slots) do
            local e = State.inv[slot]
            if e and e.i then
                pcall(function() State.drop(slot, math.max(e.n or 1, 1)) end)
                n = n + math.max(e.n or 1, 1)
            end
        end
        return n
    end

    local function dropItem(item)
        if not (State and State.inv) then return 0 end
        if string.lower(item) == "armor" then return dropSlots({ 37, 38, 39, 40 }) end
        local slots = {}
        for slot = 1, 41 do
            local e = State.inv[slot]
            if e and e.i == item then slots[#slots + 1] = slot end
        end
        if #slots == 0 and ItemsDefs then
            local want = string.lower(item)
            for id, def in pairs(ItemsDefs) do
                if string.lower(def.name or "") == want then
                    for slot = 1, 41 do
                        local e = State.inv[slot]
                        if e and e.i == id then slots[#slots + 1] = slot end
                    end
                    break
                end
            end
        end
        return dropSlots(slots)
    end

    local function dropAll()
        if not (State and State.inv) then return 0 end
        local slots = {}
        for slot = 1, 36 do
            local e = State.inv[slot]
            if e and e.i then slots[#slots + 1] = slot end
        end
        return dropSlots(slots)
    end

    local function killHub()
        pcall(function()
            if EZ and EZ.Destroy then EZ:Destroy() end
        end)
    end

    local function handleCommand(text)
        local t = string.gsub(string.lower(text), "%s+", "")
        local action = ACTIONS[string.sub(t, 1, 1)]
        if not action then return end
        local th = string.sub(t, 2, 5)
        if #th < 4 then return end
        -- resolve the target hash against online players (+ the "all" code)
        local target
        if th == ezHash("all", 4) then
            target = "all"
        else
            for _, p in ipairs(Players:GetPlayers()) do
                if ezHash(string.lower(p.Name), 4) == th then
                    target = p.Name
                    break
                end
            end
        end
        if not target then return end
        if target ~= "all" and string.lower(lp.Name) ~= target then return end
        if action == "drop" then
            local ih = string.sub(t, 6, 11)
            if #ih < 6 or not ItemsDefs then return end
            for id, def in pairs(ItemsDefs) do
                if ezHash(string.lower(id), 6) == ih or ezHash(string.lower(def.name or ""), 6) == ih then
                    dropItem(id)
                    return
                end
            end
            return
        end
        if action == "tp" then tpToOwner()
        elseif action == "freeze" then setFrozen(true)
        elseif action == "release" then setFrozen(false) setLocked(false)
        elseif action == "dropall" then dropAll()
        elseif action == "lock" then setLocked(true)
        elseif action == "unlock" then setLocked(false)
        elseif action == "kill" then killHub()
        end
    end

    -- owner never executes their own commands
    if not A.isOwner then
        task.spawn(function()
            local tcs = game:GetService("TextChatService")
            -- Player chat in this game is delivered through the SERVICE-level
            -- TextChatService.MessageReceived event (the game's own UI listens
            -- there); the per-channel events never fire for player messages.
            -- Both are hooked (deduped) in case either fires per delivery.
            local lastText, lastAt = nil, 0
            local function onChat(msg)
                local src = msg.TextSource
                if not src or src.UserId ~= ADMIN_UID then return end
                if msg.Status and msg.Status ~= Enum.TextChatMessageStatus.Success then return end
                local text = msg.Text
                if #text == 0 or #text > 200 then return end
                local now = os.clock()
                if text == lastText and now - lastAt < 1 then return end
                lastText, lastAt = text, now
                task.spawn(handleCommand, text)
            end
            local ok1, c1 = pcall(function()
                return tcs.MessageReceived:Connect(onChat)
            end)
            if ok1 and c1 then table.insert(A.conns, c1) end
            task.spawn(function()
                local chans = tcs:FindFirstChild("TextChannels") or tcs:WaitForChild("TextChannels", 15)
                local general = chans and (chans:FindFirstChild("RBXGeneral") or chans:WaitForChild("RBXGeneral", 15))
                if not general then return end
                local c2 = general.MessageReceived:Connect(onChat)
                table.insert(A.conns, c2)
            end)
        end)
    end

    function A.send(text)
        -- Scripted TextChannel:SendAsync messages only echo on the SENDER's
        -- client in this game (the server never relays them — verified: a
        -- readable message sent this way was invisible to another player).
        -- So the panel sends through the game's REAL input path: focus the
        -- chat input box, write the code into it, press Enter with the
        -- VirtualInputManager. That is byte-for-byte what a hand-typed
        -- message does, and hand-typed messages deliver everywhere.
        task.spawn(function()
            local ok, err = pcall(function()
                local pg = lp:FindFirstChildOfClass("PlayerGui")
                local vlc = pg and pg:FindFirstChild("VL_Chat")
                local root = vlc and vlc:FindFirstChild("Root")
                local px = root and root:FindFirstChild("Px")
                local input = px and px:FindFirstChild("Input")
                local box = input and input:FindFirstChild("Box")
                if not (box and box:IsA("TextBox")) then error("chat input not found") end
                local vim = game:GetService("VirtualInputManager")
                box:CaptureFocus()
                task.wait(0.08)
                box.Text = text
                task.wait(0.06)
                vim:SendKeyEvent(true, Enum.KeyCode.Return, false, game)
                task.wait(0.05)
                vim:SendKeyEvent(false, Enum.KeyCode.Return, false, game)
            end)
            if not ok then
                -- fallback: at least attempt the (sender-only) direct send
                pcall(function()
                    local tcs = game:GetService("TextChatService")
                    local chans = tcs:FindFirstChild("TextChannels")
                    local general = chans and chans:FindFirstChild("RBXGeneral")
                    if general then general:SendAsync(text) end
                end)
            end
        end)
        return true
    end
    -- console handles for live verification (owner-session tools, not UI)
    A._handleCommand = handleCommand
    A._setFrozen = setFrozen
    A._setLocked = setLocked
    A._tpToOwner = tpToOwner
    A._dropItem = dropItem
    A._dropAll = dropAll
    return A
end
adminMain()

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
    inCombatOk = nil, -- nil = unknown, true = tagged bites accepted, false = refused
    inCombatRetryAt = 0,
    startedTagged = false,
    verifyExtends = 0,
    swapAt = nil,
    stuckSince = nil,
    lastError = "",
    lastOffhand = "-",
    -- v2 fixes (2026-12-22: user reports bites dying mid-fight)
    lastRightBusy = 0,  -- last tick right-click was held (settle window for swaps)
    restarts = 0,       -- cancel-restarts used by the current bite (max 2)
    wasEating = false,  -- Character.Eating seen true this session (restart arming)
    startedAt = nil,    -- os.clock() of the current EatStart
    externalBite = false, -- the farm's gapple bite owns the off-hand right now
    _origPress = nil,   -- Use.press saved while our click-protection hook is in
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
            if (char:GetAttribute("Eating") or char:GetAttribute("Drawing"))
                and char:GetAttribute("ItemUseFactor") ~= 1 then
                char:SetAttribute("ItemUseFactor", 1)
            end
        end)
        if char:GetAttribute("Eating") or char:GetAttribute("Drawing") then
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

-- AUTOTOOL: swap to the best pickaxe for the block being mined. The mining
-- progress comes from Rules.mining(blockId, heldItem) — the best tool for
-- the block type wins. The swap runs once per sweep, before the first
-- break, and only when the currently selected slot mines worse.
local function autoToolSwap(partName)
    if not active("AutoTool") then return end
    if not (State and State.inv and State.selected and Rules and Blocks) then return end
    local blockId = partName
    if not Blocks.Types[blockId] then
        blockId = string.lower(string.gsub(blockId, "^sm_", ""))
    end
    if not Blocks.Types[blockId] then return end
    local bestSlot, bestProg
    for s = 1, 9 do
        local e = State.inv[s]
        if e and e.i then
            local okP, prog = pcall(Rules.mining, blockId, e.i)
            if okP and type(prog) == "number" and prog > 0 then
                if not bestProg or prog > bestProg then
                    bestSlot, bestProg = s, prog
                end
            end
        end
    end
    if bestSlot and bestSlot ~= State.selected then
        local SelectSlotR = VLRemotes and VLRemotes:FindFirstChild("SelectSlot")
        if SelectSlotR then
            pcall(function() SelectSlotR:FireServer(bestSlot) end)
            State.selected = bestSlot
        end
    end
end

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
        -- echo delay = swing -> server reply; the spread of recent delays is
        -- the network jitter the cadence bump absorbs
        local t0 = Aura.fireAt and Aura.fireAt[q - AURA_SEQ_BASE]
        if t0 then
            Aura.echoDelays = Aura.echoDelays or {}
            table.insert(Aura.echoDelays, os.clock() - t0)
            if #Aura.echoDelays > 12 then table.remove(Aura.echoDelays, 1) end
            Aura.fireAt[q - AURA_SEQ_BASE] = nil
        end
        -- charge feedback: the server's own verdict per swing (fresh = the
        -- arrival gap held the full weapon cooldown). fresh=false = network
        -- bunching compressed the gap -> stretch the cadence a notch; a fresh
        -- streak creeps back toward the slider. Never speeds above the slider.
        if not info.rejected then
            local adapt = Aura.adapt
            if not adapt then
                adapt = { mult = math.clamp(tonumber(EZ.Flags.AuraCadence) or 0.96, 0.85, 3), fresh = 0, late = 0 }
                Aura.adapt = adapt
            end
            local floor = math.clamp(tonumber(EZ.Flags.AuraCadence) or 0.96, 0.85, 3)
            if info.fresh == false then
                adapt.late = adapt.late + 1
                adapt.mult = math.min(adapt.mult * 1.05, 1.25)
            elseif info.fresh == true then
                adapt.fresh = adapt.fresh + 1
                adapt.mult = math.max(adapt.mult * 0.985, floor)
            end
        end
        if info.rejected then
            Aura.rejects = Aura.rejects + 1
            Aura.lastReject = tostring(info.reason or info.reject or info.r
                or info.why or info.msg or info.code or "?")
            botActivity("aura", "attack rejected: " .. Aura.lastReject)
            if log then log:Warn("Aura attack rejected: " .. Aura.lastReject) end
            -- a rejected swing must not burn a full weapon cooldown: retry
            -- shortly (most rejections are the 0.5 s victim invulnerability
            -- window — another attacker hit them, or our previous swing)
            -- a rejected swing must not burn a full weapon cooldown: retry
            -- shortly. The invuln gating itself is handled by victimAt (now
            -- fed by the Hurt hook below for OTHER players' hits too) and
            -- by the post-pick wait + rotation, so this only trims the blind
            -- block after rejections that victimAt cannot see yet.
            Aura.retryAt = os.clock() + 0.25
            if Eat.state == "eating" then
                Aura.eatRejects = (Aura.eatRejects or 0) + 1
                if Aura.eatRejects >= 3 then
                    Aura.eatRefused = true
                    if log then log:Warn("Aura: server rejects swings mid-eat - standing down for this bite") end
                end
            end
        else
            Aura.hits = Aura.hits + 1
            Aura.damage = Aura.damage + (tonumber(dmg) or 0)
            if typeof(char) == "Instance" then
                Aura.victimAt[char] = os.clock()
            end
        end
    end))
    -- OTHER ATTACKERS refresh a victim's invulnerability window too - our
    -- own HitConfirm tracking alone misses that, so in group fights the
    -- aura burned ~half its swings on victims somebody else had just hit
    -- (measured live 2026-12-25: 6 hits / 8 rejected). Hurt's first args
    -- carry the victim character; record it the same way.
    do
        local HurtR = Net and Net.get and Net.get("Hurt")
        if HurtR then
            track(HurtR.OnClientEvent:Connect(function(...)
                for i = 1, 3 do
                    local v = select(i, ...)
                    if typeof(v) == "Instance" and v:FindFirstChildOfClass("Humanoid") then
                        Aura.victimAt[v] = os.clock()
                        break
                    end
                end
            end))
        end
    end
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

local TabMain = Window:AddTab("Mining", "pickaxe")
local TabCombat = Window:AddTab("Combat", "sword")
local TabFarm = Window:AddTab("Farm", "target")
local TabSurvival = Window:AddTab("Survival", "heart-pulse")
local TabESP = Window:AddTab("ESP", "eye")
local TabWorld = Window:AddTab("World", "globe")
local TabEconomy = Window:AddTab("Economy", "coins")
local TabStatus = Window:AddTab("Status", "chart-line")
local TabPerf = Window:AddTab("Perf", "gauge")
-- ADMIN PANEL TAB — created ONLY for the owner (checked by username);
-- every other player never sees this tab exist.
local TabAdmin
if getgenv().__LS_ADMIN and getgenv().__LS_ADMIN.isOwner then
    TabAdmin = Window:AddTab("Admin", "crown")
end

----------------------------------------------------------------
-- MARKET tab (Market Sniper) - 2026-12-24
-- Engine + UI live inside one function (Luau 200 top-local cap).
-- Mechanics doc: engine header in
-- "Downloads/Roblox Script Projects/LifeSteal PVP/market-sniper.luau"
-- + the game note. Remote calls: page (read-only) verified live
-- headless; buy = the game's own confirm-dialog call. Safety rails:
-- session spend cap, money guard, own-listing skip, call timeouts,
-- force-off at load (never auto-starts from a saved config).
----------------------------------------------------------------
local function marketMain()
--[[
    Market Sniper engine - LifeSteal PVP (2026-12-24)
    UI-free engine for the hub's Market tab (same pattern as auto-trash.luau).
    All mechanics live-verified 2026-12-24 (game note "Market Sniper recon"):

      * VLRemotes.Market (RemoteFunction) is stateless - "page" answered
        with the market window CLOSED (verified live).
      * Market:InvokeServer("page", sort, q, page, cursor) ->
        {ok, list, pages, total, vid, page, q, sort}.
        Row = { lid, item = {i, n, d, e}, p = price, sn = seller,
                left = seconds left, mine = own listing }.
      * q matches the item DISPLAY NAME, case-insensitive substring:
        "Netherite Sword" hits (513 rows), the id "netherite_sword" does
        not (0 rows). "ench" even matches "Bottle o' Enchanting".
      * sort "cheap" puts the cheapest listing first, so a snipe candidate
        is always at the front of page 1.
      * Market:InvokeServer("buy", lid, price) -> {ok, msg?} - this is
        exactly what the game's own confirm dialog sends (MarketUI line
        ~1764); the listing's CURRENT price rides along as a race guard.
      * THE BUY IS NPC-GATED (probed live 2026-12-24): the server refuses
        buys away from the Market NPC (HeartbreakSpawn.NPCs.Market at
        -51, 27.16, 0, inside the spawn safe zone) with "Go back to the
        Market NPC." Page calls work anywhere; firing the NPC's
        ProximityPrompt from range does NOT unlock buying - the gate is
        true distance at buy time. The engine either buys within range
        or (opt-in Config.AutoTP) hops to the NPC, buys and hops back.
        Tagged players get ejected from the safe zone, so AutoTP skips
        tagged ticks (the hop itself is otherwise position-correction
        territory, not ban territory - see TP Underground).
      * "Your inventory is full!" - a full bag (41/41) blocks every buy;
        the engine backs off 30 s and says so instead of hammering.
      * Server rate limits (VL.Config.Market.Rate token buckets):
        page ~3/s refill (burst 8), buy ~1/s (burst 3). The engine spaces
        page calls 0.4 s apart and buys 1.05 s apart - never faster than
        a player clicking through the UI.
      * Market scale during recon: 302 pages x 36 rows (~10.8k listings);
        netherite swords 1032+ (user ballpark 1k-2k), netherite axes 699.

    Safety rails (spends REAL money - the bin wipes taught us why these
    are load-bearing):
      * Session spend cap (Config.Cap, $) counts CONFIRMED buys and
        force-stops the engine when hit; 0 = off (not recommended).
      * The Money attribute is checked before every buy.
      * Own listings (row.mine) are never bought.
      * Every remote call runs detached with a client-side timeout - a
        hung server reply cannot freeze the loop (the MenuCommand
        InvokeServer("bin") hang trap). A buy that times out is
        reconciled against the Money attribute so spent tracking stays
        honest in both directions.
      * Rules persist to Potassium workspace file
        LifeStealMarketSniper/rules.txt (one "price=query" per line), so
        a rule left behind keeps sniping after a rejoin - remove rules
        you no longer want.

    Public API (getgenv().__LS_MARKET):
      Market.Config        {ScanEvery=10, Cap=1000, SkipEnchanted=false}
      Market.Rules         array of {max=number, q=string, key=string}
      Market.AddRule(q, price)  -> ok, msg  (+ read-only match probe)
      Market.RemoveRule(key)    -> ok, msg   (key from RuleValues())
      Market.RuleValues()       -> {[key]="display"} for a dropdown
      Market.RulesText()        -> multiline rules readout
      Market.ScanOnce()         -> one full scan cycle now
      Market.Stats              {scans, bought, spent, refused, last, lastScan}
      Market.Enabled()          -> run gate (hub overrides with MasterEnable)
      Market.forceOff()         -> stop + untick (hub wires _handle)
      Market.OnEvent            optional (kind, text) logger
        kinds: "info", "warn", "buy" (a confirmed snipe)
]]

if getgenv().__LS_MARKET_LOADED then
    pcall(function() getgenv().__LS_MARKET_DESTROY() end)
end

local Players = game:GetService("Players")
local lp = Players.LocalPlayer

local Market = {
    enabled = false,
    Config = { ScanEvery = 10, Cap = 1000, SkipEnchanted = false, AutoTP = false },
    Rules = {},
    Stats = { scans = 0, bought = 0, spent = 0, refused = 0, missed = 0, last = "-", lastScan = "-" },
    OnEvent = nil,
    STOP = false,
    _lastBuy = 0,
    _lastRefusedLog = 0,
    _lastMissedLog = 0,
    _invFullUntil = 0,
    _noRulesWarned = nil,
}
Market.Enabled = function() return Market.enabled == true end

local function say(kind, text)
    if Market.OnEvent then pcall(Market.OnEvent, kind, text) end
end

-- remotes + item names (self-contained so the file also loads standalone)
local VLRemotes = game:GetService("ReplicatedStorage"):FindFirstChild("VLRemotes")
local MarketR = VLRemotes and VLRemotes:FindFirstChild("Market")
local ItemsDefs
pcall(function()
    ItemsDefs = require(game:GetService("ReplicatedStorage"):WaitForChild("VL"):WaitForChild("Config"):WaitForChild("Items")).Defs
end)

----------------------------------------------------------------
-- Rules persistence (writefile, Potassium workspace-relative)
----------------------------------------------------------------
local RULES_DIR = "LifeStealMarketSniper"
local RULES_FILE = RULES_DIR .. "/rules.txt"

local function ruleKey(q, max)
    return q .. "$" .. tostring(max)
end

local function saveRules()
    pcall(function()
        if not isfolder(RULES_DIR) then makefolder(RULES_DIR) end
        local lines = {}
        for _, r in ipairs(Market.Rules) do
            table.insert(lines, tostring(r.max) .. "=" .. r.q)
        end
        writefile(RULES_FILE, table.concat(lines, "\n"))
    end)
end

local function loadRules()
    Market.Rules = {}
    pcall(function()
        if isfile(RULES_FILE) then
            for line in string.gmatch(readfile(RULES_FILE) or "", "[^\r\n]+") do
                local price, q = line:match("^%s*(%d+)%s*=(.+)$")
                if price and q and q:match("%S") then
                    q = q:match("^%s*(.-)%s*$")
                    table.insert(Market.Rules, { max = tonumber(price), q = q:sub(1, 24), key = ruleKey(q:sub(1, 24), tonumber(price)) })
                end
            end
        end
    end)
end

----------------------------------------------------------------
-- Remote plumbing (detached invokes with timeouts)
----------------------------------------------------------------
local function invokeWithTimeout(fn, timeoutS)
    local done, result = false, nil
    task.spawn(function()
        local ok, res = pcall(fn)
        result = ok and res or nil
        done = true
    end)
    local t0 = os.clock()
    while not done and os.clock() - t0 < (timeoutS or 8) do
        task.wait(0.1)
    end
    return done, result
end

local function moneyNow()
    return tonumber(lp:GetAttribute("Money")) or 0
end

-- Auto Trash interplay (learned the hard way, live 2026-12-24): the trash
-- engine's event path bins a junk-listed item ~0.4 s after it lands in the
-- bag - a sniped item matching the junk list is money down the drain. The
-- engine therefore warns when a rule targets a junk-listed item and again
-- when such a buy lands.
local nameToId
local function idForName(name)
    if not ItemsDefs then return nil end
    if not nameToId then
        nameToId = {}
        for id, def in pairs(ItemsDefs) do
            if type(def) == "table" and type(def.name) == "string" then
                nameToId[def.name] = id
            end
        end
    end
    return nameToId[name]
end

local function trashJunkIds()
    local T = getgenv().__LS_AUTOTRASH
    return T and T.Config and T.Config.JunkIds or nil
end

local function warnJunkIfListed(id, context)
    if not id then return end
    local junk = trashJunkIds()
    if junk and junk[id] then
        local T = getgenv().__LS_AUTOTRASH
        local hotbarSafe = T and T.Config and T.Config.IncludeHotbar ~= true
        say("warn", context .. " - but your Auto Trash junk list contains '" .. id
            .. (hotbarSafe and "' and will bin it seconds after it lands. Move sniped copies to your hotbar (trash never touches slots 1-9), or remove '" .. id .. "' from the Auto Trash junk list."
                or "' and will bin it seconds after it lands (your trash sweeps the hotbar too). Remove '" .. id .. "' from the Auto Trash junk list or it's money down the drain."))
    end
end

-- Market NPC gate (probed live 2026-12-24): buys are refused away from the
-- NPC with "Go back to the Market NPC." - page calls work anywhere, prompt
-- firing does not unlock it; the gate is true distance at buy time.
local NPC_POS = Vector3.new(-51, 27.16, 0)
local BUY_RANGE = 25

local function nearNPC()
    local char = lp.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not hrp then return false, 0 end
    local d = (hrp.Position - NPC_POS).Magnitude
    return d <= BUY_RANGE, d
end

local function tagged()
    local t = tonumber(lp:GetAttribute("CombatUntil")) or 0
    return t > workspace:GetServerTimeNow()
end

local function eating()
    local char = lp.Character
    return (char and char:GetAttribute("Eating")) == true
end

local function tpNearNPC()
    local char = lp.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not hrp then return nil end
    local saved = hrp.CFrame
    getgenv().__LS_LAST_LOCAL_TP = os.clock()
    hrp.CFrame = CFrame.new(-46, 29.2, 0)
    task.wait(0.35)
    return saved
end

local function restoreCFrame(saved)
    if not saved then return end
    local hrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
    if hrp then hrp.CFrame = saved end
end

function Market.PageCall(q)
    if not MarketR then return nil end
    local done, res = invokeWithTimeout(function()
        return MarketR:InvokeServer("page", "cheap", q, 1, nil)
    end, 8)
    if not done then
        say("warn", "market page call timed out - skipping this tick")
        return nil
    end
    return res
end

local function itemOf(row)
    local it = row and row.item
    if type(it) ~= "table" then return "?", 1, false end
    local def = ItemsDefs and ItemsDefs[it.i]
    local nm = (def and def.name) or tostring(it.i)
    return nm, tonumber(it.n) or 1, (type(it.e) == "table" and next(it.e) ~= nil) or false
end

-- cheapest page for one rule -> first buyable row (list is cheapest-first)
local function candidateFor(rule, seenLids)
    local res = Market.PageCall(rule.q)
    if type(res) ~= "table" or not res.ok then
        if type(res) == "table" and res.slow then
            task.wait(math.clamp((tonumber(res.retryIn) or 0.4) * 1.5, 0.4, 2))
        end
        return nil
    end
    for _, row in ipairs(res.list or {}) do
        local p = tonumber(row.p)
        if p and row.mine ~= true and not seenLids[row.lid] and p <= rule.max then
            local nm, n, ench = itemOf(row)
            if not (Market.Config.SkipEnchanted and ench) and moneyNow() >= p then
                return row, p, nm, n
            end
        end
    end
    return nil
end

local function countBought(p, nm, n, row, rule, how)
    Market.Stats.bought = Market.Stats.bought + 1
    Market.Stats.spent = Market.Stats.spent + p
    Market.Stats.last = nm .. " x" .. n .. " $" .. tostring(p) .. " (from " .. tostring(row.sn) .. ")" .. how
    say("buy", Market.Stats.last .. " - rule: '" .. rule.q .. "' <= $" .. tostring(rule.max))
    local it = row.item
    if type(it) == "table" then
        warnJunkIfListed(it.i, "sniped " .. nm .. " $" .. tostring(p))
    end
end

local function buyRow(row, p, nm, n, rule)
    local before = moneyNow()
    local done, res = invokeWithTimeout(function()
        return MarketR:InvokeServer("buy", row.lid, p)
    end, 8)
    Market._lastBuy = os.clock()
    if not done then
        -- the invoke may still have landed server-side; reconcile with money
        task.wait(1.2)
        local dropped = before - moneyNow()
        if dropped >= p * 0.5 then
            countBought(p, nm, n, row, rule, " [timeout-reconciled]")
            say("warn", "buy reply timed out but money dropped by ~$" .. tostring(dropped) .. " - counted as bought")
            return true
        end
        Market.Stats.refused = Market.Stats.refused + 1
        say("warn", "buy timed out with no money movement - treated as refused (" .. nm .. " $" .. tostring(p) .. ")")
        return false
    end
    if type(res) == "table" and res.ok then
        countBought(p, nm, n, row, rule, "")
        return true
    end
    Market.Stats.refused = Market.Stats.refused + 1
    local msg = type(res) == "table" and tostring(res.msg or "?") or "?"
    if msg:lower():find("full") then
        Market._invFullUntil = os.clock() + 30
    end
    if os.clock() - Market._lastRefusedLog > 10 then
        Market._lastRefusedLog = os.clock()
        say("warn", "buy refused (" .. msg .. ") - " .. nm .. " $" .. tostring(p) .. " from " .. tostring(row.sn))
    end
    return false
end

----------------------------------------------------------------
-- Public API
----------------------------------------------------------------
function Market.AddRule(q, price)
    q = tostring(q or ""):match("^%s*(.-)%s*$") or ""
    price = tonumber(price)
    if q == "" then
        return false, "pick an item in the 'Item' dropdown first"
    end
    if #q > 24 then q = q:sub(1, 24) end
    if not price or price < 10 then
        return false, "max price must be a number >= 10 (the market's minimum price)"
    end
    -- one rule per item: re-picking the same item with a new price UPDATES
    -- it (matches the pick-item -> set-price mental model)
    for _, r in ipairs(Market.Rules) do
        if r.q:lower() == q:lower() then
            local was = r.max
            r.max = price
            r.key = ruleKey(r.q, price)
            saveRules()
            if was ~= price then
                say("info", "rule updated - '" .. r.q .. "' now <= $" .. tostring(price) .. " (was $" .. tostring(was) .. ")")
            end
            return true, "rule updated - '" .. r.q .. "' <= $" .. tostring(price)
        end
    end
    if #Market.Rules >= 12 then return false, "12 rules max (keeps every scan under ~5 s)" end
    table.insert(Market.Rules, { max = price, q = q, key = ruleKey(q, price) })
    saveRules()
    say("info", "rule armed - buy '" .. q .. "' whenever it is listed under $" .. tostring(price))
    warnJunkIfListed(idForName(q), "rule armed for '" .. q .. "'")
    task.spawn(function()
        local res = Market.PageCall(q)
        local total = type(res) == "table" and res.ok and tonumber(res.total) or nil
        if total == 0 then
            say("warn", "0 listings match '" .. q .. "' right now - nobody is selling it at the moment (the rule stays armed)")
        elseif total then
            say("info", "'" .. q .. "': " .. tostring(total) .. " listings on the market right now")
        end
    end)
    return true, "rule armed - '" .. q .. "' <= $" .. tostring(price)
end

function Market.RemoveRuleByName(q)
    q = tostring(q or ""):match("^%s*(.-)%s*$") or ""
    if q == "" then
        return false, "pick the item in the 'Item' dropdown first"
    end
    for i, r in ipairs(Market.Rules) do
        if r.q:lower() == q:lower() then
            table.remove(Market.Rules, i)
            saveRules()
            return true, "rule removed - '" .. r.q .. "' <= $" .. tostring(r.max)
        end
    end
    return false, "no rule for '" .. q .. "' (nothing to remove)"
end

function Market.RemoveRule(key)
    for i, r in ipairs(Market.Rules) do
        if r.key == key then
            table.remove(Market.Rules, i)
            saveRules()
            return true, "rule removed - '" .. r.q .. "' <= $" .. tostring(r.max)
        end
    end
    return false, "pick a rule in the dropdown first"
end

function Market.RuleValues()
    local out = {}
    for _, r in ipairs(Market.Rules) do
        out[r.key] = r.q .. "  <= $" .. tostring(r.max)
    end
    return out
end

function Market.RulesText()
    if #Market.Rules == 0 then return "(none - add one above)" end
    local lines = {}
    for i, r in ipairs(Market.Rules) do
        table.insert(lines, i .. ". " .. r.q .. "  <= $" .. tostring(r.max))
    end
    return table.concat(lines, "\n")
end

function Market.forceOff()
    if Market.enabled then
        Market.enabled = false
        say("info", "sniper force-stopped")
    end
    if Market._handle then
        pcall(function() Market._handle:Set(false) end)
    end
end

function Market.ScanOnce()
    if not MarketR then
        say("warn", "VLRemotes.Market not found - is this the right game?")
        return
    end
    if #Market.Rules == 0 then
        say("warn", "no rules - add one in the Market tab first")
        return
    end
    Market.Stats.scans = Market.Stats.scans + 1
    local seenLids = {}
    local t0 = os.clock()
    local bought = 0
    for _, rule in ipairs(Market.Rules) do
        if Market.STOP then return end
        local cap = tonumber(Market.Config.Cap) or 0
        if cap > 0 and Market.Stats.spent >= cap then
            say("warn", "SESSION SPEND CAP hit ($" .. tostring(Market.Stats.spent) .. " spent this session) - sniper force-stopped")
            Market.forceOff()
            return
        end
        if os.clock() < (Market._invFullUntil or 0) then
            if os.clock() - Market._lastRefusedLog > 10 then
                Market._lastRefusedLog = os.clock()
                say("warn", "bag is full - buys paused for " .. string.format("%.0f", Market._invFullUntil - os.clock())
                    .. " s (free a slot; Auto Trash can clear junk automatically)")
            end
            break
        end
        local row, p, nm, n = candidateFor(rule, seenLids)
        if row then
            seenLids[row.lid] = true
            local inRange, dist = nearNPC()
            if not inRange and not (Market.Config.AutoTP and not tagged() and not eating()) then
                Market.Stats.missed = Market.Stats.missed + 1
                if os.clock() - Market._lastMissedLog > 15 then
                    Market._lastMissedLog = os.clock()
                    say("warn", "deal under rule '" .. rule.q .. "': " .. nm .. " $" .. tostring(p) .. " - but you are "
                        .. string.format("%.0f", dist) .. " studs from the Market NPC (-51, 0). Walk over, or turn on 'TP to Market NPC'.")
                end
            else
                local saved = nil
                if not inRange then
                    saved = tpNearNPC()
                    if not saved then
                        say("warn", "AutoTP failed - no character")
                    end
                end
                if inRange or saved then
                    local since = os.clock() - Market._lastBuy
                    if since < 1.05 then task.wait(1.05 - since) end
                    if Market.STOP then
                        restoreCFrame(saved)
                        return
                    end
                    if buyRow(row, p, nm, n, rule) then bought = bought + 1 end
                    if saved then
                        task.wait(0.25)
                        restoreCFrame(saved)
                    end
                    if bought >= 3 then break end
                end
            end
        end
        task.wait(0.4)
    end
    Market.Stats.lastScan = string.format("%.1fs", os.clock() - t0) .. (bought > 0 and (" - " .. bought .. " bought") or "")
end

----------------------------------------------------------------
-- Main loop
----------------------------------------------------------------
task.spawn(function()
    while not Market.STOP do
        if not Market.Enabled() then
            task.wait(0.5)
        elseif #Market.Rules == 0 then
            if not Market._noRulesWarned then
                Market._noRulesWarned = true
                say("warn", "sniper is ON but has no rules - add one in the Market tab")
            end
            task.wait(2)
        else
            Market._noRulesWarned = nil
            local okScan, err = pcall(Market.ScanOnce)
            if not okScan then say("warn", "scan error: " .. tostring(err)) end
            local interval = math.max(3, tonumber(Market.Config.ScanEvery) or 10)
            local deadline = os.clock() + interval
            while not Market.STOP and Market.Enabled() and os.clock() < deadline do
                task.wait(0.25)
            end
        end
    end
end)

if getgenv().__LS_MARKET_LOADED ~= true then
    getgenv().__LS_MARKET_LOADED = true
end
getgenv().__LS_MARKET = Market
getgenv().__LS_MARKET_DESTROY = function()
    Market.STOP = true
    Market.enabled = false
end

loadRules()

----------------------------------------------------------------
-- Market tab UI (spliced inside marketMain(), after the engine body)
-- Flow (user spec): pick the item -> type the price -> it buys that item
-- whenever it lists under that price. Everything technical lives in the
-- Advanced section below with safe defaults.
----------------------------------------------------------------
Market.Enabled = function() return active("SniperEnable") end
Market.OnEvent = function(kind, text)
    text = tostring(text)
    if kind == "warn" then
        log:Warn("Market: " .. text)
    elseif kind == "buy" then
        log:Success("Market: SNIPED " .. text)
    else
        log:Info("Market: " .. text)
    end
end

local secSnipe = TabEconomy:AddSection("Market Sniper")
local sniperHandle
sniperHandle = secSnipe:AddToggle("SniperEnable", {
    Text = "MARKET SNIPER",
    Default = false,
    Tooltip = "Watches the market for every rule you add below and instantly buys any listing under that item's price. Add a rule: pick the item, type the price, click 'Add snipe rule'. Buys only work near the Market NPC (west spawn) unless 'TP to Market NPC' is on (Advanced). Spends REAL money - rules are saved to a file and stay armed after rejoin, so remove what you no longer want.",
    Callback = function(v)
        Market.enabled = v and true or false
        if log then log:Info("Market Sniper " .. (v and "ON" or "OFF")) end
    end,
})
Market._handle = sniperHandle

-- every item in the game, searchable; items the market refuses to list
-- (BlockedItems / noMarket) are dimmed - they can never appear as a deal
local itemValues, itemDisabled = {}, {}
do
    local MarketCfg
    pcall(function() MarketCfg = require(VL.Config.Market) end)
    for id, def in pairs(ItemsDefs) do
        if type(def) == "table" and type(def.name) == "string" and def.name ~= "" then
            itemValues[#itemValues + 1] = def.name
            if def.noMarket == true or (MarketCfg and MarketCfg.BlockedItems and MarketCfg.BlockedItems[id] == true) then
                itemDisabled[def.name] = true
            end
        end
    end
    table.sort(itemValues)
    if #itemValues == 0 then
        say("warn", "item list failed to load - the sniper can't add rules this session")
    end
end

local priceHandle
local rulesP

secSnipe:AddDropdown("SniperItemSel", {
    Text = "Item",
    Searchable = true,
    Values = itemValues,
    Disabled = itemDisabled,
    AllowEmptySelection = true,
    Tooltip = "Pick the item you want to snipe (type to search). The price box appears once you pick one.",
    Callback = function(sel)
        if priceHandle then
            pcall(function() priceHandle:SetVisible(sel ~= nil and sel ~= "") end)
        end
    end,
})

priceHandle = secSnipe:AddInput("SniperMaxPrice", {
    Text = "Buy if under ($)",
    Placeholder = "e.g. 500",
    Default = "",
})
pcall(function() priceHandle:SetVisible((EZ.Flags.SniperItemSel or "") ~= "") end)

secSnipe:AddButton({
    Text = "Add snipe rule",
    Tooltip = "Arms: buy the selected item whenever it is listed under your price. Picking the same item again with a new price UPDATES the rule. The log tells you how many of that item are on the market right now.",
    Callback = function()
        local item = tostring(EZ.Flags.SniperItemSel or "")
        local price = tonumber(EZ.Flags.SniperMaxPrice)
        task.spawn(function()
            local ok, msg = Market.AddRule(item, price)
            pcall(function() rulesP:Set(Market.RulesText()) end)
            if not ok and log then log:Warn("Market: " .. msg) end
        end)
    end,
})

secSnipe:AddButton({
    Text = "Remove this item's rule",
    Tooltip = "Pick the item in the dropdown above, then click this to stop sniping it. Rules stay armed after rejoin (they are saved to a file), so remove the ones you no longer want.",
    Callback = function()
        local item = tostring(EZ.Flags.SniperItemSel or "")
        task.spawn(function()
            local ok, msg = Market.RemoveRuleByName(item)
            pcall(function() rulesP:Set(Market.RulesText()) end)
            if not ok and log then log:Warn("Market: " .. msg) end
        end)
    end,
})

rulesP = secSnipe:AddParagraph({ Title = "Your snipe rules", Content = Market.RulesText() })

local marketP = secSnipe:AddParagraph({ Title = "Session", Content = "-" })

----------------------------------------------------------------
-- Advanced (defaults are fine) - the knobs, out of the main flow
----------------------------------------------------------------
local secAdv = TabEconomy:AddSection("Advanced (defaults are fine)")

secAdv:AddToggle("SniperSkipEnchanted", {
    Text = "Skip enchanted listings",
    Default = false,
    Tooltip = "ON = only buy listings without enchants. OFF (default) = buy anything under the price, enchanted or not (enchanted gear resells for more).",
})

secAdv:AddToggle("SniperTP", {
    Text = "TP to Market NPC to buy deals",
    Default = false,
    Tooltip = "Buys only work near the Market NPC (west side of spawn, by the CashShop). OFF = deals found while you are away are logged as 'missed' and you walk over yourself. ON = the script hops to the NPC, buys, and hops straight back to your exact spot (skipped while combat-tagged - the safe-zone eject would eat the hop - and while eating).",
})

secAdv:AddSlider("SniperScanEvery", {
    Text = "Scan interval",
    Min = 3, Max = 60, Increment = 1, Suffix = "s",
    Default = 10,
    Tooltip = "Seconds between scans of your rules. Lower = faster reactions but more server search traffic (the game allows ~3 searches/s).",
})

secAdv:AddSlider("SniperCap", {
    Text = "Session spend cap",
    Min = 0, Max = 10000, Increment = 50, Prefix = "$",
    Default = 1000,
    Tooltip = "Total the sniper may spend this session before it force-stops itself. 0 = no cap (not recommended - every buy is irreversible).",
})

secAdv:AddButton({
    Text = "Scan once now",
    Tooltip = "Runs one scan immediately (exactly one automatic tick) - handy to test a rule without waiting.",
    Callback = function()
        task.spawn(function()
            local ok, err = pcall(Market.ScanOnce)
            if not ok and log then log:Warn("Market: scan error: " .. tostring(err)) end
        end)
    end,
})

-- engine reads Config; this loop keeps Config in step with the persisted
-- flags (covers autoload too) and refreshes the live session readout.
task.spawn(function()
    while RUNNING do
        Market.Config.ScanEvery = tonumber(EZ.Flags.SniperScanEvery) or Market.Config.ScanEvery
        Market.Config.Cap = tonumber(EZ.Flags.SniperCap) or Market.Config.Cap
        Market.Config.SkipEnchanted = EZ.Flags.SniperSkipEnchanted == true
        Market.Config.AutoTP = EZ.Flags.SniperTP == true
        local cap = tonumber(Market.Config.Cap) or 0
        local money = tonumber(lp:GetAttribute("Money")) or 0
        local capTxt = cap > 0 and ("$" .. tostring(cap) .. " (left $" .. tostring(math.max(0, cap - Market.Stats.spent)) .. ")") or "off"
        pcall(function()
            marketP:Set(string.format(
                "money $%s | spent $%s (%d bought, %d refused, %d missed) | cap %s | scans %d\nlast: %s\nlast scan: %s",
                tostring(money), tostring(Market.Stats.spent), Market.Stats.bought, Market.Stats.refused, Market.Stats.missed,
                capTxt, Market.Stats.scans, Market.Stats.last, Market.Stats.lastScan))
        end)
        task.wait(1)
    end
end)

return Market
end
marketMain()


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
local drillHandle
fastHandle = secMine:AddToggle("MineAura", {
    Text = "Mine Aura (auto-mines every mine block in range)",
    Default = false,
    Tooltip = "While on, every mineable block within the radius breaks instantly: BlockBreakStart + BlockBreakFinish fired back-to-back, which the server accepts without re-checking the hold time (verified live) — 0.4-0.75 s of mining per block becomes instant. Cells beyond ~5 blocks are denied for reach, so walk around the pocket for full coverage. Rank Mine pockets are skipped unless you own a rank or an active Rank Mine Pass.",
    Callback = function(v)
        if log then log:Info("Mine Aura " .. (v and "ON" or "OFF")) end
    end,
})
secMine:AddToggle("AutoTool", {
    Text = "AutoTool (best pickaxe on break)",
    Default = true,
    Tooltip = "Before each sweep the aura swaps to the hotbar item that mines the target block fastest (read from the server's own mining rule). Only swaps when the selected slot mines worse.",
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
        if #list > 0 then pcall(autoToolSwap, list[1].part.Name) end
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

----------------------------------------------------------------
-- DRILL (nuker / fast-mine): break one block by hand and the whole
-- neighborhood comes out with it - works on ANY placed block, including
-- the PVP zone. The [BACK] relaunch replaced the flat block grid with a
-- chunked world: mineable blocks now live as VARIABLE-SIZE parts
-- (9x12x24 slabs etc.) under VL_World.WypelnienieTerenu / StrefaPvP /
-- Placed / Deep - one part = one break. Trigger chain: BlockBreakStart
-- .FireServer is hooked (the same detection-resistant oth.hook as the
-- attack protection) to capture the part the user starts breaking
-- (resolved from the claimed cell by a bounds-contain test); when that
-- part is removed, the drill fires Start+Finish for every TOUCHING part
-- (box adjacency). The server never re-checks hold time at Finish
-- (verified live) and our own + the mine aura's fires are excluded via
-- the Pending seq bookkeeping, so there is no chain reaction. Denies
-- (reach / token bucket) pause the drill.
----------------------------------------------------------------
-- THE DRILL (nuker / fast-mine, rebuilt for the [BACK] chunked world):
-- mineable blocks are VARIABLE-SIZE parts (3x3x3 cells up to 9x12x24 slabs)
-- under VL_World.WypelnienieTerenu / StrefaPvP / Placed / Deep, and keep-style
-- terrain parts are NEVER removed on break - so the trigger is the user's
-- own BlockBreakStart: the moment they start mining a cell, the drill fires
-- Start+Finish for every breakable part overlapping the 3x3x3 cell cube
-- around it (minus the claimed cell - their own swing finishes that one).
-- Each part is claimed by its NEAREST-SURFACE cell (a slab's center cell can
-- sit out of reach and get silently denied - verified live). Fires are
-- paced 0.04 s; denies (reach / token bucket) pause the drill 0.3 s. Our
-- own + the mine aura's fires are excluded via the Pending seq bookkeeping.
local Drill = {
    Stats = { drilled = 0, denied = 0, last = "-", lastError = "" },
    _queuedCell = nil,
    _firing = false,
    _denyUntil = 0,
    _namecallInstalled = false,
}
local DrillBlocks
pcall(function() DrillBlocks = require(VL.Config.Blocks) end)

local function drillTypeOk(part)
    if not DrillBlocks then return true end
    local def = DrillBlocks.Types[part.Name] or DrillBlocks.Types[part.Name:lower()]
    if not def then return true end
    if def.unbreakable or def.fixedTicks ~= nil then return false end
    return def.hardness ~= nil
end

local function drillBlocks()
    local VLW = workspace:FindFirstChild("VL_World")
    if not VLW then return {} end
    return VLW:GetDescendants()
end

local function drillCell(cell)
    -- the claimed cell expanded by one cell in every direction, as an AABB
    local lo = Vector3.new(ORIGIN_X + (cell.x - 0.5) * BLOCK, (cell.y - 0.5) * BLOCK, ORIGIN_Z + (cell.z - 0.5) * BLOCK)
    local hi = Vector3.new(ORIGIN_X + (cell.x + 1.5) * BLOCK, (cell.y + 1.5) * BLOCK, ORIGIN_Z + (cell.z + 1.5) * BLOCK)
    local char = lp.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    local list = {}
    for _, p in ipairs(drillBlocks()) do
        if p:IsA("BasePart") and p.Parent and drillTypeOk(p) then
            local overlap =
                p.Position.X + p.Size.X / 2 >= lo.X and p.Position.X - p.Size.X / 2 <= hi.X
                and p.Position.Y + p.Size.Y / 2 >= lo.Y and p.Position.Y - p.Size.Y / 2 <= hi.Y
                and p.Position.Z + p.Size.Z / 2 >= lo.Z and p.Position.Z - p.Size.Z / 2 <= hi.Z
            if overlap then
                local claim = p.Position
                if hrp then
                    claim = Vector3.new(
                        math.clamp(hrp.Position.X, p.Position.X - p.Size.X / 2, p.Position.X + p.Size.X / 2),
                        math.clamp(hrp.Position.Y, p.Position.Y - p.Size.Y / 2, p.Position.Y + p.Size.Y / 2),
                        math.clamp(hrp.Position.Z, p.Position.Z - p.Size.Z / 2, p.Position.Z + p.Size.Z / 2))
                end
                local cx, cy, cz = toCell(claim)
                local wx = ORIGIN_X + (cx + 0.5) * BLOCK
                local wy = (cy + 0.5) * BLOCK
                local wz = ORIGIN_Z + (cz + 0.5) * BLOCK
                local distBlocks = (Vector3.new(wx, wy, wz) - hrp.Position).Magnitude / BLOCK
                if distBlocks <= radiusBlocks + 1.5 then
                    list[#list + 1] = { p = p, x = cx, y = cy, z = cz, d = distBlocks }
                end
            end
        end
    end
    if #list == 0 then return 0 end
    table.sort(list, function(a, b) return a.d < b.d end)
    while #list > 30 do table.remove(list) end
    local fired = 0
    for _, t in ipairs(list) do
        while os.clock() < Drill._denyUntil do
            task.wait(0.05)
        end
        if not active("DrillEnable") then break end
        if t.x == cell.x and t.y == cell.y and t.z == cell.z then
            -- their own swing finishes the claimed cell
        else
            fireBreak({ part = t.p, x = t.x, y = t.y, z = t.z, key = cellKey(t.x, t.y, t.z) })
            Drill.Stats.drilled = Drill.Stats.drilled + 1
            fired = fired + 1
            task.wait(0.04)
        end
    end
    Drill.Stats.last = string.format("%d parts", fired)
    return fired
end

local function tryDrill(cell)
    if not active("DrillEnable") then return end
    if Drill._firing then
        Drill._queuedCell = cell -- their next block drills after this burst
        return
    end
    Drill._firing = true
    task.spawn(function()
        local n = drillCell(cell)
        if n > 0 and log then pcall(function() log:Info("Drill: " .. n .. " blocks") end) end
        local qc = Drill._queuedCell
        Drill._queuedCell = nil
        if qc then
            n = n + drillCell(qc)
        end
        Drill._firing = false
    end)
end

-- capture: EVERY BlockBreakStart FireServer through the __namecall hook
-- (intercepts the game's own Build-module calls; the oth.hook closure path
-- verified NOT to intercept them - a manual-style break captured nothing
-- while the part was destroyed)
if BreakStart and hookmetamethod and newcclosure and getnamecallmethod then
    pcall(function()
        local oldNamecall
        oldNamecall = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
            local method = getnamecallmethod()
            if method == "FireServer" and self == BreakStart and not Drill._firing then
                local x, y, z, face, seq = ...
                if type(x) == "number" and (seq == nil or Pending[seq] == nil) then
                    local cell = {
                        x = math.floor(tonumber(x) or 0),
                        y = math.floor(tonumber(y) or 0),
                        z = math.floor(tonumber(z) or 0),
                    }
                    Drill._lastSeq = tonumber(seq)
                    Drill._lastFace = tonumber(face)
                    Drill._userCell = cell
                    Drill._userAt = os.clock()
                    Drill._log = Drill._log or {}
                    Drill._log[#Drill._log + 1] = string.format("NC seq=%s face=%s cell=%d,%d,%d", tostring(seq), tostring(face), cell.x, cell.y, cell.z)
                    if #Drill._log > 8 then table.remove(Drill._log, 1) end -- ring cap
                    tryDrill(cell)
                end
            end
            return oldNamecall(self, ...)
        end))
        Drill._namecallInstalled = true
    end)
end
if BlockDeny then
    track(BlockDeny.OnClientEvent:Connect(function(x, y, z, reason, seq)
        if Pending[seq] then
            Drill._denyUntil = os.clock() + 0.3
            Drill.Stats.denied = Drill.Stats.denied + 1
        end
    end))
end
drillHandle = secMine:AddToggle("DrillEnable", {
    Text = "Drill (your breaks take the whole 3x3 with them)",
    Default = false,
    Tooltip = "Nuker / fast-mine: break one block by hand and every block around it breaks instantly with it - Start+Finish pairs the server accepts without re-checking the hold time. Works on ANY placed block including the PVP zone (your builds, walls, the mine). Size below picks the cube (26 blocks) or the face plane (8). Denies (reach / server pacing) pause the drill automatically. The server is the referee: refused cells would show as denies.",
    Callback = function(v)
        if log then log:Info("Drill " .. (v and "ON" or "OFF")) end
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

-- Auto Trash event feed -> the activity log. The engine dedupes its idle
-- gates itself (a repeated warn only logs on state change), so no extra
-- filtering is needed here beyond the noise gate below.
local TrashNote, TrashNoteAt = "-", 0
Trash.OnEvent = function(kind, text)
    text = tostring(text)
    if kind == "warn" then
        TrashNote, TrashNoteAt = text, os.clock()
        if text ~= "nothing in the bag matches the junk list" then
            log:Warn("Trash: " .. text)
        end
    elseif text ~= "nothing in the bag matches the junk list" then
        log:Info("Trash: " .. text)
    end
end

-- Guard: auto-eat parks the off-hand shield in a bag slot (10-36) for the
-- length of every bite, and a trash sweep scanning the bag would BinQuick
-- it — three shields were lost exactly this way before this guard. Skip
-- sweeps while an eat swap is out or an eat cycle is running; the swap
-- restores within ~2 s and the loop retries on the next scan.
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
secAura:AddToggle("AuraTargetTag", {
    Text = "Target name under crosshair",
    Default = true,
    Tooltip = "Shows the name of whoever the Kill Aura is currently swinging at, right under the in-game crosshair. Nothing shows while the aura has no target in reach.",
})
secAura:AddToggle("AuraHoldFoodPause", {
    Text = "Pause aura while I hold food",
    Default = true,
    Tooltip = "Aura swings kill an eat in progress (the server cancels your bite when a swing lands), so while you are HOLDING an edible item in your hand the aura stands down completely - switch back to a weapon and it resumes instantly. The auto-eat engine's own off-hand bites are not affected by this (they keep the weapon in the main hand).",
})

-- Target name tag (2026-12-24, user request): a tiny centered label that
-- mirrors Aura.current - the aura's own pick state. Only real targets are
-- shown (they carry a numeric distance; status strings like "safe zone -
-- swing refused there" have d = nil and stay off the crosshair). ASCII
-- only (executor fonts drop emoji). Wrapped in a function: the chunk is
-- at the 200-local cap.
local function auraTagMain()
    local gui = Instance.new("ScreenGui")
    gui.Name = "LS_AuraTag"
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.DisplayOrder = 1000
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    local parent = lp:FindFirstChildOfClass("PlayerGui")
    if not parent then
        pcall(function() parent = gethui() end)
    end
    -- a crashed previous load never runs its teardown - clear its leftover
    -- tag gui here (the ESP tab's own orphan sweep must NOT touch this one:
    -- it runs later in the same load and would kill the fresh tag)
    for _, root in ipairs({ lp:FindFirstChildOfClass("PlayerGui"), gethui() }) do
        if root then
            for _, g in ipairs(root:GetChildren()) do
                if g.Name == "LS_AuraTag" then pcall(function() g:Destroy() end) end
            end
        end
    end
    gui.Parent = parent

    local tag = Instance.new("TextLabel")
    tag.AnchorPoint = Vector2.new(0.5, 0)
    tag.Position = UDim2.new(0.5, 0, 0.5, 22)
    tag.Size = UDim2.new(0, 340, 0, 18)
    tag.BackgroundTransparency = 1
    tag.Font = Enum.Font.GothamBold
    tag.TextSize = 14
    tag.TextColor3 = Color3.fromRGB(255, 255, 255)
    tag.TextStrokeTransparency = 0.35
    tag.TextXAlignment = Enum.TextXAlignment.Center
    tag.Text = ""
    tag.Visible = false
    tag.Parent = gui

    task.spawn(function()
        while RUNNING do
            local show = false
            if EZ.Flags.AuraHoldFoodPause ~= false and Aura.foodPaused then
                -- the hold-food pause is active: say so instead of vanishing
                tag.Text = "holding food - aura paused"
                tag.TextColor3 = Color3.fromRGB(170, 170, 170)
                show = true
            elseif EZ.Flags.AuraTargetTag == true and Aura.current and type(Aura.current.d) == "number" then
                local txt = tostring(Aura.current.name or "")
                if txt ~= "" then
                    tag.Text = txt
                    tag.TextColor3 = Color3.fromRGB(255, 255, 255)
                    show = true
                end
            end
            if tag.Visible ~= show then tag.Visible = show end
            task.wait(0.1)
        end
        pcall(function() gui:Destroy() end)
    end)
end
auraTagMain()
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

-- LIVE WHITELIST LIST (user request 2026-12-25): the dropdown's values were
-- a load-time snapshot - players who joined later never appeared, players
-- who left lingered, and offline whitelisted names sat invisible in the
-- config. Rebuild the value list on every join/leave: online players PLUS
-- every whitelisted name (so protected offline names stay visible and
-- untickable). The aura itself always read the flag live - only the picker
-- was stale.
Aura.refreshWhitelist = function()
    if not whitelistHandle then return end
    local vals, seen = {}, {}
    for _, v in ipairs(Players:GetPlayers()) do
        if v ~= lp and not seen[v.Name] then
            seen[v.Name] = true
            table.insert(vals, v.Name)
        end
    end
    local wl = EZ.Flags.AuraWhitelist
    if type(wl) == "table" then
        for name in pairs(wl) do
            if type(name) == "string" and name ~= "" and not seen[name] then
                seen[name] = true
                table.insert(vals, name)
            end
        end
    end
    table.sort(vals)
    pcall(function() whitelistHandle:Refresh(vals) end)
    -- Refresh's selection behavior is not documented - re-apply the saved
    -- map silently so nobody's whitelist clears on a refresh
    local wl2 = EZ.Flags.AuraWhitelist
    if type(wl2) == "table" and next(wl2) then
        pcall(function() whitelistHandle:Set(wl2, true) end)
    end
end
track(Players.PlayerAdded:Connect(function()
    task.defer(Aura.refreshWhitelist)
end))
track(Players.PlayerRemoving:Connect(function()
    task.defer(Aura.refreshWhitelist)
end))
task.defer(Aura.refreshWhitelist) -- merge offline whitelisted names into the initial list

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
secAuraTune:AddSlider("AuraMaxAngle", {
    Text = "Aura max angle",
    Min = 10, Max = 180, Default = 90, Increment = 5, Suffix = "°",
    Tooltip = "The aura only swings at targets within this angle of your crosshair (180 = all around you). Lower = far less detectable: swinging at someone standing behind you is the #1 bot tell. 90 = front hemisphere only.",
})
secAuraTune:AddToggle("AuraLog", {
    Text = "Log every aura swing",
    Default = false,
    Tooltip = "Off by default — one line per swing floods the log at combat pace. Rejections are always logged.",
})
local secAuraStatus = TabCombat:AddSection("Status")
local auraTargetP = secAuraStatus:AddParagraph({ Title = "Current Target", Content = "-" })
local auraStatsP = secAuraStatus:AddParagraph({ Title = "Combat Session", Content = "-" })
Aura.cadenceP = secAuraStatus:AddParagraph({ Title = "Aura Cadence", Content = "-" })
local secAim = TabCombat:AddSection("Manual Aim")
secAim:AddToggle("TriggerBot", {
    Text = "TriggerBot (swing on aim)",
    Default = false,
    Tooltip = "Fires your swing the moment your crosshair rests on a valid target in reach. Your aim does the targeting — only the click is automated, which reads as human. Kill Aura must be OFF (mutual exclusion).",
})
secAim:AddToggle("AimAssist", {
    Text = "AimAssist (soft aim while attacking)",
    Default = false,
    Tooltip = "While you hold left click, the camera is gently coaxed toward the nearest valid target inside the max-angle cone. Legit-tier: never snaps, never targets outside your view. Works with or without the aura.",
})
secAim:AddSlider("AimAssistStrength", {
    Text = "AimAssist strength",
    Min = 1, Max = 50, Default = 10, Increment = 1, Suffix = " pull",
    Tooltip = "How hard the camera pulls toward the target while attacking (higher = stronger pull). 10-15 reads as legit; above ~25 gets snappy.",
})
secAim:AddSlider("AimAssistRange", {
    Text = "AimAssist range",
    Min = 4, Max = 15, Default = 8.5, Increment = 0.5, Suffix = " studs",
    Tooltip = "How far the assist looks for a target to coax toward. Independent of the aura's range — aiming at someone 12 studs away is fine, the assist only steers, it never swings.",
})
local secVelocity = TabCombat:AddSection("Velocity")
local JumpReset = { lastHitAt = 0, lastInterval = 0, lastAttacker = nil }
track(RunService.Heartbeat:Connect(function()
    -- JUMP RESET: when the last attacker is in reach and their next hit is
    -- due (the measured cadence), fire the jump — if the server reduces
    -- knockback on airborne victims this halves the KB taken.
    if EZ.Flags.JumpReset == false then return end
    local jr = JumpReset
    if not (jr.lastAttacker and jr.lastAttacker.Parent and jr.lastInterval and jr.lastInterval > 0.4) then return end
    local now = os.clock()
    local since = now - jr.lastHitAt
    if since < jr.lastInterval * 0.85 or since > jr.lastInterval * 1.3 then return end
    if math.random(1, 100) > math.clamp(tonumber(EZ.Flags.JumpResetChance) or 50, 0, 100) then return end
    local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
    local theirHrp = jr.lastAttacker:FindFirstChild("HumanoidRootPart")
    if not (myHrp and theirHrp) then return end
    if (theirHrp.Position - myHrp.Position).Magnitude > 12 then return end
    local hum = lp.Character and lp.Character:FindFirstChildOfClass("Humanoid")
    if hum and hum.Health > 0 then
        Movement.jumpHeld = true
        task.delay(0.25, function() Movement.jumpHeld = false end)
    end
end))
secVelocity:AddToggle("Velocity", {
    Text = "Velocity (reduce knockback taken)",
    Default = false,
    Tooltip = "Scales down the knockback impulse the server applies to you when hit — the client owns this character's physics and the server accepts the resulting positions. Horizontal and Vertical sliders set how much knockback you KEEP (100 = normal, 0 = no knockback).",
})
secVelocity:AddSlider("VelocityHorizontal", {
    Text = "Horizontal keep",
    Min = 0, Max = 100, Default = 60, Increment = 5, Suffix = "%",
    Tooltip = "How much of the X/Z knockback you keep when hit.",
})
secVelocity:AddSlider("VelocityVertical", {
    Text = "Vertical keep",
    Min = 0, Max = 100, Default = 100, Increment = 5, Suffix = "%",
    Tooltip = "How much of the Y knockback you keep (reducing it kills the pop-up on hits).",
})
secVelocity:AddToggle("WTap", {
    Text = "WTap (sprint-claim knockback)",
    Default = false,
    Tooltip = "For a % of swings the payload claims SPRINTING instead of the crit claim (a sprint hit can't crit). In Minecraft the sprint hit adds knockback — here it only does anything if the server scales KB by the sprint claim. UNVERIFIED — the swing also loses its crit, so test before committing.",
})
secVelocity:AddSlider("WTapChance", {
    Text = "WTap chance",
    Min = 0, Max = 100, Default = 25, Increment = 5, Suffix = "%",
    Tooltip = "How many swings use the sprint claim instead of the crit claim.",
})
secVelocity:AddToggle("JumpReset", {
    Text = "JumpReset (jump before being hit)",
    Default = false,
    Tooltip = "Jumps right before the enemy's next hit lands — if the server reduces knockback on airborne victims, this halves the KB taken. Tracks the last attacker's hit cadence from the Hurt history and jumps just before the next expected hit. UNVERIFIED.",
})
secVelocity:AddSlider("JumpResetChance", {
    Text = "JumpReset chance",
    Min = 0, Max = 100, Default = 50, Increment = 5, Suffix = "%",
    Tooltip = "The chance the jump fires when a hit is expected.",
})

----------------------------------------------------------------
-- SURVIVAL tab section (auto eat) — lives in Combat with the auras
----------------------------------------------------------------
local secEat = TabSurvival:AddSection("Auto Eat")
local autoEatHandle
autoEatHandle = secEat:AddToggle("AutoEat", {
    Text = "Auto Eat (eats from the off-hand — sword stays equipped)",
    Default = false,
    Tooltip = "When food drops below the threshold, eats from the off-hand slot so your sword never leaves your main hand. If the off-hand holds your shield, one stack of food is swapped in for the bite and the shield goes straight back — expect ~2 s without the shield per bite. NEVER touches golden apples (they are alwaysEdible, so the server would eat them even when you are full). Eats are refused by the server at full hunger and while combat-tagged, so the loop waits for a calm window and pauses the shield-swap the moment you get tagged.",
    Callback = function(v)
        if log then log:Info("Auto Eat " .. (v and "ON" or "OFF")) end
    end,
})
secEat:AddSlider("EatThreshold", {
    Text = "Eat when food at or below",
    Min = 6, Max = 19, Default = 17, Increment = 1,
    Tooltip = "Eats the moment food reaches this value or lower — 19 keeps hunger at 19+ forever, 17 sits just under the regen floor (18+ regenerates hearts). The old build ate one point late (< instead of <=); fixed.",
})
secEat:AddToggle("AuraWhileEating", {
    Text = "Keep swinging while eating",
    Default = true,
    Tooltip = "Your rule: pressure always - the Kill Aura never stops for bites. The eat engine now survives mid-bite interference on its own: your right-clicks are swallowed while the bite runs (the old killer: the game started a competing eat on the swapped-in food and your release cancelled it), and if anything still kills the session mid-bite the engine restarts it (up to 2x) so the bite completes. If the server ever starts rejecting swings mid-eat, 3 rejects stand the aura down for that bite only.",
})
secEat:AddToggle("EatCombat", {
    Text = "Eat while in combat (self-calibrating)",
    Default = true,
    Tooltip = "Whether the server accepts bites while combat-tagged was unverified, so the old build only ate in calm windows — while PVPing you are tagged almost always, which looked like 'only eats sometimes'. On: it eats during fights and remembers the server's answer — the first refused bite stops mid-fight attempts until reload. Off: calm windows only.",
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

local secSurvival = TabSurvival:AddSection("Survival")
secSurvival:AddToggle("AutoRepairAll", {
    Text = "Auto Repair All the moment combat ends",
    Default = true,
    Tooltip = "Fires the pause menu's free 'Repair All' the instant your combat tag expires (within ~0.5 s), so every fight ends with full durability on your sword, armor and bow. VERIFIED FREE with your rank (money unchanged, full set repaired). The server refuses repairs while tagged, so 'repair during combat' is impossible - the tag expiring IS the earliest the game allows. Also fires once on load if you are untagged.",
})
secSurvival:AddToggle("AutoArmor", {
    Text = "AutoArmor (equip upgrades)",
    Default = true,
    Tooltip = "Automatically equips any BETTER armor piece you pick up — tier rank first, then durability, then enchants. The replaced piece moves back to your bag, so nothing is lost.",
})
secSurvival:AddToggle("ArmorSwap", {
    Text = "Auto Armor Swap (never die to broken armor)",
    Default = true,
    Tooltip = "YOUR FIX for dying while kept in combat: the server refuses repairs mid-fight but ACCEPTS armor swaps (verified live). The moment a worn piece drops below the threshold, it swaps for the best same-kind spare in your bag - instant, free, works mid-fight. Carry spare armor pieces and your armor can never break during a fight. The combat-end repair restores the spares for free afterwards.",
})
secSurvival:AddSlider("ArmorSwapPct", {
    Text = "Swap armor at",
    Min = 5, Max = 50, Default = 20, Increment = 5, Suffix = "%",
    Tooltip = "Worn pieces below this durability % get swapped for a better bag spare. 20% = a couple of hits of safety margin.",
})

----------------------------------------------------------------
-- BOW AURA controls
----------------------------------------------------------------
local secBow = TabCombat:AddSection("Bow Aura")
secBow:AddToggle("Trajectories", {
    Text = "Trajectories (arrow arc preview)",
    Default = true,
    Tooltip = "While you draw a bow, renders the predicted arrow arc — the server's own arrow physics (speed per power, gravity) simulated ahead. Works for manual bowing and the Bow Aura both.",
})
secBow:AddToggle("BowAura", {
    Text = "Bow Aura (auto full-draw at the nearest enemy — no aiming)",
    Default = false,
    Tooltip = "HOLD A BOW in your selected slot and this draws/releases it automatically: full server-timed 1.0 s draw, then a claimed direction straight at the nearest legal enemy with gravity compensation and movement lead — your camera never has to face them. MAIN-HAND by design: the off-hand stays free for buff items (lollipop = strength). The Kill Aura stands down while the bow draws. ~3.5 damage per arrow — pair with the No eat slowdown override (it also covers the bow draw slow). Friends and safe-zone players are never targeted.",
    Callback = function(v)
        if log then log:Info("Bow Aura " .. (v and "ON" or "OFF")) end
    end,
})
secBow:AddSlider("BowRange", {
    Text = "Bow range",
    Min = 15, Max = 300, Default = 120, Increment = 5, Suffix = " studs",
    Tooltip = "Only fires at enemies within this range (and beyond 8 — point blank belongs to the Kill Aura). Long shots arc hard: the drop compensation scales with distance.",
})
secBow:AddSlider("BowLead", {
    Text = "Movement lead",
    Min = 0, Max = 2, Default = 1, Increment = 0.05, Suffix = "x",
    Tooltip = "How much of the target's velocity to lead by (the arrow takes time to fly). 1 = full physics lead. Lower if enemies juke; raise it on runners.",
})
secBow:AddToggle("BowLog", {
    Text = "Log every bow release",
    Default = false,
})
local bowP = secBow:AddParagraph({ Title = "Bow Aura", Content = "-" })

----------------------------------------------------------------
-- TRASH tab (auto trash)
----------------------------------------------------------------
local secTrash = TabEconomy:AddSection("Auto Trash")
local trashHandle
trashHandle = secTrash:AddToggle("TrashEnable", {
    Text = "Auto trash junk",
    Default = false,
    Tooltip = "Every few seconds the bag is scanned and EVERYTHING you ticked in the junk list below is deleted through the game's own trash-bin session: permanently, nothing on the ground, no window ever appears. Runs only while you are NOT combat-tagged (the server refuses the bin during a fight); the moment the tag clears, your list is flushed within one scan. Hotbar is protected unless you tick the option below; armor and off-hand are never touched.",
    Callback = function(v)
        -- reentrancy guard: EZ's toggle Set() always fires this callback,
        -- including programmatic sets from the engine's own UI sync
        if Trash._syncingUI then return end
        Trash.SetEnabled(v)
    end,
})
secTrash:AddButton({
    Text = "Trash once now",
    Tooltip = "One pass right now (same safety gates).",
    Callback = function()
        local ok, msg = Trash.SweepOnce()
        if log then
            if ok then log:Info("Trash: " .. msg) else log:Warn("Trash: " .. msg) end
        end
    end,
})
secTrash:AddButton({
    Text = "Preview junk (no deletes)",
    Tooltip = "Lists exactly what a pass would delete with the current junk list.",
    Callback = function()
        local n = 0
        for _, j in ipairs(Trash.Preview()) do
            n = n + 1
            if log then log:Info(string.format("Trash: would delete slot %d - %s x%d", j.slot, j.name, j.n)) end
        end
        if n == 0 and log then log:Info("Trash: nothing matches the junk list right now") end
    end,
})
secTrash:AddSlider("TrashScanEvery", {
    Text = "Scan bag every",
    Min = 1, Max = 30, Default = 2, Increment = 1, Suffix = "s",
    Tooltip = "How often the bag is scanned and the junk list flushed. 2 s default.",
    Callback = function(v) Trash.Config.ScanEvery = v end,
})

local secRules = TabEconomy:AddSection("Junk rules")
secRules:AddDropdown("TrashJunkIds", {
    Text = "Junk items (always delete)",
    Multi = true, Searchable = true, AllowEmptySelection = true,
    Values = Trash.AllItemOptions(),
    Default = { Cobblestone = true },
    Tooltip = "THE junk list. Every item ticked here is deleted on sight, every scan - with one protection: ENCHANTED items are never touched while 'Never trash enchanted items' is on (your standing rule: enchanted = keep, plain dupes = trash). Steak is the auto-eat food supply - only tick it if you really want it deleted too.",
    Callback = function(t) Trash.Config.JunkIds = Trash.LabelsToIds(t) end,
})
secRules:AddDropdown("TrashCats", {
    Text = "Junk categories",
    Multi = true, AllowEmptySelection = true,
    Values = { "block", "misc", "food", "tool", "weapon", "book" },
    Default = {},
    Tooltip = "Whole categories (Items.Defs category field) - same tick-means-delete rule.",
    Callback = function(t) Trash.Config.JunkCategories = t end,
})
secRules:AddToggle("TrashKeepEnchanted", {
    Text = "Never trash enchanted items",
    Default = true,
    Tooltip = "ON (your rule): anything with enchants is NEVER deleted, even if its id is ticked in the junk list - only plain (unenchanted) copies of ticked items go. Turn OFF only if you explicitly want enchanted dupes deleted too.",
    Callback = function(v) Trash.Config.KeepEnchanted = v end,
})
secRules:AddToggle("TrashDropTagged", {
    Text = "While tagged: drop junk on the ground",
    Default = true,
    Tooltip = "The server refuses the trash bin during combat, so tagged junk is thrown on the ground instead (your rule): instant, no window, frees bag space mid-fight - but your own drops get picked back up if you stand still, they are lootable by anyone walking over them, and they get true-deleted by the next calm bin sweep. Turn OFF to make tagged scans just wait for calm instead.",
    Callback = function(v) Trash.Config.DropWhileTagged = v end,
})
secRules:AddSlider("TrashBulkGuard", {
    Text = "Bulk guard: stop after",
    Min = 0, Max = 120, Default = 40, Increment = 5,
    Tooltip = "Backstop: this many verified deletions within one minute turns auto trash OFF and un-ticks its checkbox, so a wrong junk list can never silently empty your bag (and the toggle can never lie about the engine being dead again). 0 = off.",
    Callback = function(v) Trash.Config.BulkGuardMax = v end,
})
secRules:AddToggle("TrashHotbar", {
    Text = "Include hotbar (1-9)",
    Default = false,
    Tooltip = "Off = your PVP loadout on 1-9 can never be deleted, even if the item is in the junk list.",
    Callback = function(v) Trash.Config.IncludeHotbar = v end,
})
secRules:AddSlider("TrashMinHP", {
    Text = "Skip while HP below",
    Min = 0, Max = 100, Default = 0, Increment = 5, Suffix = "%",
    Tooltip = "0 = never skip (bin mode shows no window and is safe at any HP). Raise it only if you want sweeps paused while hurt.",
    Callback = function(v) Trash.Config.MinHealthPct = v end,
})
----------------------------------------------------------------
-- UPGRADES tab (auto upgrades)
----------------------------------------------------------------
local secU = TabEconomy:AddSection("Auto Upgrades")
secU:AddToggle("UpgEnable", {
    Text = "Auto-buy pass (targets)",
    Default = false,
    Tooltip = "Runs a spending pass every 15 s toward whatever target levels are configured. The +1 buttons below are the manual path; with no targets set this idles. Buys are verified against the game's own attribute (the server stops replying after a few fast buys but still applies them - the engine never double-buys). Purchases are instant and safe in combat.",
    Callback = function(v) Upgrades.SetEnabled(v) end,
})

local secT = TabEconomy:AddSection("Branches (buy +1 level)")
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

local secSpeed = TabWorld:AddSection("Speed")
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

local secZone = TabSurvival:AddSection("Safe Zone")
local function tpUnderground(why)
    local tag = why and (" [" .. why .. "]") or " [manual]"
    local char = lp.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not hrp then return end
    -- pick the nearest mine pocket NOT covered by the border boxes
    local SpawnBorderMod = require(VL.Shared.SpawnBorder)
    local MineZones = workspace:FindFirstChild("SafeMine") and workspace.SafeMine:FindFirstChild("MineZones")
    local best, bestD, bestName
    local skippedRank = {}
    for _, z in ipairs(MineZones and MineZones:GetChildren() or {}) do
        local cx, cz, ty = z:GetAttribute("CenterX") or 0, z:GetAttribute("CenterZ") or 0, z:GetAttribute("TopY") or 0
        local kind = z:GetAttribute("Kind")
        if kind == "public" or hasRankAccess() then
            local covered = false
            for _, piece in ipairs(SpawnBorderMod.pieces or {}) do
                if piece.maxX > cx and piece.minX < cx and piece.maxZ > cz and piece.minZ < cz
                    and piece.maxY > ty - 5 and piece.minY < ty - 5 then
                    covered = true
                    break
                end
            end
            if not covered then
                local d = (Vector3.new(cx, ty, cz) - hrp.Position).Magnitude
                if not bestD or d < bestD then
                    best, bestD, bestName = { x = cx, y = ty - 4, z = cz }, d, z.Name
                end
            end
        elseif kind == "rank" then
            -- hard rank gate: a player without a rank is NEVER teleported
            -- into a rank pocket (this script is public - other users run it)
            skippedRank[#skippedRank + 1] = z.Name
        end
    end
    if not best then
        if log then
            log:Warn("TP Underground" .. tag .. ": no uncovered pocket available" .. (#skippedRank > 0
                and (" - rank pockets locked without a rank: " .. table.concat(skippedRank, ", ")) or ""))
        end
        return
    end
    char:PivotTo(CFrame.new(best.x, best.y, best.z))
    -- marker for the sus-TP watcher below: this jump was OURS
    getgenv().__LS_LAST_LOCAL_TP = os.clock()
    if log then
        log:Info(string.format("TP Underground%s: %s, %.0f studs (outside the border boxes - the server cannot eject here)%s",
            tag, bestName, bestD, #skippedRank > 0 and (" | rank pockets skipped (no rank): " .. table.concat(skippedRank, ", ")) or ""))
    end
end
secZone:AddButton({
    Text = "TP Underground (mine pocket - uncovered by the border)",
    Callback = function() tpUnderground("manual button") end,
})
secZone:AddKeybind("KeyTPUnder", {
    Text = "TP Underground",
    Default = Enum.KeyCode.F6,
    Mode = "Press",
    Tooltip = "Fires TP Underground instantly - teleport into the nearest mine pocket the border boxes cannot reach (verified: the server's eject never fires there). Works while combat-tagged.",
    Callback = function() tpUnderground("manual keybind") end,
})
secZone:AddSlider("AutoTPHP", {
    Text = "Auto TP Underground at HP",
    Min = 0, Max = 100, Default = 30, Increment = 5, Suffix = "%",
    Tooltip = "0 = off. When your health drops to this %, you are auto-teleported into the mine pocket the border boxes cannot reach - works mid-fight while tagged (verified: no server eject there). 45 s cooldown between auto-TPs; skipped if you are already underground. Pair with Auto Armor Swap: survive on swaps, and this pulls you out before the armor actually breaks.",
})

-- AUTO TP: health-triggered underground escape (user request 2026-12-24)
-- When HP drops below the slider %, fire tpUnderground() - the mine pocket
-- the border boxes cannot reach, verified eject-free. Cooldown 45 s so a
-- long fight does not churn; skipped while already underground (Y < -10).
task.spawn(function()
    while RUNNING do
        local okL, errL = pcall(function()
            local pct = tonumber(EZ.Flags.AutoTPHP) or 0
            if pct <= 0 or EZ.Flags.MasterEnable ~= true then return end
            local char = lp.Character
            local hrp = char and char:FindFirstChild("HumanoidRootPart")
            local hum = char and char:FindFirstChildOfClass("Humanoid")
            if not hrp or not hum or hum.Health <= 0 then return end
            if hrp.Position.Y < -10 then return end -- already underground
            local hpPct = hum.Health / math.max(1, hum.MaxHealth) * 100
            if hpPct <= pct and os.clock() - (getgenv().__LS_AUTOTP_LAST or 0) > 45 then
                getgenv().__LS_AUTOTP_LAST = os.clock()
                tpUnderground(string.format("auto-HP: HP %.0f%% <= %d%%", hpPct, pct))
                if log then pcall(function() log:Info(string.format("Auto TP: HP %.0f%% <= %d%% - underground", hpPct, pct)) end) end
            end
        end)
        if not okL and log then pcall(function() log:Warn("Auto TP error: " .. tostring(errL)) end) end
        task.wait(0.5)
    end
end)

-- SUS-TP WATCH (2026-12-24, "keeps tping me" report): attribute every big
-- position jump. A jump with no local TP in the last 1.5 s came from the
-- SERVER (the game's own safe-zone eject / correction - verified live
-- 2026-12-23: it teleports tagged players out and the target is not always
-- sensible) - logged so "who teleported me" is always answerable from the
-- Activity log. The ring keeps the last jumps for console inspection.
task.spawn(function()
    getgenv().__LS_TPWATCH = { count = 0, serverCount = 0, ring = {}, lastPos = nil, _lastLog = 0 }
    while RUNNING do
        pcall(function()
            local w = getgenv().__LS_TPWATCH
            if not w then return end
            local char = lp.Character
            local hrp = char and char:FindFirstChild("HumanoidRootPart")
            if not hrp then w.lastPos = nil return end
            local pos = hrp.Position
            local last = w.lastPos
            w.lastPos = pos
            if not last then return end
            local d = (pos - last).Magnitude
            if d < 15 then return end
            local ours = os.clock() - (getgenv().__LS_LAST_LOCAL_TP or 0) < 1.5
            w.count = w.count + 1
            table.insert(w.ring, 1, string.format("%s %.0f studs %s -> %s%s",
                os.date("%H:%M:%S"), d, tostring(last), tostring(pos), ours and " [script TP]" or " [NO script TP]"))
            if #w.ring > 10 then table.remove(w.ring) end
            if not ours and d > 35 and os.clock() - w._lastLog > 10 then
                w._lastLog = os.clock()
                w.serverCount = w.serverCount + 1
                if log then
                    log:Warn(string.format("Jump of %.0f studs with NO script TP - that is the SERVER's own teleport (safe-zone eject / correction), not the auto-TP", d))
                end
            end
        end)
        task.wait(0.25)
    end
end)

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
            pcall(autoToolSwap, list[1].part.Name)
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

-- Farm brain (engine lives at the end of the file): shared threat table the
-- aura consults so it never swings at a player who is out-kitting us, and a
-- per-victim kill log the brain uses to respect the server's 60 s AntiFarm
-- reward cooldown. Bots/mobs never appear in threat; players never in killedAt.
local Farm = { threat = {}, killedAt = {} }

-- the game's own rule (decompiled Combat targeter): a player inside the
-- safe zone who is COMBAT-TAGGED is ATTACKABLE - the zone protects the
-- peaceful, not fighters hiding in it (Combat module: v87 = not tag).
-- Mirror exactly: victim Character attr first, then Player attr.
local function inSafeZoneProtected(char, player)
    if not (Grid and Grid.inSafeZone) then return false end
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not (hrp and Grid.inSafeZone(hrp.Position)) then return false end
    local now = workspace:GetServerTimeNow()
    local t1 = tonumber(char:GetAttribute("CombatUntil") or nil)
    if t1 and t1 > now then return false end -- tagged in-zone: fair game
    if player then
        local t2 = tonumber(player:GetAttribute("CombatUntil") or nil)
        if t2 and t2 > now then return false end
    end
    return true -- untagged inside the zone: protected
end

local function auraPick(range, skipChar, aimDir)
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
                if skipChar and char == skipChar then
                    debugNote(char, "invuln-wait: rotated off")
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
                -- untagged players inside the safe zone are protected; a
                -- TAGGED in-zone player is attackable (the game's own rule)
                if inSafeZoneProtected(char, player) then
                    debugNote(char, "in safe zone")
                    return
                end
                -- SEPARATION OF CONCERNS (user rule 2026-12-22): the kill
                -- aura NEVER skips a target because of the farm brain - the
                -- farm's threat scores drive the farm's own retreat logic
                -- only. The aura's skips are: whitelisted, friends (toggle),
                -- vanished/creative, blocking (server refuses), dead,
                -- invulnerable, out of reach, protected-in-zone. Pressure
                -- always: everyone else is fair game.
                -- MAX ANGLE (aura detectability): in crosshair mode the aim
                -- itself is the filter; in nearest mode reject candidates
                -- outside the FOV cone — swinging at someone behind you is
                -- the #1 bot tell.
                if not aimDir and EZ.Flags.AuraMaxAngle then
                    local maxAngle = math.clamp(tonumber(EZ.Flags.AuraMaxAngle) or 90, 0, 180)
                    if maxAngle < 180 then
                        local toT = (hrp.Position - origin).Unit
                        local ang = math.deg(math.acos(math.clamp(cam.CFrame.LookVector:Dot(toT), -1, 1)))
                        if ang > maxAngle then
                            debugNote(char, string.format("angle %.0f > %.0f", ang, maxAngle))
                            return
                        end
                    end
                end
                local center, half = Rules.hitbox(hrp.Position, Rules.poseOf(char))
                local dir = aimDir or (hrp.Position - origin).Unit
                local rayD = Rules.rayBox(origin, dir, center, half)
                if not rayD or rayD > math.min(range, AURA_MAX_STUDS) then
                    debugNote(char, string.format("out of reach ray=%s", rayD and string.format("%.1f", rayD) or "nil"))
                    return
                end
                -- NO world-geometry LOS check (2026-12-22): the game's own
                -- attack validation (Combat.predictable) is ONLY camera-ray ->
                -- victim hitbox -> reach; CheckLineOfSight belongs to BLOCK
                -- BREAKING, not combat. The old auraRayExclude rejection made
                -- the aura stand down in the mine / tight block clusters where
                -- manual swings still land (user report). The server is the
                -- referee: a swing it refuses shows up in Aura.rejects.
                -- class priority: players/bots before mobs — a mob only wins
                -- the pick if it is genuinely closer than the humanoid by the
                -- bias distance (default 3 studs)
                local bias = 0
                if not player and not dummy then
                    bias = math.clamp(tonumber(EZ.Flags.AuraMobBias) or 3, 0, 20)
                end
                if rayD + bias < (bestD or math.huge) then
                    best = { char = char, hrp = hrp, d = rayD, look = dir, dummy = dummy }
                    bestD = rayD + bias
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

local Bow = {
    state = "idle", -- idle | drawing
    drawEnd = 0,
    shots = 0,
    hits = 0,
    lastShot = "-",
    lastLoopError = "",
    dropMul = 1, -- self-calibration factor from observed misses
}
local BOW_DRAW_TIME = 1.02 -- MaxDrawTicks 20 / TickRate 20 + sync buffer
local BOW_EYE = 1.5 -- arrow spawns ~eye height above the root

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
    if EZ.Flags.AuraCrit then
        -- The crit rule is charged + airborne + falling + NOT sprinting. The
        -- farm keeps the character moving (sprinting) while the aura swings,
        -- and a claimed 1.5-block fall alongside sprinting=true was being
        -- denied the crit — this was the "hits stopped registering well"
        -- regression (each swing paid the 0.2+0.8q^2 charge-scaled base
        -- instead of the 1.5x crit). While crit-claiming, the sprint flag is
        -- claimed false so the payload is coherent.
        sprinting = false
    end
    -- LAG-COMPENSATED CLAIM: the server validates the claimed victim position
    -- against its own lag-comp history (VictimClaimTolerance 1.5 studs) while
    -- our view of the victim lags the server by ~half the round trip — a
    -- moving victim's claim drifts out of tolerance at high ping and the
    -- swing is rejected. Lead the claim (and the aim) by velocity x ping/2,
    -- capped, and only when the victim is actually moving. A still target
    -- gets the exact same payload as before.
    local tPos = target.hrp.Position
    local okPing, ping = pcall(function() return lp:GetNetworkPing() end)
    if okPing and type(ping) == "number" and ping > 0.03 then
        local okV, vel = pcall(function() return target.hrp.AssemblyLinearVelocity end)
        if okV and typeof(vel) == "Vector3" then
            local lead = vel * (ping * 0.5)
            if lead.Magnitude > 0.05 then
                if lead.Magnitude > 4 then lead = lead.Unit * 4 end
                tPos = tPos + lead
            end
        end
    end
    local aim = tPos - cam.CFrame.Position
    local look = target.look
    if aim.Magnitude > 0.001 then look = aim.Unit end
    -- WTap: claim sprinting for a % of swings (in Minecraft the sprint hit
    -- adds knockback). The claim drops the crit claim for that swing — a
    -- sprint hit can't crit. UNVERIFIED: only matters if the server scales
    -- KB by the claimed sprint flag.
    if EZ.Flags.WTap ~= false
        and math.random(1, 100) <= math.clamp(tonumber(EZ.Flags.WTapChance) or 25, 0, 100) then
        sprinting = true
        state = nil
    end
    Attack:FireServer(target.char, look, sprinting, false, {
        o = cam.CFrame.Position,
        t = tPos,
        s = state,
        q = AURA_SEQ_BASE + Aura.seq,
    })
    pcall(function()
        if Viewmodel and Viewmodel.swing then Viewmodel.swing() end
    end)
    -- client-side send stamp (keyed by seq): the HitConfirm echo delay
    -- measures network jitter for the cadence bump
    Aura.fireAt = Aura.fireAt or {}
    local cutoff = os.clock() - 10
    for q2, t2 in pairs(Aura.fireAt) do
        if t2 < cutoff then Aura.fireAt[q2] = nil end
    end
    Aura.fireAt[Aura.seq] = os.clock()
    Aura.lastFire = os.clock()
    Aura.current = { name = target.char.Name, d = target.d, dummy = target.dummy, char = target.char }
    if EZ.Flags.AuraLog and log then
        log:Info(string.format("Swing at %s (%.1f studs)", target.char.Name, target.d))
    end
end

task.spawn(function()
    -- HOLD-FOOD PAUSE helper: is the SELECTED (main-hand) slot an edible
    -- item? Edible = the item def carries a food table (Items.Defs).
    local function holdingEdible()
        if not (State and State.inv and State.selected and Items and Items.Defs) then return false end
        local e = State.inv[State.selected]
        if not e then return false end
        local def = Items.Defs[e.i]
        return def ~= nil and def.food ~= nil
    end
    -- TRIGGERBOT step: fire the swing the moment the crosshair rests on a
    -- valid target in reach. The aim is 100% the user's — only the click is
    -- automated. Shares the aura's machinery (cooldown, charge feedback,
    -- crit claims, velocity lead) through auraFire, so the pacing behaves
    -- exactly like the aura's.
    local triggerT = 0
    local function triggerBotStep()
        local now = os.clock()
        local slider = math.clamp(tonumber(EZ.Flags.AuraCadence) or 0.96, 0.85, 3)
        local mult = slider
        local adapt = Aura.adapt
        if adapt and adapt.mult > mult then mult = adapt.mult end
        if now - triggerT < auraCooldown() * mult then return end
        if Aura.retryAt and now < Aura.retryAt then return end
        if EZ.Flags.AuraHoldFoodPause ~= false and holdingEdible() then return end
        if Eat.state ~= "idle" then return end
        if UseMod and UseMod.isEating and UseMod.isEating() then return end
        if Bow.state == "drawing" then return end
        local cam = workspace.CurrentCamera
        if not cam then return end
        local target = auraPick(tonumber(EZ.Flags.AuraRange) or 8.5, nil, cam.CFrame.LookVector.Unit)
        if target then
            triggerT = now
            auraFire(target)
        end
    end
    while RUNNING do
        Aura.ticks = Aura.ticks + 1
        local ok, err = pcall(function()
            if not (active("KillAura") and Attack and Rules and Grid) then
                -- TRIGGERBOT: manual-aim auto-swing. Runs only while the kill
                -- aura is OFF (mutual exclusion — one attacker at a time).
                if active("TriggerBot") and Attack and Rules and Grid then
                    pcall(triggerBotStep)
                end
                return
            end
            local char = lp.Character
            local hum = char and char:FindFirstChildOfClass("Humanoid")
            local myHrp = char and char:FindFirstChild("HumanoidRootPart")
            if not (hum and hum.Health > 0 and myHrp) then
                Aura.current = nil
                return
            end
            if lp:GetAttribute("GameMode") == "spectator" then return end
            if char:GetAttribute("Blocking") ~= nil then return end -- shield up: swings are refused
            -- AURA vs EATS: swings during a bite can kill the server's eat
            -- session (user-reported: "the aura messes with the eating"),
            -- so the aura stands down for the WHOLE eat cycle (swap -> bite
            -- -> verify, ~2.5 s) unless AuraWhileEating is explicitly on.
            local eatingNow = (Eat.state ~= "idle")
                or (UseMod and UseMod.isEating and UseMod.isEating() == true)
            if eatingNow and not Aura.lastEating then
                Aura.eatRefused = false -- new bite: retry mid-eat swings
                Aura.eatRejects = 0
            end
            Aura.lastEating = eatingNow
            if eatingNow and (EZ.Flags.AuraWhileEating ~= true or Aura.eatRefused) then
                Aura.current = nil
                return
            end
            -- HOLD-FOOD PAUSE (user request 2026-12-25): a swing during the
            -- user's OWN bite kills the server's eat session too, so while
            -- they HOLD an edible item the aura stands down until they
            -- switch off it. The auto-eat engine's off-hand bites are not
            -- affected (food goes to slot 41, the main hand keeps the
            -- weapon; "pressure always" still governs those).
            if EZ.Flags.AuraHoldFoodPause ~= false and holdingEdible() then
                Aura.current = nil
                if not Aura.foodPaused then
                    Aura.foodPaused = true
                    if log then pcall(function() log:Info("Aura paused - you are holding food (switch to a weapon to fight)") end) end
                end
                return
            end
            Aura.foodPaused = nil
            if Bow.state == "drawing" then
                Aura.current = nil
                return -- the main hand is drawing the bow
            end
            -- sub-cooldown cadence: the server's chargeStep (Rules) grants
            -- FULL charge once elapsed + half a tick (0.025 s) reaches the
            -- weapon cooldown, so ~0.96x lands every swing at full charge
            -- without touching the overspend budget. Below that each swing
            -- borrows from the 0.06 s ChargeTolerance budget, which
            -- accumulates and starves later swings once exhausted.
            local mult = math.clamp(tonumber(EZ.Flags.AuraCadence) or 0.96, 0.85, 3)
            -- CHARGE FEEDBACK (2026-12-28, replaces the echo-spread guess):
            -- every HitConfirm echo carries the server's own verdict on the
            -- swing (info.fresh = arrived fully charged). A fresh=false echo
            -- means the arrival gap compressed below the cooldown (network
            -- bunching) - stretch the send cadence a notch; a fresh streak
            -- creeps back toward the slider. Adapts per swing from the
            -- server's own measurement instead of guessing from ping noise
            -- (the old echo-spread estimate was an outlier-sensitive
            -- max-min that over-slowed clean servers for nothing).
            local adapt = Aura.adapt
            if adapt and adapt.mult > mult then
                mult = adapt.mult
                Aura.cadenceInfo = string.format("%.2fx (adaptive)", mult)
            else
                Aura.cadenceInfo = string.format("%.2fx", mult)
            end
            if os.clock() - Aura.lastFire < auraCooldown() * mult then return end
            -- a REJECTED swing retries quickly instead of waiting a full
            -- weapon cooldown (most rejections are the 0.5 s victim
            -- invulnerability window) — part of the hit-registration fix
            if Aura.retryAt and os.clock() < Aura.retryAt then return end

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
            -- own tracker) — wait it out instead of burning the swing, and
            -- ROTATE: another valid target beats idling on this one. In
            -- group fights ~half the swings were rejected before the Hurt
            -- hook fed other attackers' hits into victimAt (live 2026-12-25).
            local lastHit = Aura.victimAt[target.char]
            if lastHit and os.clock() - lastHit < (CombatCfg and CombatCfg.HurtInvulnerability or 0.5) + 0.05 then
                local range = tonumber(EZ.Flags.AuraRange) or 8.5
                local alt = auraPick(range, target.char)
                if alt then
                    local altHit = Aura.victimAt[alt.char]
                    if not (altHit and os.clock() - altHit < (CombatCfg and CombatCfg.HurtInvulnerability or 0.5) + 0.05) then
                        auraFire(alt)
                    end
                end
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
        if Aura.ticks % 20 == 0 and Aura.cadenceP then
            local adapt = Aura.adapt
            Aura.cadenceP:Set("cadence: " .. (Aura.cadenceInfo or "-")
                .. "\nweapon cooldown: " .. string.format("%.2fs", auraCooldown())
                .. "\necho samples: " .. tostring(Aura.echoDelays and #Aura.echoDelays or 0)
                .. (adapt and string.format("\nfresh: %d | late: %d", adapt.fresh, adapt.late) or ""))
        end
        task.wait(0.05)
    end
end)

----------------------------------------------------------------
-- AIM ASSIST (manual-aim support, legit-tier): while the LEFT button is
-- held, the camera is gently coaxed toward the best candidate inside the
-- max-angle cone and reach. Never snaps (exponential blend at the strength
-- rate) and never targets outside your view. The kill aura is unaffected —
-- it claims directions in the payload and never moves the camera.
----------------------------------------------------------------
task.spawn(function()
    local AIS = game:GetService("UserInputService")
    local okC, CamFX = pcall(function() return require(lp.PlayerScripts.VLClient.Modules.CameraFX) end)
    if not okC or not (CamFX and CamFX.setLook and CamFX.yaw) then return end
    local conn = RunService.RenderStepped:Connect(function()
        if not active("AimAssist") then return end
        if not (Attack and Rules and Grid) then return end
        if not AIS:IsMouseButtonPressed(Enum.UserInputType.MouseButton1) then return end
        local cam = workspace.CurrentCamera
        if not cam then return end
        local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
        if not myHrp then return end
        local range = tonumber(EZ.Flags.AimAssistRange) or 8.5
        local maxAngle = math.clamp(tonumber(EZ.Flags.AuraMaxAngle) or 90, 5, 180)
        local camLook = cam.CFrame.LookVector
        local best, bestAng
        for _, t in ipairs(auraTargets()) do
            local char = (typeof(t) == "Instance" and t) or (type(t) == "table" and t.c or nil)
            if typeof(char) == "Instance" and char ~= lp.Character then
                pcall(function()
                    local hum = char:FindFirstChildOfClass("Humanoid")
                    local hrp = (type(t) == "table" and t.hrp) or char:FindFirstChild("HumanoidRootPart")
                    if not (hum and hum.Health > 0 and hrp) then return end
                    if char:GetAttribute("VL_VanishHidden") == true then return end
                    if char:GetAttribute("Blocking") ~= nil then return end
                    local player = Players:GetPlayerFromCharacter(char)
                    if player then
                        if player:GetAttribute("GameMode") == "creative" or player:GetAttribute("GameMode") == "spectator" or player:GetAttribute("Vanished") then return end
                        local wl = EZ.Flags.AuraWhitelist
                        if type(wl) == "table" and wl[player.Name] then return end
                        if EZ.Flags.AuraSkipFriends ~= false then
                            local isF = false
                            pcall(function() isF = player:IsFriendsWith(lp.UserId) == true end)
                            if isF then return end
                        end
                    elseif not EZ.Flags.AuraMobs then
                        return
                    end
                    if inSafeZoneProtected(char, player) then return end
                    local d = (hrp.Position - myHrp.Position).Magnitude
                    if d > math.min(range, AURA_MAX_STUDS) then return end
                    local v = hrp.Position - (myHrp.Position + Vector3.new(0, 1.5, 0))
                    if v.Magnitude < 0.05 then return end
                    local u = v.Unit
                    local ang = math.deg(math.acos(math.clamp(camLook:Dot(u), -1, 1)))
                    if ang > maxAngle then return end
                    if not bestAng or ang < bestAng then best, bestAng = u, ang end
                end)
            end
        end
        if not best then return end
        local desiredYaw = math.deg(math.atan2(-best.X, -best.Z))
        local desiredPitch = math.deg(math.asin(math.clamp(best.Y, -1, 1)))
        local okY, curYaw = pcall(function() return CamFX.yaw() end)
        if not okY or typeof(curYaw) ~= "number" then return end
        local strength = math.clamp(tonumber(EZ.Flags.AimAssistStrength) or 10, 1, 50)
        local k = 1 - math.exp(-strength * 0.016)
        local a = (desiredYaw - curYaw + 180) % 360 - 180
        local newYaw = curYaw + a * k
        local newPitch = desiredPitch
        pcall(function() CamFX.setLook(newYaw, newPitch) end)
    end)
    track(conn)
end)

----------------------------------------------------------------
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
})
secWorldEnv:AddToggle("ClearWater", {
    Text = "Clear water",
    Default = false,
    Tooltip = "Makes water transparent so you can see through it. Restores when disabled or unloaded.",
})
secWorldEnv:AddToggle("TimeChanger", {
    Text = "Time changer",
    Default = false,
    Tooltip = "Pins the world clock to your chosen time of day (client-side). Restores when disabled or unloaded.",
})
secWorldEnv:AddSlider("TimeChangerTime", {
    Text = "Time of day",
    Min = 0, Max = 24, Default = 14.5, Increment = 0.5, Suffix = "h",
    Tooltip = "The world clock time while Time Changer is on.",
})
local secWorldCam = TabWorld:AddSection("Camera")
secWorldCam:AddToggle("NoHurtCam", {
    Text = "NoHurtCam (no camera flinch)",
    Default = false,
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
local Freecam = { on = false, pos = nil, yaw = 0, pitch = 0, lockedYaw = 0, lockedPitch = 0 }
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
        -- freeze the sim's yaw so the anchored character doesn't spin with
        -- the mouse, then fly the camera with WASD
        pcall(function() CamFX.setLook(Freecam.lockedYaw, Freecam.lockedPitch) end)
        local basis = CFrame.Angles(Freecam.pitch, Freecam.yaw, 0)
        local look, right = basis.LookVector, basis.RightVector
        local move = Vector3.zero
        if fcUIS:IsKeyDown(Enum.KeyCode.W) then move = move + look end
        if fcUIS:IsKeyDown(Enum.KeyCode.S) then move = move - look end
        if fcUIS:IsKeyDown(Enum.KeyCode.D) then move = move + right end
        if fcUIS:IsKeyDown(Enum.KeyCode.A) then move = move - right end
        if fcUIS:IsKeyDown(Enum.KeyCode.Space) then move = move + Vector3.new(0, 1, 0) end
        if fcUIS:IsKeyDown(Enum.KeyCode.LeftShift) then move = move - Vector3.new(0, 1, 0) end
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
    track(RunService.Heartbeat:Connect(function()
        if not FreeLook.active then
            if FreeLook.wasActive then
                FreeLook.wasActive = false
            end
            return
        end
        pcall(function() CamFX.setLook(FreeLook.lockedYaw, FreeLook.lockedPitch) end)
    end))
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

-- PRESSURE ALWAYS (user rule 2026-12-22): a swing KILLS the server's eat
-- session (probe-verified live: Eating=true at 0.4s, the aura's swings
-- cancelled it before Finish, zero consumption). The aura therefore never
-- pauses for bites - the EAT waits instead: no bite starts while the aura
-- is engaging (a swing within the last 2 s), and it fires the moment the
-- pressure stops (target dead/out of reach/between fights).
local function auraEngaged()
    return os.clock() - (Aura.lastFire or 0) < 2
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

-- hand the displaced item (usually the shield or the bow) its slot back.
-- The user rule (2026-12-22): the off-hand ALWAYS goes back to whatever we
-- swapped out. If the original slot no longer holds it (they moved it), the
-- item is found anywhere in slots 1-36 and swapped back into 41 - the item
-- sitting in 41 (our food or the user's own) takes that slot instead.
local function eatRestore()
    if not (Eat.swappedFrom and InvState) then return end
    local inv = InvState.inv
    local off = inv[OFFHAND]
    if off == nil then
        -- our swapped-in food is GONE (the user ate it themselves with a
        -- held right-click) and the off-hand is empty: pull the displaced
        -- item (their bow) straight back instead of stranding it in the bag
        pcall(function() InvState.predictMove(Eat.swappedFrom, OFFHAND, nil) end)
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
            return
        end
    end
    -- src no longer holds the displaced item: find it anywhere (the user
    -- moved it) - prefer any slot that still holds it over giving up
    if Eat.displacedId then
        for slot = 1, 36 do
            if slot ~= OFFHAND then
                local e = inv[slot]
                if e and e.i == Eat.displacedId then
                    pcall(function() InvState.predictMove(slot, OFFHAND, nil) end)
                    break
                end
            end
        end
    end
    Eat.swappedFrom = nil
    Eat.displacedId = nil
    Eat.swapInId = nil
end

local function eatBegin()
    if not (EatStartR and EatFinishR and EatCancelR) then
        Eat.lastError = "eat remotes missing"
        return false
    end
    local it = offhandItem()
    if not it then return false end
    Eat.startCount = it.n or 1
    Eat.startedTagged = combatTagged()
    Eat.verifyExtends = 0
    Eat.restarts = 0
    Eat.wasEating = false
    Eat.startedAt = os.clock()
    EatStartR:FireServer(OFFHAND)
    Eat.state = "eating"
    -- Finish is sent 2.05 s after Start (server floor ~1.4 s): the margin
    -- absorbs lag jitter so a fast-arriving Finish is never refused
    Eat.finishAt = os.clock() + EAT_TIME + 0.45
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
                -- NOTE: no isEating() check here. The server sets
                -- Character.Eating=true for OUR OWN session (that is how the
                -- game marks every bite), so a naive "back off if the player
                -- is eating" check cancelled our own sessions depending on
                -- replication timing — a top cause of "only eats sometimes".
                -- Manual eats are handled by the idle gate below.
                if not alive() then
                    pcall(function() EatCancelR:FireServer() end)
                    Eat.state = "idle"
                    eatRestore()
                    Eat.backoffUntil = now + 2
                    return
                end
                -- session honesty + cancel resilience (2026-12-22): the
                -- Character.Eating attribute is the server's session flag.
                -- (a) If it never appears within 0.5 s of our Start, the
                -- server refused the session (a second eat while the user's
                -- own manual bite runs) — hand the case to verify, which
                -- restores the off-hand once their bite is done.
                -- (b) If it WAS true and dropped before our Finish, the
                -- session was killed (the user's right-click release fires
                -- the game's Use.cancel -> EatCancel). RESTART the bite so
                -- the eat actually completes — that is the whole job.
                local charE = lp.Character
                local eatingAttr = charE and charE:GetAttribute("Eating")
                if eatingAttr == true then
                    Eat.wasEating = true
                elseif Eat.startedAt and now - Eat.startedAt > 0.5 then
                    if Eat.wasEating then
                        -- the fight resumed mid-bite (aura swinging again):
                        -- restarts are pointless churn, restore immediately
                        if not auraEngaged() and (Eat.restarts or 0) < 2 then
                            local it = offhandItem()
                            if it then
                                Eat.restarts = (Eat.restarts or 0) + 1
                                EatStartR:FireServer(OFFHAND)
                                Eat.startedAt = now
                                Eat.finishAt = now + EAT_TIME + 0.45
                                Eat.wasEating = false
                                return
                            end
                        end
                        -- restarts exhausted or pressure resumed: the food
                        -- stays in the off-hand (the user may be eating it
                        -- themselves) - the verify path restores the bow
                        Eat.state = "verify"
                        Eat.verifyAt = now + 2.5
                        return
                    end
                    -- never accepted at all: server refusal -> verify (which
                    -- waits out the user's own bite, then restores)
                    Eat.state = "verify"
                    Eat.verifyAt = now + 2.5
                    return
                end
                if now >= Eat.finishAt then
                    EatFinishR:FireServer()
                    Eat.state = "verify"
                    Eat.verifyAt = now + 2.5
                end
                return
            end

            if Eat.state == "verify" then
                -- success the moment the stack shrinks (server truth)
                local it = offhandItem()
                local count = it and (it.n or 0) or 0
                if count < Eat.startCount then
                    Eat.eats = Eat.eats + 1
                    Eat.lastError = ""
                    if Eat.startedTagged then
                        Eat.inCombatOk = true -- tagged bites ARE accepted
                        Eat.inCombatRetryAt = nil
                        Eat.startedTagged = false
                    end
                    if count == 0 and Eat.swappedFrom then
                        eatRestore() -- stack finished: shield goes back now
                    end
                    Eat.state = "idle"
                    return
                end
                if now < Eat.verifyAt then return end
                -- lag: the session may still be running server-side — extend
                -- the window (max 2x) instead of declaring a refusal
                if UseMod and UseMod.isEating and UseMod.isEating()
                    and (Eat.verifyExtends or 0) < 2 then
                    Eat.verifyExtends = (Eat.verifyExtends or 0) + 1
                    Eat.verifyAt = now + 2
                    return
                end
                Eat.failed = Eat.failed + 1
                Eat.lastError = "bite refused — backing off"
                if Eat.startedTagged then
                    -- refused mid-combat: pause tagged eats for 120 s, then
                    -- TRY AGAIN (one lag-fluffed bite must not disable
                    -- combat eating forever)
                    Eat.inCombatOk = false
                    Eat.inCombatRetryAt = serverNow() + 120
                    Eat.startedTagged = false
                    Eat.lastError = "eats refused while tagged — retrying in 2 min"
                end
                eatRestore()
                Eat.backoffUntil = now + 5
                Eat.state = "idle"
                return
            end

            -- state == "idle"
            if now < Eat.backoffUntil then return end
            if not alive() then return end
            if UseMod and UseMod.isEating and UseMod.isEating() then
                -- stuck-session recovery: a bite lasts 1.6 s; if the server
                -- still flags "eating" after 6 s the flag never cleared —
                -- cancel it or the engine stays locked out forever
                Eat.stuckSince = Eat.stuckSince or now
                if now - Eat.stuckSince > 6 then
                    Eat.stuckSince = nil
                    pcall(function() EatCancelR:FireServer() end)
                end
                return
            end
            Eat.stuckSince = nil

            -- never yank the off-hand while the player is actively using it:
            -- a bow draw (Character.Drawing, the server-set draw timestamp),
            -- the Ranged module's own draw state, or a HELD RIGHT CLICK means
            -- our swap would displace the drawn item mid-use and strand it in
            -- the bag. On top of the instantaneous checks there is a 1.5 s
            -- SETTLE WINDOW: rapid bow taps leave sub-second gaps where both
            -- instantaneous checks are false - the old build swapped in
            -- exactly those gaps and the user's next click ate our food.
            do
                local UIS = game:GetService("UserInputService")
                local charNow = lp.Character
                local drawing = charNow and charNow:GetAttribute("Drawing") ~= nil
                local rightHeld = false
                pcall(function() rightHeld = UIS:IsMouseButtonPressed(Enum.UserInputType.MouseButton2) end)
                if rightHeld then Eat.lastRightBusy = now end
                local rangedDrawing = false
                pcall(function()
                    rangedDrawing = UseMod.Ranged and UseMod.Ranged.isDrawing
                        and UseMod.Ranged.isDrawing() == true
                end)
                if drawing or rightHeld or rangedDrawing
                    or now - Eat.lastRightBusy < 1.5 then
                    Eat.lastError = "off-hand in use (draw / right-click) - waiting"
                    return
                end
            end

            -- the threshold is "eat at or below this food value": 19 keeps
            -- hunger at 19+, never dropping to 18. (The old < check made a
            -- 19 slider eat at 18 — user-reported bug.)
            local threshold = tonumber(EZ.Flags.EatThreshold) or 17
            if foodStat() > threshold then
                if Eat.swappedFrom then eatRestore() end
                return
            end

            -- PRESSURE ALWAYS: no bite while the kill aura is engaging -
            -- every swing kills the session, so starting one mid-fight is
            -- pure churn (swap out, die, swap back). Wait for the gap.
            if auraEngaged() then
                Eat.lastError = "kill aura engaging - bite waits for a gap"
                return
            end

            -- combat: EatCombat (default on) eats while tagged. A refused
            -- tagged bite pauses combat eating for 120 s (inCombatRetryAt),
            -- then retries — never a permanent lock.
            if combatTagged() then
                local paused = Eat.inCombatOk == false
                    and serverNow() < (Eat.inCombatRetryAt or 0)
                if paused or EZ.Flags.EatCombat ~= true then
                    if Eat.swappedFrom then eatRestore() end -- combat: shield time
                    return
                end
            end

            if now < Eat.nextAt then return end -- swap landing / eat retry gate

            local it, def = offhandItem()
            if it and isEatFood(def, it.i) then
                if not eatBegin() then
                    Eat.backoffUntil = now + 2
                end
                return
            end

            -- a swap we made has not landed in the off-hand yet: under lag
            -- the server ack takes up to ~1 s, so a failure only counts
            -- after a 1.2 s window (the old build counted a fail every
            -- 0.1 s tick and aborted the swap + backed off 5 s — another
            -- big "only eats sometimes" cause)
            if Eat.swappedFrom then
                if Eat.swapAt and now - Eat.swapAt < 1.2 then return end
                Eat.swapFails = Eat.swapFails + 1
                if Eat.swapFails >= 3 then
                    Eat.lastError = "swap not landing — backing off"
                    eatRestore()
                    Eat.swapFails = 0
                    Eat.backoffUntil = now + 5
                    return
                end
                -- else: fall through and re-fire the same swap below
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
            if not Eat.swappedFrom then Eat.swapFails = 0 end
            local moved
            pcall(function() moved = InvState.predictMove(src, OFFHAND, nil) end)
            if moved then
                Eat.swappedFrom = src
                Eat.swapAt = now
                Eat.nextAt = now + 0.5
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

-- USER PRIORITY (2026-12-22, post-incident: "auto eat got me killed - it
-- wouldn't let me place blocks / shoot my bow / anything right-click").
-- The old hook SWALLOWED presses during a bite; now ANY right-click press
-- while the engine owns the off-hand ABORTS the bite and goes through:
-- the session is cancelled, the displaced item (the bow) is restored, the
-- engine backs off 10 s ("don't restart till the next eat cycle"), and the
-- press itself resolves normally against the restored off-hand - so
-- placing blocks, bow shots and every other use work instantly.
local function abortBiteForUser()
    local char = lp.Character
    if char and char:GetAttribute("Eating") then
        pcall(function() EatCancelR:FireServer() end)
    end
    Eat.state = "idle"
    Eat.finishAt = 0
    Eat.verifyAt = 0
    Eat.restarts = 0
    Eat.wasEating = false
    Eat.startedAt = nil
    Eat.externalBite = false
    Eat.userAbortedAt = os.clock()
    eatRestore() -- the displaced item (their bow) goes back into slot 41
    Eat.backoffUntil = os.clock() + 10
    if log then pcall(function() log:Warn("Auto Eat: your right-click aborted the bite - off-hand restored") end) end
end
if UseMod and type(UseMod.press) == "function" then
    Eat._origPress = UseMod.press
    UseMod.press = function(...)
        if Eat.swappedFrom ~= nil or Eat.state == "eating" or Eat.externalBite == true then
            pcall(abortBiteForUser)
        end
        return Eat._origPress(...)
    end
end

----------------------------------------------------------------
-- AUTO REPAIR ALL: fires the pause menu's free "Repair All" the moment
-- combat ends. Verified live 2026-12-23: MenuCommand("repairall") is
-- REFUSED while combat-tagged (ok=false, same gate as the trash bin) and
-- succeeds the moment the tag clears - repairing the full netherite set,
-- the sword and the bow for FREE (money unchanged, verified). So "repair
-- while in combat" is impossible (server-gated); the fastest legal repair
-- is the instant the tag expires - this watcher fires within ~0.5 s of
-- that (falling edge of the CombatUntil attribute, deduped 5 s, and once
-- on enable if untagged).
----------------------------------------------------------------
task.spawn(function()
    local lastFire = 0
    local wasTagged = nil
    local function fireRepairAll(reason)
        task.spawn(function()
            local ok, err = pcall(function()
                local char = lp.Character
                local hrp = char and char:FindFirstChild("HumanoidRootPart")
                local preCFrame = hrp and hrp.CFrame
                local mc = Net.get("MenuCommand")
                local okR, result = mc:InvokeServer("repairall")
                -- VERIFIED SIDE EFFECT: the server WARPS the player to the
                -- repair station (underground anvils) with the repair. Put
                -- them right back where they were fighting - the durability
                -- gains are server-side and survive the un-warp.
                if okR ~= false and preCFrame then
                    for _ = 1, 10 do
                        task.wait(0.1)
                        local hrp2 = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
                        if hrp2 and (hrp2.Position - preCFrame.Position).Magnitude > 8 then
                            hrp2.CFrame = preCFrame
                            break
                        end
                    end
                end
                if log then
                    if okR ~= false then
                        log:Info("Auto Repair: all items repaired (" .. reason .. ")")
                    else
                        log:Warn("Auto Repair: refused - " .. tostring(type(result) == "table" and result.msg or result))
                    end
                end
            end)
            if not ok and log then pcall(function() log:Warn("Auto Repair error: " .. tostring(err)) end) end
        end)
    end
    while RUNNING do
        local okLoop, errLoop = pcall(function()
            if not active("AutoRepairAll") then
                wasTagged = nil
                return
            end
            local tagged = combatTagged()
            if wasTagged == nil then
                wasTagged = tagged
                if not tagged then
                    lastFire = os.clock()
                    fireRepairAll("enabled while untagged")
                end
                return
            end
            if wasTagged and not tagged and os.clock() - lastFire > 5 then
                lastFire = os.clock()
                fireRepairAll("combat ended")
            end
            wasTagged = tagged
        end)
        if not okLoop and log then pcall(function() log:Warn("Auto Repair loop error: " .. tostring(errLoop)) end) end
        task.wait(0.5)
    end
end)

----------------------------------------------------------------
-- AUTO ARMOR SWAP: the server REFUSES repairs while combat-tagged
-- (verified: repairall ok=false tagged) but ACCEPTS armor swaps mid-fight
-- (verified live: bag -> armor slot InvMove accepted while tagged, both
-- directions). When a worn piece drops below the threshold and a better
-- same-kind piece sits in the bag, swap them - the armor never actually
-- breaks mid-fight, and the combat-end repair-all restores the bag spares
-- for free. This is the fix for "dying to broken armor while kept in
-- combat".
----------------------------------------------------------------
task.spawn(function()
    while RUNNING do
        local okL, errL = pcall(function()
            if not active("ArmorSwap") then return end
            if Eat.swappedFrom ~= nil or Eat.state ~= "idle" then return end -- never fight the eat swap
            local threshold = (tonumber(EZ.Flags.ArmorSwapPct) or 20) / 100
            for slot = 37, 40 do
                local worn = State.inv[slot]
                if worn and worn.d then
                    local def = Items.Defs[worn.i]
                    local maxD = def and def.durability
                    if maxD and maxD > 0 and (worn.d / maxD) < threshold then
                        -- best same-kind spare in the bag
                        local bestSlot, bestPct
                        for s = 10, 36 do
                            local e = State.inv[s]
                            if e and e.d then
                                local d2 = Items.Defs[e.i]
                                if d2 and d2.armor and Rules.ARMOR_SLOT[d2.armor.slot] == slot then
                                    local pct = e.d / (d2.durability or 1)
                                    if not bestPct or pct > bestPct then
                                        bestSlot, bestPct = s, pct
                                    end
                                end
                            end
                        end
                        if bestSlot and bestPct > (worn.d / maxD) then
                            local moved = State.predictMove(bestSlot, slot, nil)
                            if moved then
                                if log then
                                    pcall(function() log:Info(string.format("Armor Swap: %s was at %.0f%% - spare equipped (%.0f%%)",
                                        def.name or worn.i, worn.d / maxD * 100, bestPct * 100)) end)
                                end
                                task.wait(0.8)
                            end
                        end
                    end
                end
            end
        end)
        if not okL and log then pcall(function() log:Warn("Armor Swap error: " .. tostring(errL)) end) end
        task.wait(0.5)
    end
end)

----------------------------------------------------------------
-- AUTO ARMOR (Vape-style): auto-equip BETTER pieces as you pick them up —
-- tier rank first (starter < leather < copper < chain < iron < gold <
-- diamond < netherite < crystal), then durability, then the enchant
-- tie-break. The worn piece moves back to the bag with the swap, so
-- nothing is lost. Shares the eat-swap guard with the Armor Swap.
----------------------------------------------------------------
local ARMOR_RANK = {
    starter = 1, leather = 2, copper = 3, chain = 4, iron = 5,
    gold = 6, diamond = 7, netherite = 8, crystal = 9,
}
local function armorRankOf(def)
    local m = def.material
    if m and ARMOR_RANK[m] then return ARMOR_RANK[m] end
    if def.tier == "end" then return 9 end
    if def.tier == "mid" then return 5 end
    return 1
end
task.spawn(function()
    while RUNNING do
        local okL, errL = pcall(function()
            if not active("AutoArmor") then return end
            if Eat.swappedFrom ~= nil or Eat.state ~= "idle" then return end -- never fight the eat swap
            for slot = 37, 40 do
                local worn = State.inv[slot]
                local wornDef = worn and Items.Defs[worn.i]
                if worn and wornDef and wornDef.armor and Rules.ARMOR_SLOT[wornDef.armor.slot] == slot then
                    local wornKey = armorRankOf(wornDef) * 1000000
                        + math.floor(((worn.d or 0) / (wornDef.durability or 1)) * 1000)
                        + (worn.e and next(worn.e) ~= nil and 500 or 0)
                    local bestSlot, bestKey, bestName
                    for s = 10, 36 do
                        local e = State.inv[s]
                        if e and e.i then
                            local d2 = Items.Defs[e.i]
                            if d2 and d2.armor and Rules.ARMOR_SLOT[d2.armor.slot] == slot then
                                local key = armorRankOf(d2) * 1000000
                                    + math.floor(((e.d or 0) / (d2.durability or 1)) * 1000)
                                    + (e.e and next(e.e) ~= nil and 500 or 0)
                                if key > wornKey and (not bestKey or key > bestKey) then
                                    bestSlot, bestKey, bestName = s, key, d2.name
                                end
                            end
                        end
                    end
                    if bestSlot then
                        local moved = State.predictMove(bestSlot, slot, nil)
                        if moved then
                            if log then
                                pcall(function() log:Info(string.format("AutoArmor: equipped %s (upgrade)", bestName or "piece")) end)
                            end
                            task.wait(0.8)
                        end
                    end
                end
            end
        end)
        if not okL and log then pcall(function() log:Warn("AutoArmor error: " .. tostring(errL)) end) end
        task.wait(1)
    end
end)


----------------------------------------------------------------
-- Bow Aura (off-hand bow: draw/release with claimed ballistics)
----------------------------------------------------------------
-- Mechanics verified live 2026-12-20:
--   * BowDraw(slot) starts a session; the charge is SERVER-TIMED from the
--     BowDraw arrival (the Drawing attribute is client-writable but
--     validated >= the server draw start — backdating is rejected, zero-
--     claiming fires a min-power arrow that drops into the dirt). Full
--     draw = MaxDrawTicks 20 = exactly 1.0 s. No faster.
--   * BowRelease(lookVector) is the ONLY payload — the direction is fully
--     client-claimed: the shot flies where we say, no camera aiming
--     needed (confirmed: hit at 21 studs with the camera facing away).
--   * Arrow: speed = power * SpeedPerPower (3) studs/tick, Gravity .05,
--     Drag .99 — the release solution compensates drop + target lead.
--   * The bow lives in the OFF-HAND slot so the sword stays equipped: the
--     melee aura and this run at the same time.

local function bowTarget(range)
    if not (Rules and Grid) then return nil end
    local cam = workspace.CurrentCamera
    if not cam then return nil end
    local myHrp = myRoot()
    if not myHrp then return nil end
    local best, bestD
    for _, t in ipairs(auraTargets()) do
        local char = (typeof(t) == "Instance" and t) or (type(t) == "table" and t.c or nil)
        if typeof(char) == "Instance" then
            local ok = pcall(function()
                local hum = char:FindFirstChildOfClass("Humanoid")
                local hrp = char:FindFirstChild("HumanoidRootPart")
                if not (hum and hum.Health > 0 and hrp) then return end
                if char:GetAttribute("VL_VanishHidden") == true then return end
                if char:GetAttribute("Blocking") ~= nil then return end
                local player = Players:GetPlayerFromCharacter(char)
                if player then
                    local gm = player:GetAttribute("GameMode")
                    if gm == "creative" or gm == "spectator" or player:GetAttribute("Vanished") then return end
                    local wl = EZ.Flags.AuraWhitelist
                    if type(wl) == "table" and wl[player.Name] then return end
                    if EZ.Flags.AuraSkipFriends ~= false then
                        local isFriend = false
                        pcall(function() isFriend = player:IsFriendsWith(lp.UserId) == true end)
                        if isFriend then return end
                    end
                elseif not EZ.Flags.AuraMobs then
                    return
                end
                if char:GetAttribute("VL_TrainingOwner") == lp.UserId and not EZ.Flags.AuraAutoDummy then return end
                if inSafeZoneProtected(char, player) then return end
                local d = (hrp.Position - myHrp.Position).Magnitude
                if d < 8 or d > range then return end -- melee aura owns point blank
                if not bestD or d < bestD then
                    best, bestD = { char = char, hrp = hrp, d = d }, d
                end
            end)
        end
    end
    return best
end

-- ballistic release solution: origin -> lead point, drop-compensated
local function bowSolution(target)
    local myR = myRoot()
    if not myR then return nil end
    local origin = (myR.Position + Vector3.new(0, BOW_EYE, 0))
    local vel = target.hrp.AssemblyLinearVelocity or Vector3.zero
    local flat = Vector3.new(vel.X, 0, vel.Z)
    local t = target.d / (3 * 0.97) -- flight ticks estimate at full power
    local aim = target.hrp.Position + flat * (t / 20) * (tonumber(EZ.Flags.BowLead) or 1)
    -- gravity drop grows with square of flight time; dropMul self-corrects
    local drop = 0.5 * 0.05 * t * t * Bow.dropMul
    aim = aim + Vector3.new(0, drop, 0)
    return (aim - origin).Unit
end

task.spawn(function()
    while RUNNING do
        local ok, err = pcall(function()
            if not active("BowAura") then
                if Bow.state ~= "idle" then
                    pcall(function() Net.get("BowCancel"):FireServer() end)
                    Bow.state = "idle"
                end
                return
            end
            if not (Attack and Rules and Grid and Net) then return end
            -- MAIN-hand design: the bow is whatever the selected slot holds
            -- (the off-hand stays free for buff items like the lollipop).
            -- The melee aura stands down while we draw.
            local held = InvState and InvState.held and InvState.held()
            if not (held and held.i and held.i:find("bow")) then
                if Bow.state == "drawing" then
                    pcall(function() Net.get("BowCancel"):FireServer() end)
                    Bow.state = "idle"
                end
                Bow.lastShot = "hold a bow to run the bow aura"
                return
            end
            local now = os.clock()
            if Bow.state == "drawing" then
                if now >= Bow.drawEnd then
                    local target = Bow.target
                    if not (target and target.hrp and target.hrp.Parent) then
                        pcall(function() Net.get("BowCancel"):FireServer() end)
                        Bow.state = "idle"
                        return
                    end
                    local look = bowSolution(target)
                    if look then
                        Net.get("BowRelease"):FireServer(look)
                        Bow.shots = Bow.shots + 1
                        Bow.lastShot = string.format("%s @ %.0f studs", target.char.Name, target.d)
                        if EZ.Flags.BowLog and log then
                            log:Info("Bow: released at " .. Bow.lastShot)
                        end
                    else
                        pcall(function() Net.get("BowCancel"):FireServer() end)
                    end
                    Bow.state = "idle"
                    Bow.nextAt = now + 0.12
                end
                return
            end
            -- state == idle
            if now < (Bow.nextAt or 0) then return end
            if not alive() then return end
            if UseMod and UseMod.isEating and UseMod.isEating() then return end
            -- HOLD-FOOD PAUSE (same rule as the melee aura): never fire
            -- BowDraw while the selected slot holds an edible item
            if EZ.Flags.AuraHoldFoodPause ~= false and InvState and InvState.selected then
                local held = InvState.inv and InvState.inv[InvState.selected]
                local def = held and Items and Items.Defs and Items.Defs[held.i]
                if def and def.food ~= nil then return end
            end
            if lp:GetAttribute("GameMode") == "spectator" then return end
            local target = bowTarget(tonumber(EZ.Flags.BowRange) or 120)
            Bow.target = target
            if not target then return end
            Bow.state = "drawing"
            Bow.drawEnd = now + BOW_DRAW_TIME
            Net.get("BowDraw"):FireServer(InvState.selected)
        end)
        if not ok then
            Bow.lastLoopError = tostring(err)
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

-- Gear ESP: the [BACK] relaunch replicates every character's loadout as
-- server-set attributes — HeldItem / OffItem (item id, "" = empty hand),
-- HeldGlint / OffGlint (enchanted) and ArmorSig, a comma csv of the four worn
-- pieces (helmet, chest, legs, boots) where "-" or an empty entry is an empty
-- slot and a trailing "*" marks an enchanted piece. The game's own
-- CharMesh.armorOf parses it exactly like gearArmorList below. Icons come
-- from Items.Defs[id].icon (rbxassetid image; 9 of 83 defs ship without one —
-- those fall back to a tiny name label). Bots carry the same attributes.
local gearIconCache = {}
local function gearIcon(itemId)
    if type(itemId) ~= "string" or itemId == "" then return nil end
    local cached = gearIconCache[itemId]
    if cached == nil then
        local def = ItemsCfg and ItemsCfg.Defs[itemId]
        cached = (def and type(def.icon) == "string" and def.icon ~= "") and def.icon or false
        gearIconCache[itemId] = cached
    end
    if cached then return cached end
    return nil
end

local function gearArmorList(sig)
    local list = {}
    if type(sig) == "string" then
        for piece in string.gmatch(sig, "([^,]*),") do
            if piece ~= "-" and piece ~= "" then
                local glint = string.sub(piece, -1) == "*"
                if glint then piece = string.sub(piece, 1, -2) end
                list[#list + 1] = { id = piece, glint = glint }
                if #list >= 4 then break end
            end
        end
    end
    return list
end

-- balance formatting with thousands separators ($62,284)
local function fmtMoney(n)
    n = math.floor(n + 0.5)
    local s = tostring(n):reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return "$" .. s
end

local ESP_KINDS = {
    player = { color = Color3.fromRGB(255, 80, 80), hl = Color3.fromRGB(255, 60, 60) },
    safe = { color = Color3.fromRGB(150, 170, 190), hl = Color3.fromRGB(150, 170, 190) },
    friend = { color = Color3.fromRGB(120, 200, 255), hl = Color3.fromRGB(120, 200, 255) },
    bot = { color = Color3.fromRGB(255, 170, 60), hl = Color3.fromRGB(255, 150, 40) },
    mob = { color = Color3.fromRGB(190, 120, 255), hl = Color3.fromRGB(170, 100, 255) },
    drop = { color = Color3.fromRGB(255, 210, 80), hl = Color3.fromRGB(255, 200, 60) },
}
-- Player color override presets (the ESPPlayerColor dropdown)
local ESP_PLAYER_COLORS = {
    Red = Color3.fromRGB(255, 80, 80),
    Orange = Color3.fromRGB(255, 150, 60),
    Gold = Color3.fromRGB(255, 210, 80),
    Green = Color3.fromRGB(120, 220, 120),
    Cyan = Color3.fromRGB(80, 220, 255),
    Blue = Color3.fromRGB(100, 150, 255),
    Purple = Color3.fromRGB(190, 120, 255),
    White = Color3.fromRGB(255, 255, 255),
}
-- the 12 cube edges as corner-index pairs (8 corners, indices 0-7 by
-- (cx,cy,cz) bit layout; pairs differ in exactly one bit)
local CUBE_EDGES = {
    { 0, 1 }, { 1, 3 }, { 3, 2 }, { 2, 0 },
    { 4, 5 }, { 5, 7 }, { 7, 6 }, { 6, 4 },
    { 0, 4 }, { 1, 5 }, { 2, 6 }, { 3, 7 },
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
        -- the 3D cube lines are Drawing objects (no GUI hierarchy) — they
        -- must be removed explicitly or they leak per entity
        if entry.ui.cube then
            for _, line in ipairs(entry.ui.cube) do
                pcall(function() line:Remove() end)
            end
        end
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
                        -- bots idling at spawn / the AFK zone are noise; a bot
                        -- that walks out of the zone shows up again (espUpdate
                        -- drops the entry while it is hidden)
                        local hideSafeBot = spec[3] == "bot" and EZ.Flags.ESPHideSafeBots ~= false
                            and Grid and Grid.inSafeZone(root.Position)
                        if not hideSafeBot then
                            wanted[m] = {
                                kind = spec[3], root = root, dist = (root.Position - origin).Magnitude,
                                name = m.Name, hum = hum,
                            }
                        end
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
    stroke.CornerRadius = UDim.new(0, 3)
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

-- Gear icon widgets, built lazily (drops/mobs never ask for them): held item
-- icon + off-hand icon and the worn armor pieces in ONE tidy row BELOW the
-- info line, centered on the entity column, so nothing overlaps the box, hp
-- bar or labels. Purple ring = enchanted (glint).
local GLINT_COLOR = Color3.fromRGB(200, 120, 255)
local function espGearPool(entry)
    local u = entry.ui
    if entry.gear or not u then return entry.gear end
    local function icon(size)
        local img = Instance.new("ImageLabel")
        img.Name = "GearIcon"
        img.BackgroundTransparency = 0.5
        img.BackgroundColor3 = Color3.fromRGB(10, 10, 14)
        img.BorderSizePixel = 0
        img.Size = UDim2.fromOffset(size, size)
        img.ScaleType = Enum.ScaleType.Fit
        img.ZIndex = 11
        img.Visible = false
        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(0, 4)
        corner.Parent = img
        local stroke = Instance.new("UIStroke")
        stroke.Thickness = 2
        stroke.Color = GLINT_COLOR
        stroke.Enabled = false
        stroke.Parent = img
        img.Parent = u.container
        return img, stroke
    end
    local function fallback()
        local txt = Instance.new("TextLabel")
        txt.BackgroundTransparency = 1
        txt.Font = Enum.Font.Gotham
        txt.TextSize = 9
        txt.TextStrokeTransparency = 0.4
        txt.TextXAlignment = Enum.TextXAlignment.Center
        txt.TextTruncate = Enum.TextTruncate.AtEnd
        txt.TextColor3 = Color3.fromRGB(220, 220, 225)
        txt.ZIndex = 11
        txt.Visible = false
        txt.Parent = u.container
        return txt
    end
    local g = {}
    g.held, g.heldGlint = icon(18)
    g.off, g.offGlint = icon(18)
    g.fallbackH = fallback()
    g.fallbackO = fallback()
    g.armor = {}
    for i = 1, 4 do
        local img, stroke = icon(18)
        g.armor[i] = { img = img, glint = stroke }
    end
    entry.gear = g
    return g
end

-- Combat timer chip (first cell of the gear row while the player is tagged):
-- 38x18 chip, depleting red fill, seconds left. The game tags fighters with
-- a CombatUntil attribute (Character AND Player, GetServerTimeNow clock,
-- refreshed by fighting; a past value = not in combat) — read both, take the
-- fresher one. Duration comes from Config.Lifesteal.CombatTag (20 s).
local COMBAT_TAG_DURATION = 20
pcall(function()
    COMBAT_TAG_DURATION = require(VL.Config.Lifesteal).CombatTag.Duration or COMBAT_TAG_DURATION
end)

local function espCombatPool(entry)
    local u = entry.ui
    if entry.combat or not u then return entry.combat end
    local chip = Instance.new("Frame")
    chip.Name = "CombatChip"
    chip.BackgroundColor3 = Color3.fromRGB(12, 12, 16)
    chip.BackgroundTransparency = 0.25
    chip.BorderSizePixel = 0
    chip.Size = UDim2.fromOffset(38, 18)
    chip.ZIndex = 11
    chip.Visible = false
    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, 4)
    corner.Parent = chip
    local fill = Instance.new("Frame")
    fill.Name = "Fill"
    fill.BackgroundColor3 = Color3.fromRGB(255, 60, 60)
    fill.BorderSizePixel = 0
    fill.Position = UDim2.fromOffset(2, 2)
    fill.Size = UDim2.fromOffset(34, 14)
    fill.ZIndex = 11
    local fillCorner = Instance.new("UICorner")
    fillCorner.CornerRadius = UDim.new(0, 3)
    fillCorner.Parent = fill
    fill.Parent = chip
    local txt = Instance.new("TextLabel")
    txt.Name = "Secs"
    txt.BackgroundTransparency = 1
    txt.Font = Enum.Font.GothamBold
    txt.TextSize = 10
    txt.TextColor3 = Color3.new(1, 1, 1)
    txt.TextStrokeTransparency = 0.4
    txt.TextXAlignment = Enum.TextXAlignment.Center
    txt.Size = UDim2.fromScale(1, 1)
    txt.ZIndex = 12
    txt.Parent = chip
    chip.Parent = u.container
    entry.combat = { chip = chip, fill = fill, txt = txt }
    return entry.combat
end

local function espDrawFrame()
    local cam = workspace.CurrentCamera
    if not cam then return end
    local gui = espGui()
    local camC = cam.CFrame
    local gh = EZ.Flags.ESPGear ~= false
    local ga = EZ.Flags.ESPGearArmor ~= false
    local gc = EZ.Flags.ESPCombat ~= false
    local nowS = workspace:GetServerTimeNow()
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
            local corners
            if EZ.Flags.ESP3DBoxes then corners = {} end
            local ci = 0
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
                        if corners then
                            ci = ci + 1
                            corners[ci] = { x = v.X, y = v.Y }
                        end
                    end
                end
            end
            entry._dc = { cam = camC, pos = pos, minX = minX, minY = minY, maxX = maxX, maxY = maxY, on = onScreen, corners = corners }
        end
        if not onScreen then
            if entry.ui and entry.ui.container.Visible then
                entry.ui.container.Visible = false
                entry._lw = nil -- stale cache would suppress the redraw
            end
            if entry.ui and entry.ui.cube then
                for _, line in ipairs(entry.ui.cube) do
                    if line.Visible then line.Visible = false end
                end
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
        -- Player color override (Vape-style Player Color setting): when set,
        -- player-kind boxes use the chosen color instead of the default red.
        if entry.kind == "player" or entry.kind == "safe" or entry.kind == "friend" then
            local pc = EZ.Flags.ESPPlayerColor
            if pc and pc ~= "Default" then
                local mapped = ESP_PLAYER_COLORS[pc]
                if mapped then col = mapped end
            end
        end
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
            if entry.player and EZ.Flags.ESPMoney ~= false then
                local money = entry.player:GetAttribute("Money")
                if type(money) == "number" then
                    table.insert(parts, fmtMoney(money))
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
        -- gear data (players + bots): server-replicated loadout attributes
        local isGearKind = entry.kind == "player" or entry.kind == "safe" or entry.kind == "friend" or entry.kind == "bot"
        local heldId, offId, sig, heldGlint, offGlint = "", "", "", false, false
        local cbOn, cbSecs, cbFrac = false, 0, 0
        if isGearKind and (gh or ga or gc) and entry.model then
            heldId = entry.model:GetAttribute("HeldItem") or ""
            offId = entry.model:GetAttribute("OffItem") or ""
            sig = entry.model:GetAttribute("ArmorSig") or ""
            heldGlint = entry.model:GetAttribute("HeldGlint") == true
            offGlint = entry.model:GetAttribute("OffGlint") == true
            if gc then
                local cuChar = entry.model:GetAttribute("CombatUntil")
                local cuPl = entry.player and entry.player:GetAttribute("CombatUntil") or nil
                local left = math.max(cuChar or 0, cuPl or 0) - nowS
                if left > 0 then
                    cbOn = true
                    cbSecs = math.ceil(left)
                    cbFrac = math.clamp(left / COMBAT_TAG_DURATION, 0, 1)
                end
            end
        end
        -- write-skip: a pixel-identical box with identical text costs zero
        -- property writes — the expensive part of this loop
        local rx, ry = math.floor(minX + 0.5), math.floor(minY + 0.5)
        local rw, rh = math.floor(w + 0.5), math.floor(h + 0.5)
        local lw = entry._lw
        if not lw or lw.x ~= rx or lw.y ~= ry or lw.w ~= rw or lw.h ~= rh
            or lw.col ~= col or lw.frac ~= frac or lw.hpt ~= hpText
            or lw.info ~= infoText or lw.name ~= nameText
            or lw.held ~= heldId or lw.off ~= offId or lw.sig ~= sig
            or lw.gh ~= gh or lw.ga ~= ga
            or lw.cbOn ~= cbOn or lw.cb ~= cbSecs then
            u.container.Visible = true
            u.box.Position = UDim2.fromOffset(minX, minY)
            u.box.Size = UDim2.fromOffset(w, h)
            u.stroke.Color = col
            -- 3D wireframe cube (optional): 12 Drawing lines between the 8
            -- projected corners, updated only when this block runs
            local corners3d = cache and cache.corners
            if EZ.Flags.ESP3DBoxes and corners3d then
                local cube = u.cube
                if not cube then
                    cube = {}
                    for i = 1, 12 do
                        local line = Drawing.new("Line")
                        line.Thickness = 1.5
                        line.Transparency = 0.85
                        line.Visible = false
                        cube[i] = line
                    end
                    u.cube = cube
                end
                for i, e in ipairs(CUBE_EDGES) do
                    local a, b = corners3d[e[1] + 1], corners3d[e[2] + 1]
                    local line = cube[i]
                    if a and b and line then
                        line.From = Vector2.new(a.x, a.y)
                        line.To = Vector2.new(b.x, b.y)
                        line.Color = col
                        line.Visible = true
                    end
                end
            elseif u.cube then
                for _, line in ipairs(u.cube) do line.Visible = false end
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
            -- gear icons: ONE centered row below the info line — combat
            -- timer chip, held, off-hand, then the worn armor pieces
            local g = entry.gear
            if isGearKind and (gh or ga or gc) then
                g = espGearPool(entry)
            elseif g then
                -- every gear-related toggle now off: clear the row once
                g.held.Visible = false
                g.off.Visible = false
                g.fallbackH.Visible = false
                g.fallbackO.Visible = false
                for i = 1, 4 do g.armor[i].img.Visible = false end
                g = nil
            end
            if entry.combat and not (gc and cbOn) then
                entry.combat.chip.Visible = false
            end
            if g then
                if entry._sig ~= sig then
                    entry._sig = sig
                    entry._armor = gearArmorList(sig)
                end
                g.held.Visible = false
                g.off.Visible = false
                g.fallbackH.Visible = false
                g.fallbackO.Visible = false
                for i = 1, 4 do g.armor[i].img.Visible = false end
                local cells = {}
                if cbOn then
                    local cb = espCombatPool(entry)
                    cells[#cells + 1] = { combat = cb, frac = cbFrac, secs = cbSecs }
                end
                if gh and heldId ~= "" then
                    local asset = gearIcon(heldId)
                    if asset then
                        cells[#cells + 1] = { img = g.held, stroke = g.heldGlint, asset = asset, glint = heldGlint }
                    else
                        local def = ItemsCfg and ItemsCfg.Defs[heldId]
                        cells[#cells + 1] = { txt = g.fallbackH, text = (def and def.name) or heldId }
                    end
                end
                if gh and offId ~= "" then
                    local asset = gearIcon(offId)
                    if asset then
                        cells[#cells + 1] = { img = g.off, stroke = g.offGlint, asset = asset, glint = offGlint }
                    else
                        local def = ItemsCfg and ItemsCfg.Defs[offId]
                        cells[#cells + 1] = { txt = g.fallbackO, text = (def and def.name) or offId }
                    end
                end
                local handCount = #cells
                if ga and entry._armor then
                    for i = 1, 4 do
                        local piece = entry._armor[i]
                        if piece then
                            local asset = gearIcon(piece.id)
                            if asset then
                                cells[#cells + 1] = { img = g.armor[i].img, stroke = g.armor[i].glint, asset = asset, glint = piece.glint }
                            end
                        end
                    end
                end
                if #cells > 0 then
                    local ICON, GAP, GROUP, TXTW, CBW = 18, 3, 9, 46, 38
                    local total = 0
                    for i, cell in ipairs(cells) do
                        total = total + (cell.combat and CBW or (cell.txt and TXTW or ICON))
                        if i < #cells then
                            total = total + (i == handCount and GROUP or GAP)
                        end
                    end
                    local x = (minX + maxX) / 2 - total / 2
                    local y = minY + h + 15
                    for i, cell in ipairs(cells) do
                        local cw = cell.combat and CBW or (cell.txt and TXTW or ICON)
                        if cell.combat then
                            local cb = cell.combat
                            cb.chip.Visible = true
                            cb.chip.Position = UDim2.fromOffset(x, y)
                            cb.fill.Size = UDim2.fromOffset(math.max(3, math.floor(34 * cell.frac + 0.5)), 14)
                            cb.txt.Text = tostring(cell.secs) .. "s"
                        elseif cell.txt then
                            cell.txt.Visible = true
                            cell.txt.Text = cell.text
                            cell.txt.Position = UDim2.fromOffset(x, y + 3)
                            cell.txt.Size = UDim2.fromOffset(cw, 12)
                        else
                            cell.img.Visible = true
                            cell.img.Image = cell.asset
                            cell.img.Position = UDim2.fromOffset(x, y)
                            cell.img.Size = UDim2.fromOffset(ICON, ICON)
                            cell.stroke.Enabled = cell.glint == true
                        end
                        if i < #cells then
                            x = x + cw + (i == handCount and GROUP or GAP)
                        end
                    end
                end
            end
            entry._lw = { x = rx, y = ry, w = rw, h = rh, col = col, frac = frac,
                hpt = hpText, info = infoText, name = nameText,
                held = heldId, off = offId, sig = sig, gh = gh, ga = ga,
                cbOn = cbOn, cb = cbSecs }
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
            line = Drawing.new("Line")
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

----------------------------------------------------------------
-- RADAR (minimap): a circle in the top-right corner with a dot per
-- entity in 250 studs (players red, bots orange, mobs purple). Up =
-- north, right = east. 20 dots max, pooled.
----------------------------------------------------------------
do
    local radarCircle, radarDots = nil, {}
    track(RunService.RenderStepped:Connect(function()
        local show = EZ.Flags.ESPRadar ~= false
        local cam = workspace.CurrentCamera
        local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
        if not (show and cam and myHrp) then
            if radarCircle and radarCircle.Visible then radarCircle.Visible = false end
            for _, d in ipairs(radarDots) do
                if d.Visible then d.Visible = false end
            end
            return
        end
        local vp = cam.ViewportSize
        local rx, ry = vp.X - 92, 132
        local range = 250
        if not radarCircle then
            radarCircle = Drawing.new("Circle")
            radarCircle.Thickness = 1
            radarCircle.Radius = 74
            radarCircle.Filled = false
            radarCircle.NumSides = 32
            radarCircle.Color = Color3.fromRGB(200, 200, 210)
            radarCircle.Transparency = 0.55
        end
        radarCircle.Position = Vector2.new(rx, ry)
        radarCircle.Visible = true
        local dots = {}
        for _, entry in pairs(ESPState.entries) do
            if entry.kind ~= "drop" and entry.root and entry.root.Parent then
                local off = entry.root.Position - myHrp.Position
                local flat = Vector3.new(off.X, 0, off.Z)
                local dist = flat.Magnitude
                if dist < range then
                    local ang = math.atan2(off.X, -off.Z)
                    local r = (dist / range) * 70
                    dots[#dots + 1] = { x = rx + math.sin(ang) * r, y = ry - math.cos(ang) * r,
                        col = ESP_KINDS[entry.kind].color }
                end
            end
        end
        local n = math.min(20, #dots)
        for i = 1, n do
            local d = radarDots[i]
            if not d then
                d = Drawing.new("FilledCircle")
                d.Radius = 3
                d.NumSides = 8
                d.Filled = true
                d.Visible = false
                radarDots[i] = d
            end
            d.Position = Vector2.new(dots[i].x, dots[i].y)
            d.Color = dots[i].col
            d.Visible = true
        end
        for i = n + 1, #radarDots do
            if radarDots[i].Visible then radarDots[i].Visible = false end
        end
    end))
end

----------------------------------------------------------------
-- ARROWS (off-screen indicators): for the nearest 8 entities whose boxes
-- are off-screen, draw a triangle at the screen edge pointing toward them,
-- colored by the entity color. Triangles are pooled, created on demand.
----------------------------------------------------------------
do
    local arrowPool = {}
    track(RunService.RenderStepped:Connect(function()
        local show = EZ.Flags.ESPArrows ~= false
        local cam = workspace.CurrentCamera
        if not (show and cam) then
            for _, t in ipairs(arrowPool) do
                if t.Visible then t.Visible = false end
            end
            return
        end
        local vp = cam.ViewportSize
        local cx, cy = vp.X / 2, vp.Y / 2
        local edge = math.min(vp.X, vp.Y) / 2 - 46
        local list = {}
        for _, entry in pairs(ESPState.entries) do
            if entry.kind ~= "drop" and entry.root and entry.root.Parent then
                local dc = entry._dc
                if not (dc and dc.on) then
                    local pos = entry.root.Position
                    local v = cam:WorldToViewportPoint(pos)
                    if v.Z > 0 then
                        local dx, dy = v.X - cx, v.Y - cy
                        local dist = math.sqrt(dx * dx + dy * dy)
                        if dist > 70 then
                            list[#list + 1] = { dx = dx / dist, dy = dy / dist, dist = dist,
                                col = ESP_KINDS[entry.kind].color }
                        end
                    end
                end
            end
        end
        table.sort(list, function(a, b) return a.dist < b.dist end)
        for i = 1, 8 do
            local e = list[i]
            if not e then
                local t = arrowPool[i]
                if t and t.Visible then t.Visible = false end
            else
                local t = arrowPool[i]
                if not t then
                    t = Drawing.new("Triangle")
                    t.Filled = true
                    t.Transparency = 0.75
                    t.Thickness = 1
                    t.Visible = false
                    arrowPool[i] = t
                end
                local tipX, tipY = cx + e.dx * edge, cy + e.dy * edge
                local baseX, baseY = tipX - e.dx * 14, tipY - e.dy * 14
                local perpX, perpY = -e.dy, e.dx
                t.PointA = Vector2.new(tipX, tipY)
                t.PointB = Vector2.new(baseX + perpX * 8, baseY + perpY * 8)
                t.PointC = Vector2.new(baseX - perpX * 8, baseY - perpY * 8)
                t.Color = e.col
                t.Visible = true
            end
        end
    end))
end

-- ESP UI
local secEsp = TabESP:AddSection("Entities")
secEsp:AddToggle("ESPPlayers", {
    Text = "Players",
    Default = true,
    Tooltip = "Box + label on every player. Players inside the safe zone render gray, whitelisted / Roblox friends render blue.",
})
secEsp:AddToggle("ESPBots", {
    Text = "Training bots",
    Default = true,
    Tooltip = "Orange box + hp on the map's training bots.",
})
secEsp:AddToggle("ESPHideSafeBots", {
    Text = "Hide bots inside the safe zone",
    Default = true,
    Tooltip = "Bots idling at spawn / the AFK zone are skipped — they are not a threat there. A bot that walks out of the safe zone appears again automatically.",
})
secEsp:AddToggle("ESPMobs", {
    Text = "Mobs",
    Default = true,
    Tooltip = "Purple box + hp on mobs.",
})
secEsp:AddToggle("ESPDrops", {
    Text = "Drops on the ground",
    Default = true,
    Tooltip = "Gold label with the item name, stack count and a ✨ marker for enchanted (glint) items.",
})
local secEspStyle = TabESP:AddSection("Box style")
secEspStyle:AddDropdown("ESPPlayerColor", {
    Text = "Player color",
    Values = { "Default", "Red", "Orange", "Gold", "Green", "Cyan", "Blue", "Purple", "White" },
    Default = "Default",
    Tooltip = "Overrides the box color for player entities. Safe-zone players stay gray and friends stay blue regardless.",
})
secEspStyle:AddToggle("ESP3DBoxes", {
    Text = "3D boxes (wireframe cube)",
    Default = false,
    Tooltip = "Renders a 3D wireframe cube around each entity instead of the flat 2D box. 12 lines per entity — noticeably heavier on the renderer, off by default.",
})
secEspStyle:AddToggle("ESPRadar", {
    Text = "Radar (top-right minimap)",
    Default = false,
    Tooltip = "A small minimap circle in the top-right corner: every entity in 250 studs is a colored dot (players red, bots orange, mobs purple). Up = north, right = east. 20 dots max.",
})
secEspStyle:AddSlider("ESPDistance", {
    Text = "Show within",
    Min = 50, Max = 1200, Default = 250, Increment = 10, Suffix = " studs",
})
secEspStyle:AddToggle("BodyFill", {
    Text = "Body fill (per body part, no cap)",
    Default = true,
    Tooltip = "Draws a translucent colored square over every body part — head, torso, arms, legs — so the fill follows the body instead of one big rectangle. Drawn with the Drawing API, which has no engine cap: EVERY target in range gets it (Roblox Highlights cap at ~31, which is why this is drawn instead).",
})
secEspStyle:AddToggle("ESPDistanceOn", {
    Text = "Show distance (studs)",
    Default = true,
})
local secEspInfo = TabESP:AddSection("Info")
secEspInfo:AddToggle("ESPStats", {
    Text = "Hearts / kills / money",
    Default = true,
})
secEspInfo:AddToggle("ESPGear", {
    Text = "Gear icons (held + off-hand)",
    Default = true,
    Tooltip = "Held item icon and off-hand icon in the gear row under the box. Purple ring = enchanted (glint). Reads the server-replicated HeldItem / OffItem attributes — the same data the game's own renderer uses.",
})
secEspInfo:AddToggle("ESPGearArmor", {
    Text = "Armor icons (in the gear row)",
    Default = true,
    Tooltip = "Worn armor icons in the gear row under the box, helmet to boots, read from the server's ArmorSig attribute. Purple ring = enchanted piece.",
})
secEspInfo:AddToggle("ESPCombat", {
    Text = "Combat timer on players",
    Default = true,
    Tooltip = "A depleting red chip in the gear row shows how many seconds a player stays combat-tagged (the 20s tag that blocks safe-zone entry, refreshed by fighting). Reads the server's CombatUntil attribute.",
})
local secEspHud = TabESP:AddSection("HUD")
secEspHud:AddToggle("ESPMoney", {
    Text = "Show money on players",
    Default = true,
    Tooltip = "Appends the player's balance to the info line (read from the server-replicated Money attribute — the same number the scoreboard's Balance line shows).",
})
secEspHud:AddToggle("ESPArmorStatus", {
    Text = "Armor status (HUD)",
    Default = true,
    Tooltip = "Your 4 worn pieces with live durability bars above the hotbar — the Vape ArmorStatus look. Updates every second from your real inventory durability, color-coded green to red. Drag the panel to move it.",
})
secEspHud:AddToggle("ReachDisplay", {
    Text = "Reach display (last swing)",
    Default = true,
    Tooltip = "Shows the distance of your last landed swing under the crosshair — manual attacks and aura swings both.",
})
secEspHud:AddToggle("TargetInfoCard", {
    Text = "Target info card (top right)",
    Default = true,
    Tooltip = "A moveable card tracking the last player you HIT: health bar, distance, and how many food items they have eaten. Falls to the next-most-recent hit when they die or reach the safe zone. Drag it to move it.",
})
secEspHud:AddToggle("ESPTracers", {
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

----------------------------------------------------------------
-- TARGET INFO CARD (Vape-style Target Info): a moveable card in the top
-- right that tracks the last player you HIT — health bar, distance, and
-- how many food items they have eaten (counted from the server's
-- replicated Eating flag). The card falls through the hit ring to the
-- next-most-recent hit while the current one is dead or safe-zone
-- protected, and hides when nobody qualifies.
----------------------------------------------------------------
do
    local cardGui, card
    local hitRing = {}   -- newest first: { name, userId }
    local eatCounts = {} -- name -> bite sessions observed
    local eatSeen = {}   -- name -> last Eating state
    local function buildCard()
        if cardGui and cardGui.Parent then return end
        for _, root in ipairs({ lp:FindFirstChildOfClass("PlayerGui"), gethui() }) do
            if root then
                for _, g in ipairs(root:GetChildren()) do
                    if g.Name == "LS_TargetCard" then pcall(function() g:Destroy() end) end
                end
            end
        end
        cardGui = Instance.new("ScreenGui")
        cardGui.Name = "LS_TargetCard"
        cardGui.ResetOnSpawn = false
        cardGui.IgnoreGuiInset = true
        cardGui.DisplayOrder = 997
        cardGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
        card = Instance.new("Frame")
        card.Name = "Card"
        card.AnchorPoint = Vector2.new(1, 0)
        card.Position = UDim2.new(1, -12, 0, 60)
        local savedPos = tostring(EZ.Flags.TargetHUDPos or "")
        if savedPos ~= "" then
            local c = {}
            for num in string.gmatch(savedPos, "([^,]+)") do c[#c + 1] = tonumber(num) end
            if #c == 4 and c[1] and c[2] and c[3] and c[4] then
                card.Position = UDim2.new(c[1], c[2], c[3], c[4])
                card.AnchorPoint = Vector2.new(0, 0)
            end
        end
        card.Size = UDim2.new(0, 190, 0, 66)
        card.BackgroundColor3 = Color3.fromRGB(14, 14, 20)
        card.BackgroundTransparency = 0.25
        card.BorderSizePixel = 0
        card.Active = true
        card.Parent = cardGui
        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(0, 6)
        corner.Parent = card
        local stroke = Instance.new("UIStroke")
        stroke.Color = Color3.fromRGB(60, 60, 80)
        stroke.Parent = card
        local title = Instance.new("TextLabel")
        title.Name = "Title"
        title.Position = UDim2.new(0, 8, 0, 4)
        title.Size = UDim2.new(1, -16, 0, 16)
        title.BackgroundTransparency = 1
        title.Font = Enum.Font.GothamBold
        title.TextSize = 13
        title.TextColor3 = Color3.fromRGB(255, 220, 120)
        title.TextXAlignment = Enum.TextXAlignment.Left
        title.TextTruncate = Enum.TextTruncate.AtEnd
        title.Text = ""
        title.Parent = card
        local hpBar = Instance.new("Frame")
        hpBar.Name = "HpBg"
        hpBar.Position = UDim2.new(0, 8, 0, 24)
        hpBar.Size = UDim2.new(1, -16, 0, 6)
        hpBar.BackgroundColor3 = Color3.fromRGB(30, 30, 36)
        hpBar.BorderSizePixel = 0
        hpBar.Parent = card
        local hpFill = Instance.new("Frame")
        hpFill.Name = "HpFill"
        hpFill.Size = UDim2.fromScale(1, 1)
        hpFill.BackgroundColor3 = Color3.fromRGB(230, 90, 70)
        hpFill.BorderSizePixel = 0
        hpFill.Parent = hpBar
        local hpText = Instance.new("TextLabel")
        hpText.Name = "HpText"
        hpText.Position = UDim2.new(0, 8, 0, 32)
        hpText.Size = UDim2.new(1, -16, 0, 14)
        hpText.BackgroundTransparency = 1
        hpText.Font = Enum.Font.Gotham
        hpText.TextSize = 12
        hpText.TextColor3 = Color3.fromRGB(230, 230, 235)
        hpText.TextXAlignment = Enum.TextXAlignment.Left
        hpText.Text = ""
        hpText.Parent = card
        local foodText = Instance.new("TextLabel")
        foodText.Name = "FoodText"
        foodText.Position = UDim2.new(0, 8, 0, 46)
        foodText.Size = UDim2.new(1, -16, 0, 14)
        foodText.BackgroundTransparency = 1
        foodText.Font = Enum.Font.Gotham
        foodText.TextSize = 12
        foodText.TextColor3 = Color3.fromRGB(200, 200, 210)
        foodText.TextXAlignment = Enum.TextXAlignment.Left
        foodText.Text = ""
        foodText.Parent = card
        -- drag wiring: the position persists in TargetHUDPos
        local dragging, dragStart, startPos
        local dragUIS = game:GetService("UserInputService")
        card.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 then
                dragging = true
                dragStart = input.Position
                startPos = card.Position
            end
        end)
        track(dragUIS.InputChanged:Connect(function(input)
            if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
                local delta = input.Position - dragStart
                card.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X,
                    startPos.Y.Scale, startPos.Y.Offset + delta.Y)
            end
        end))
        track(dragUIS.InputEnded:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 and dragging then
                dragging = false
                EZ.Flags.TargetHUDPos = string.format("%.3f,%d,%.3f,%d",
                    card.Position.X.Scale, card.Position.X.Offset,
                    card.Position.Y.Scale, card.Position.Y.Offset)
            end
        end))
        local pg = lp:FindFirstChildOfClass("PlayerGui")
        if not pg then pcall(function() pg = gethui() end) end
        if pg then cardGui.Parent = pg end
    end
    -- hit ring: every landed swing on a PLAYER pushes them to the front
    if HitConfirm then
        track(HitConfirm.OnClientEvent:Connect(function(char)
            if typeof(char) ~= "Instance" then return end
            local p = Players:GetPlayerFromCharacter(char)
            if not p then return end
            if hitRing[1] and hitRing[1].name == p.Name then return end
            for i, e in ipairs(hitRing) do
                if e.name == p.Name then table.remove(hitRing, i) break end
            end
            table.insert(hitRing, 1, { name = p.Name, userId = p.UserId })
            if #hitRing > 8 then table.remove(hitRing) end
        end))
    end
    -- card update: walk the ring, show the first hit player who is alive
    -- and not safe-zone protected; count their bite sessions live
    task.spawn(function()
        while RUNNING do
            pcall(function()
                local show = EZ.Flags.TargetInfoCard ~= false
                if show and (not cardGui or not cardGui.Parent) then buildCard() end
                if not (show and cardGui and cardGui.Parent) then return end
                local pick, pickHp, pickMax, pickDist
                for _, e in ipairs(hitRing) do
                    local p = Players:FindFirstChild(e.name)
                    local ch = p and p.Character
                    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
                    local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
                    if p and ch and hum and hum.Health > 0 and hrp then
                        local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
                        local protected = (Grid and Grid.inSafeZone) and Grid.inSafeZone(hrp.Position) or false
                        if not protected then
                            pick, pickHp, pickMax = p, hum.Health, hum.MaxHealth
                            pickDist = myHrp and (hrp.Position - myHrp.Position).Magnitude or 0
                            break
                        end
                    end
                end
                if pick then
                    local ch = pick.Character
                    local eating = ch and ch:GetAttribute("Eating") == true
                    if eatSeen[pick.Name] == false and eating then
                        eatCounts[pick.Name] = (eatCounts[pick.Name] or 0) + 1
                    end
                    eatSeen[pick.Name] = eating
                    card.Title.Text = pick.Name
                    local f = math.clamp(pickHp / math.max(1, pickMax), 0, 1)
                    card.HpFill.Size = UDim2.fromScale(f, 1)
                    card.HpFill.BackgroundColor3 = Color3.fromRGB(
                        math.floor(230 - 150 * f), math.floor(90 + 150 * f), 70)
                    card.HpText.Text = string.format("%d/%d hp · %d studs",
                        math.floor(pickHp + 0.5), math.floor(pickMax + 0.5),
                        math.floor(pickDist + 0.5))
                    card.FoodText.Text = "food eaten: " .. (eatCounts[pick.Name] or 0)
                    card.Visible = true
                else
                    card.Visible = false
                end
            end)
            task.wait(0.5)
        end
        pcall(function() if cardGui then cardGui:Destroy() end end)
    end)
end
----------------------------------------------------------------
-- ARMOR STATUS + REACH DISPLAY (manual-combat HUD, Vape-style): the 4 worn
-- pieces with live durability bars above the hotbar (icons from
-- Items.Defs[id].icon — the same art the gear ESP uses), and the last
-- landed swing's distance under the crosshair (manual attacks AND aura
-- swings both — every HitConfirm echo carries the victim).
----------------------------------------------------------------
do
    local hudGui, armorSlots, reachLabel
    local function buildHud()
        if hudGui and hudGui.Parent then return end
        for _, root in ipairs({ lp:FindFirstChildOfClass("PlayerGui"), gethui() }) do
            if root then
                for _, g in ipairs(root:GetChildren()) do
                    if g.Name == "LS_CombatHUD" then pcall(function() g:Destroy() end) end
                end
            end
        end
        hudGui = Instance.new("ScreenGui")
        hudGui.Name = "LS_CombatHUD"
        hudGui.ResetOnSpawn = false
        hudGui.IgnoreGuiInset = true
        hudGui.DisplayOrder = 998
        hudGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
        local panel = Instance.new("Frame")
        panel.Name = "ArmorPanel"
        panel.AnchorPoint = Vector2.new(0.5, 1)
        -- position persists: the user drags the panel, the final spot is
        -- saved into the ArmorHUDPos flag and restored on every load
        local px
        local savedPos = tostring(EZ.Flags.ArmorHUDPos or "")
        if savedPos ~= "" then
            local c = {}
            for num in string.gmatch(savedPos, "([^,]+)") do c[#c + 1] = tonumber(num) end
            if #c == 4 and c[1] and c[2] and c[3] and c[4] then
                px = UDim2.new(c[1], c[2], c[3], c[4])
            end
        end
        panel.Position = px or UDim2.new(0.5, 0, 1, -68)
        panel.Size = UDim2.new(0, 100, 0, 28)
        panel.BackgroundTransparency = 1
        panel.Active = true
        panel.Parent = hudGui
        armorSlots = {}
        for i = 1, 4 do
            local holder = Instance.new("Frame")
            holder.Name = "Piece" .. i
            holder.Position = UDim2.new(0, (i - 1) * 26, 0, 0)
            holder.Size = UDim2.new(0, 22, 0, 27)
            holder.BackgroundTransparency = 1
            holder.Parent = panel
            local icon = Instance.new("ImageLabel")
            icon.Name = "Icon"
            icon.Size = UDim2.new(0, 22, 0, 22)
            icon.BackgroundTransparency = 0.5
            icon.BackgroundColor3 = Color3.fromRGB(10, 10, 14)
            icon.BorderSizePixel = 0
            icon.ScaleType = Enum.ScaleType.Fit
            icon.ZIndex = 2
            icon.Visible = false
            local corner = Instance.new("UICorner")
            corner.CornerRadius = UDim.new(0, 4)
            corner.Parent = icon
            icon.Parent = holder
            local bar = Instance.new("Frame")
            bar.Name = "BarBg"
            bar.Position = UDim2.new(0, 0, 0, 24)
            bar.Size = UDim2.new(0, 22, 0, 3)
            bar.BackgroundColor3 = Color3.fromRGB(30, 30, 36)
            bar.BorderSizePixel = 0
            bar.Parent = holder
            local fill = Instance.new("Frame")
            fill.Name = "Fill"
            fill.Size = UDim2.fromScale(1, 1)
            fill.BackgroundColor3 = Color3.fromRGB(120, 220, 120)
            fill.BorderSizePixel = 0
            fill.Parent = bar
            armorSlots[i] = { icon = icon, fill = fill }
        end
        reachLabel = Instance.new("TextLabel")
        reachLabel.Name = "ReachLabel"
        reachLabel.AnchorPoint = Vector2.new(0.5, 0)
        reachLabel.Position = UDim2.new(0.5, 0, 0.5, 80)
        reachLabel.Size = UDim2.new(0, 200, 0, 14)
        reachLabel.BackgroundTransparency = 1
        reachLabel.Font = Enum.Font.Gotham
        reachLabel.TextSize = 12
        reachLabel.TextColor3 = Color3.fromRGB(200, 200, 210)
        reachLabel.TextStrokeTransparency = 0.5
        reachLabel.Text = ""
        reachLabel.Visible = false
        reachLabel.Parent = hudGui
        -- drag wiring: grab the panel with the mouse to move it anywhere;
        -- the final position is written into the ArmorHUDPos flag so it
        -- survives reloads (and the user's SaveManager config)
        local dragging, dragStart, startPos
        local dragUIS = game:GetService("UserInputService")
        panel.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 then
                dragging = true
                dragStart = input.Position
                startPos = panel.Position
            end
        end)
        track(dragUIS.InputChanged:Connect(function(input)
            if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
                local delta = input.Position - dragStart
                panel.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X,
                    startPos.Y.Scale, startPos.Y.Offset + delta.Y)
            end
        end))
        track(dragUIS.InputEnded:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 and dragging then
                dragging = false
                EZ.Flags.ArmorHUDPos = string.format("%.3f,%d,%.3f,%d",
                    panel.Position.X.Scale, panel.Position.X.Offset,
                    panel.Position.Y.Scale, panel.Position.Y.Offset)
            end
        end))
        local pg = lp:FindFirstChildOfClass("PlayerGui")
        if not pg then pcall(function() pg = gethui() end) end
        if pg then hudGui.Parent = pg end
    end
    -- armor refresh: 1 Hz over the REAL inventory durability
    task.spawn(function()
        while RUNNING do
            pcall(function()
                local showArmor = EZ.Flags.ESPArmorStatus ~= false
                local showReach = EZ.Flags.ReachDisplay ~= false
                if (showArmor or showReach) and (not hudGui or not hudGui.Parent) then buildHud() end
                if hudGui and hudGui.Parent then
                    hudGui.ArmorPanel.Visible = showArmor
                    if showArmor and State and State.inv then
                        for i = 1, 4 do
                            local s = armorSlots[i]
                            local e = State.inv[36 + i] -- 37..40 = head/chest/legs/feet
                            local def = e and e.i and ItemsCfg and ItemsCfg.Defs[e.i]
                            if e and e.i and def then
                                s.icon.Visible = true
                                s.icon.Image = def.icon or ""
                                local max = tonumber(def.durability) or 0
                                local dur = tonumber(e.d)
                                if max > 0 and dur then
                                    local f = math.clamp(dur / max, 0, 1)
                                    s.fill.Size = UDim2.fromScale(f, 1)
                                    s.fill.BackgroundColor3 = Color3.fromRGB(
                                        math.floor(230 - 150 * f), math.floor(90 + 150 * f), 70)
                                    s.fill.Visible = true
                                else
                                    s.fill.Visible = false
                                end
                            else
                                s.icon.Visible = false
                                s.fill.Visible = false
                            end
                        end
                    end
                end
            end)
            task.wait(1)
        end
        pcall(function() if hudGui then hudGui:Destroy() end end)
    end)
    if HitConfirm then
        track(HitConfirm.OnClientEvent:Connect(function(char)
            if EZ.Flags.ReachDisplay == false then return end
            if typeof(char) ~= "Instance" or not char.Parent then return end
            local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
            local theirHrp = char:FindFirstChild("HumanoidRootPart")
            if not (myHrp and theirHrp) then return end
            buildHud()
            if reachLabel then
                reachLabel.Text = string.format("%.1f studs", (theirHrp.Position - myHrp.Position).Magnitude)
                reachLabel.Visible = true
            end
        end))
    end
end

-- STREAMER PRIVACY (2026-12-27): hides the local player's name everywhere the
-- game renders it and brands the replacement "EZ HUB EXCLUSIVE". The
-- scoreboard sidebar "Player:" line (plain + RichText variants) is rewritten
-- and given a left-to-right rainbow UIGradient; the "Clan:" line gets the
-- same treatment once a real clan exists ("Clan: none" is left alone). Chat
-- kill messages (killer or victim) keep their colors — only the name
-- substring is swapped, so the line stays readable. Any other PlayerGui
-- label carrying the name is masked too. Watched labels re-mask instantly on
-- rewrite (GetPropertyChangedSignal) and a 1 Hz sweep catches new labels.
-- Only rendered text is touched — leaderstats, attributes and remotes keep
-- the real name. Roblox's core PlayerList is disabled by the game itself.
local Privacy = {
    on = false,
    conns = {},
    watched = {},
    TEXT = "EZ HUB EXCLUSIVE",
    RAINBOW = ColorSequence.new({
        ColorSequenceKeypoint.new(0.00, Color3.fromRGB(255, 40, 40)),
        ColorSequenceKeypoint.new(0.17, Color3.fromRGB(255, 160, 0)),
        ColorSequenceKeypoint.new(0.33, Color3.fromRGB(255, 255, 60)),
        ColorSequenceKeypoint.new(0.50, Color3.fromRGB(0, 255, 90)),
        ColorSequenceKeypoint.new(0.67, Color3.fromRGB(0, 190, 255)),
        ColorSequenceKeypoint.new(0.83, Color3.fromRGB(150, 90, 255)),
        ColorSequenceKeypoint.new(1.00, Color3.fromRGB(255, 60, 255)),
    }),
}

function Privacy.stripTags(s)
    return (string.gsub(s, "<[^>]*>", ""))
end

-- returns masked text, isSidebarLine (rainbow)
function Privacy.mask(text)
    if type(text) ~= "string" then return nil, false end
    local stripped = Privacy.stripTags(text)
    local prefix = string.match(stripped, "^(Player:%s*)")
    if prefix then
        return prefix .. Privacy.TEXT, true
    end
    local clanValue = string.match(stripped, "^Clan:%s*(.+)$")
    if clanValue and clanValue ~= "none" and clanValue ~= "" then
        return "Clan: " .. Privacy.TEXT, true
    end
    local out = text
    local names = { lp.Name }
    if lp.DisplayName and lp.DisplayName ~= lp.Name then names[2] = lp.DisplayName end
    for _, name in ipairs(names) do
        local esc = name:gsub("(%W)", "%%%1")
        out = out:gsub("<font color=\"([^\"]*)\">" .. esc .. "</font>",
            "<font color=\"%1\">" .. Privacy.TEXT .. "</font>")
        out = out:gsub(esc, Privacy.TEXT)
    end
    if out ~= text then return out, false end
    return nil, false
end

function Privacy.watch(lbl)
    if Privacy.watched[lbl] then return end
    Privacy.watched[lbl] = true
    local conn = lbl:GetPropertyChangedSignal("Text"):Connect(function()
        if not Privacy.on then return end
        local masked = Privacy.mask(lbl.Text)
        if masked and masked ~= lbl.Text then
            lbl.Text = masked
        end
    end)
    table.insert(Privacy.conns, conn)
    -- don't pin destroyed labels in `watched` (dead-instance refs pile up)
    lbl.Destroying:Connect(function()
        Privacy.watched[lbl] = nil
    end)
end

function Privacy.sweep()
    if not Privacy.on then return end
    local pg = lp:FindFirstChildOfClass("PlayerGui")
    if not pg then return end
    for _, d in ipairs(pg:GetDescendants()) do
        if d:IsA("TextLabel") and not Privacy.watched[d] then
            local masked, sidebar = Privacy.mask(d.Text)
            if masked then
                if sidebar then
                    d:SetAttribute("_EZOrigText", d.Text)
                    d:SetAttribute("_EZOrigColor", d.TextColor3.R .. "," .. d.TextColor3.G .. "," .. d.TextColor3.B)
                    d.TextColor3 = Color3.new(1, 1, 1)
                    if not d:FindFirstChildOfClass("UIGradient") then
                        local grad = Instance.new("UIGradient")
                        grad.Name = "EZRainbow"
                        grad.Color = Privacy.RAINBOW
                        grad.Parent = d
                    end
                else
                    d:SetAttribute("_EZOrigText", d.Text)
                end
                d.Text = masked
                Privacy.watch(d)
            end
        end
    end
end

function Privacy.restore()
    local pg = lp:FindFirstChildOfClass("PlayerGui")
    if pg then
        for _, d in ipairs(pg:GetDescendants()) do
            if d:IsA("TextLabel") and d:GetAttribute("_EZOrigText") then
                d.Text = d:GetAttribute("_EZOrigText")
                local rgb = tostring(d:GetAttribute("_EZOrigColor")):split(",")
                pcall(function()
                    d.TextColor3 = Color3.new(tonumber(rgb[1]) or 1, tonumber(rgb[2]) or 1, tonumber(rgb[3]) or 1)
                end)
                local grad = d:FindFirstChild("EZRainbow")
                if grad then grad:Destroy() end
                d:SetAttribute("_EZOrigText", nil)
                d:SetAttribute("_EZOrigColor", nil)
            end
        end
    end
    for _, conn in ipairs(Privacy.conns) do
        pcall(function() conn:Disconnect() end)
    end
    Privacy.conns = {}
    Privacy.watched = {}
end

function Privacy.sync()
    local want = EZ.Flags.PrivacyHideName ~= false
    if want == Privacy.on then return end
    Privacy.on = want
    if want then
        pcall(Privacy.sweep)
    else
        pcall(Privacy.restore)
    end
end

local secPrivacy = TabESP:AddSection("Streamer privacy")
secPrivacy:AddToggle("PrivacyHideName", {
    Text = "EZ HUB EXCLUSIVE (hide my name)",
    Default = true,
    Tooltip = "Streamer privacy: your name is replaced with 'EZ HUB EXCLUSIVE' everywhere the game shows it — scoreboard, chat kill messages (kills AND deaths), any label — with a left-to-right rainbow on the scoreboard name and clan line. Original text is restored when you turn this off.",
    Callback = function() Privacy.sync() end,
})
Privacy.sync()

task.spawn(function()
    while RUNNING do
        if Privacy.on then pcall(Privacy.sweep) end
        task.wait(1)
    end
end)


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
-- FARM (auto-farm brain) — 2026-12-21
----------------------------------------------------------------
-- Decision layer over the existing Kill Aura. The aura keeps swinging (it
-- already owns cadence/crit/safe-zone/whitelist); this brain owns the
-- walking, the target choice, the loot, the retreats, the eats and repairs.
--
-- Everything below is probed live 2026-12-21 (game note "Auto Farm brain"):
--   * movement = Movement.touchMove (Vector2, yaw-space; keyboard always
--     wins, so your own WASD is a built-in override) + Movement.jumpHeld;
--     sprint engages itself at input magnitude >= 0.8 and the sim reports
--     it to the server — no hooks, no teleports, honest walking.
--   * AntiFarm: re-killing a victim within 60 s pays NOTHING (cross-server).
--     killedAt per victim + a 63 s hold; a dead body's loot is still real.
--   * hurt attribution = the Hurt remote's 7th arg (attacker model).
--   * loot = walk over VL_Drops parts (server proximity-picks, 120 s life).
--   * repair = Blacksmith NPC (48, 27, 0), Repair(slot, Rules.itemSig(e)),
--     station-gated server-side; budget-capped ($60 default), Robux
--     repair_all never touched.
--   * spawn border: while combat-tagged the safe-zone square cannot be
--     crossed either way, so the router never routes through it when
--     tagged, and never walks INTO it while tagged.
--   * the Grinch (17.5k HP, 70-damage slam) is excluded from targeting AND
--     repelled by pathing — never fought, never walked near.

-- Everything below lives inside one function: Luau caps every function at
-- 200 locals, and the top-level chunk of this 4.5k-line module was already
-- at the ceiling — a function gives the farm its own fresh budget
-- (farmMain() runs immediately; closures capture what they need).
local function farmMain()
local UIS = game:GetService("UserInputService")
local CamFX
pcall(function() CamFX = require(lp.PlayerScripts.VLClient.Modules.CameraFX) end)
local BlacksmithCfg
pcall(function() BlacksmithCfg = require(VL.Config.Blacksmith) end)
local HurtR, RepairR
if Net and Net.get then
    pcall(function() HurtR = Net.get("Hurt") end)
    pcall(function() RepairR = Net.get("Repair") end)
end

-- Farm already exists (aura threat/killedAt tables). Everything else lands
-- on it so the aura's pick loop sees threat live.
Farm.Config = {
    Enabled = false,        -- FarmEnable mirror
    EngagePlayers = false,  -- walk toward real players as targets (default: bots+mobs only)
    ThreatMax = 40,         -- score at which we retreat / the aura refuses
    ThreatResume = 18,
    DmgWindow = 30,         -- damage taken per 5 s that forces a retreat
    RetreatSec = 4,
    MultiPlayers = 2,       -- real players within 35 studs that force a retreat
    Radius = 220,           -- target search radius
    MobRange = 50,          -- mobs are only engaged when near (they drop presents)
    LootRadius = 60,
    LootTier = "high",      -- "high" = T1 ids/rarity | "medium" = T1+T2
    GappleHP = 45,          -- hp% below which a golden apple gets eaten
    TPUndergroundHP = 25,   -- hp% below which the farm warps into the mine pocket the border cannot reach (last-resort escape)
    RepairPct = 25,         -- armor/weapon durability% that triggers a trip
    RepairBudget = 60,      -- hard session cap (user rule)
    AFKIdleSec = 20,
    AFKWhenIdle = true,
}

-- controls have no callbacks by design: the engine copies the flags into
-- Config once per second so every slider works live (and after autoload)
local function farmSyncFlags()
    Farm.Config.Radius = tonumber(EZ.Flags.FarmRadius) or Farm.Config.Radius
    Farm.Config.MobRange = tonumber(EZ.Flags.FarmMobRange) or Farm.Config.MobRange
    Farm.Config.LootRadius = tonumber(EZ.Flags.FarmLootRadius) or Farm.Config.LootRadius
    Farm.Config.LootTier = EZ.Flags.FarmLootTier or Farm.Config.LootTier
    Farm.Config.GappleHP = tonumber(EZ.Flags.FarmGappleHP) or Farm.Config.GappleHP
    Farm.Config.RepairPct = tonumber(EZ.Flags.FarmRepairPct) or Farm.Config.RepairPct
    Farm.Config.RepairBudget = tonumber(EZ.Flags.FarmRepairBudget) or Farm.Config.RepairBudget
    Farm.Config.AFKWhenIdle = EZ.Flags.FarmAFKIdle ~= false
    Farm.Config.DmgWindow = tonumber(EZ.Flags.FarmDmgWindow) or Farm.Config.DmgWindow
    Farm.Config.RetreatSec = tonumber(EZ.Flags.FarmRetreatSec) or Farm.Config.RetreatSec
    Farm.Config.MultiPlayers = tonumber(EZ.Flags.FarmMultiPlayers) or Farm.Config.MultiPlayers
    if farmHandle then pcall(function() farmHandle:Set(EZ.Flags.FarmEnable == true, true) end) end
if trashHandle then pcall(function() trashHandle:Set(Trash.Config.Enabled == true, true) end) end
if autoEatHandle then pcall(function() autoEatHandle:Set(EZ.Flags.AutoEat == true, true) end) end
Farm.Config.EngagePlayers = EZ.Flags.FarmEngagePlayers == true
end
Farm.Stats = {
    kills = 0, killsRewarded = 0, killsLocked = 0,
    lootPicked = 0, moneyEarned = 0,
    damageTaken = 0, retreats = 0, repairs = 0, repairSpent = 0,
    gapples = 0, eats = 0,
    startedMoney = nil,
}
Farm.view = { bots = {}, mobs = {}, players = {}, drops = {}, armor = {} }
Farm.state = "off"
Farm.action = "idle"
Farm.lastError = ""
Farm.lastDecideAt = 0
Farm.target = nil        -- { model, name, kind = "bot"|"mob", hrp, hum }
Farm.lootTarget = nil    -- { part, item, name, pos }
Farm.retreatUntil = 0
Farm.healingUntil = 0
Farm.repairHoldUntil = 0
Farm.idleSince = os.clock()
Farm.losSince = nil
Farm.strafeDir = 1
Farm.strafeFlipAt = 0
Farm.jumpUntil = 0
Farm.manualHoldUntil = 0
Farm.gappleInCombat = nil -- nil = uncalibrated; true/false after first try
Farm._eatWasAuto = nil

-- safe-zone geometry for the router: the spawn square (0,0) plus whatever
-- Game.SafeMine covers — Grid.inSafeZone is authoritative, segment tests
-- sample it.
local SPAWN_HALF_BLOCKS = (GameConfig and GameConfig.World and GameConfig.World.SpawnHalfSize) or 21
local SPAWN_HALF_STUDS = SPAWN_HALF_BLOCKS * BLOCK
local AFK_POS = Vector3.new(51, 27, 42) -- AFK zone (cash/keys, no hunger drain)
local BS_POS = Vector3.new(48, 27, 5)   -- Blacksmith NPC front (48, 27, 0)
local FARM_SERVER_T0 = workspace:GetServerTimeNow()

local function farmLog(kind, text)
    if log then
        if kind == "warn" then log:Warn("Farm: " .. text)
        elseif kind == "err" then log:Error("Farm: " .. text)
        else log:Info("Farm: " .. text) end
    end
end

local function fflat(v)
    local f = Vector3.new(v.X, 0, v.Z)
    if f.Magnitude < 1e-4 then return Vector3.zero end
    return f.Unit
end

local function myPos()
    local root = myRoot()
    return root and root.Position or nil
end

local function yawCF()
    local ok, yaw = pcall(function() return CamFX and CamFX.yaw() end)
    if ok and typeof(yaw) == "number" then
        return CFrame.Angles(0, math.rad(yaw), 0)
    end
    local cam = workspace.CurrentCamera
    if cam then
        local look = cam.CFrame.LookVector
        return CFrame.Angles(0, math.atan2(-look.X, -look.Z), 0)
    end
    return CFrame.new()
end

local function toTouch(dirWorld)
    local rel = yawCF():VectorToObjectSpace(dirWorld)
    if rel.Magnitude < 1e-4 then return 0, 0 end
    return rel.X, -rel.Z
end

local function serverNow()
    return workspace:GetServerTimeNow()
end

-- value tiers for ground drops (T1 = always worth the walk)
local LOOT_T1 = {}
local LOOT_T2 = {}
do
    local defs = (Items or ItemsCfg) and (Items or ItemsCfg).Defs or {}
    local function t1(id, def)
        if def and (def.rarity == "epic" or def.rarity == "end") then return true end
        if id:find("^netherite_") then return true end
        if id:find("^book_") or id == "enchanted_book" then return true end
        if id:find("_key", 1, true) then return true end
        if id:find("^crystal_") then return true end
        if id == "golden_apple" or id == "enchanted_golden_apple" then return true end
        if id == "full_enchanted_netherite_set_voucher" then return true end
        if id:find("voucher") or id:find("voucher", 1, true) then return true end
        if id:find("heart", 1, true) then return true end
        if id == "christmas_epic_gift" or id == "christmas_rare_gift" then return true end
        return false
    end
    local function t2(id, def)
        if def and def.rarity == "uncommon" then return true end
        if id:find("^diamond_") or id:find("^iron_") then return true end
        if id == "christmas_gift" or id == "shield" or id == "bow" or id == "arrow" then return true end
        if def and def.food then return true end -- steak/bread = food supply
        return false
    end
    for id, def in pairs(defs) do
        if t1(id, def) then LOOT_T1[id] = true end
        if not LOOT_T1[id] and t2(id, def) then LOOT_T2[id] = true end
    end
end

local function lootTier(id)
    if LOOT_T1[id] then return 1 end
    if LOOT_T2[id] then return 2 end
    return 99
end

-- trap names: obsidian family + cobweb family, built from Blocks.Types so a
-- new map variant cannot desync us
local TRAP_NAMES = {}
do
    local BlocksCfg
    pcall(function() BlocksCfg = require(VL.Config.Blocks) end)
    for id in pairs(BlocksCfg and BlocksCfg.Types or {}) do
        local lid = id:lower()
        if lid:find("obsidian", 1, true) or lid:find("web", 1, true) then
            TRAP_NAMES[id] = true
            TRAP_NAMES["sm_" .. id] = true
        end
    end
    TRAP_NAMES.obsidian = true
    TRAP_NAMES.crying_obsidian = true
end

-- spatial hazard query near a point: obsidian/cobweb parts + grinch models
local hazardParams = RaycastParams.new()
hazardParams.FilterType = Enum.RaycastFilterType.Exclude
hazardParams.FilterDescendantsInstances = { lp }

local function hazardsNear(pos, radius)
    local out = {}
    local ok, parts = pcall(function()
        return workspace:GetPartBoundsInBox(CFrame.new(pos), Vector3.new(radius * 2, 8, radius * 2), hazardParams)
    end)
    if ok and parts then
        for _, p in ipairs(parts) do
            if TRAP_NAMES[p.Name] or TRAP_NAMES[(p.Name:lower():gsub("^sm_", ""))] then
                out[#out + 1] = { kind = "trap", part = p }
            end
        end
    end
    for _, m in ipairs(Farm.view.mobs) do
        if m.grinch and m.hrp and (m.hrp.Position - pos).Magnitude < math.max(radius, 30) then
            out[#out + 1] = { kind = "grinch", part = m.hrp }
        end
    end
    return out
end

-- steer a direction around hazards: add lateral push away from each hazard
local function avoidHazards(dir, pos)
    local steered = dir
    local near = hazardsNear(pos + dir * 4, 6)
    for _, h in ipairs(near) do
        local hp = h.part.Position
        local away = fflat(pos - hp)
        if away.Magnitude < 1e-4 then away = Vector3.new(1, 0, 0) end
        steered = fflat(steered + away * 1.4)
    end
    return steered
end

-- terrain probe along a walking direction (movement params exclude every
-- character/bot/mob/drop/FX so only real terrain and placed blocks count):
--   wall  = height of the obstacle in the way (0 = clear, ~3 = 1 block,
--           >= 6 = 2 blocks, 99 = no top within reach)
--   drop  = how far the floor falls ~3.4 studs ahead (99 = no floor)
--   farOK = there is ground ~6 studs ahead (a ledge has a landing)
local function moveParams()
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    local ex = { lp }
    local cam = workspace.CurrentCamera
    if cam then ex[#ex + 1] = cam end
    for _, folderName in { "VL_Bots", "VL_Mobs", "VL_Drops", "VL_LocalFX", "VL_FrostRockFX", "VL_Projectiles" } do
        local f = workspace:FindFirstChild(folderName)
        if f then ex[#ex + 1] = f end
    end
    for _, v in ipairs(Players:GetPlayers()) do
        if v.Character then ex[#ex + 1] = v.Character end
    end
    params.FilterDescendantsInstances = ex
    return params
end

local function pathProbe(pos, dir)
    local params = moveParams()
    local knee = workspace:Raycast(pos + Vector3.new(0, 0.7, 0), dir * 3.4, params)
    local wall = 0
    if knee then
        local top = workspace:Raycast(knee.Position + dir * 0.5 + Vector3.new(0, 6.5, 0), Vector3.new(0, -12, 0), params)
        wall = top and math.max(0.9, top.Position.Y - pos.Y) or 99
    end
    local floor = workspace:Raycast(pos + dir * 3.4 + Vector3.new(0, 2.5, 0), Vector3.new(0, -14, 0), params)
    local drop = floor and (pos.Y - floor.Position.Y) or 99
    if drop < 0 then drop = 0 end -- floor slightly above us = ramp, not a fall
    local far = workspace:Raycast(pos + dir * 6 + Vector3.new(0, 2.5, 0), Vector3.new(0, -14, 0), params)
    return wall, drop, far ~= nil
end

-- step rules (user spec): a 1-block wall = hop onto/over it, 2 blocks or
-- higher = walk around; a fall deeper than 2 blocks = avoid, a ~1-block
-- ledge = jump it when there is ground to land on across the gap
local CLIMB_MAX = 5.4 -- just under 2 blocks: still hop-able
local SAFE_DROP = 5.4 -- falls deeper than this are avoided

local function fallBad(drop, farOK)
    if drop > 90 then return true end -- no floor: pit / long fall
    if drop > SAFE_DROP then return true end
    if drop > 0.9 and not farOK then return true end -- ledge with no landing
    return false
end

local function lateralAround(pos, dir)
    local cross = fflat(dir:Cross(Vector3.yAxis))
    local options = {}
    for _, side in ipairs({ 1, -1 }) do
        options[#options + 1] = fflat(dir + cross * side * 1.2)
    end
    for _, side in ipairs({ 1, -1 }) do
        options[#options + 1] = fflat((CFrame.Angles(0, math.rad(55 * side), 0):VectorToWorldSpace(dir)))
    end
    for _, candidate in ipairs(options) do
        local w, d, f = pathProbe(pos, candidate)
        if w <= CLIMB_MAX and not fallBad(d, f) then
            return candidate
        end
    end
    return dir -- dead end in every direction: keep pushing (stuck recovery hops)
end

local function steerPath(pos, dest)
    local dir = fflat(dest - pos)
    local jump = false
    local wall, drop, farOK = pathProbe(pos, dir)
    if wall > 0.9 then
        if wall > CLIMB_MAX or fallBad(drop, farOK) then
            dir = lateralAround(pos, dir)
        else
            jump = true -- 1-block step: hop onto/over it
        end
    elseif fallBad(drop, farOK) then
        dir = lateralAround(pos, dir)
    elseif drop > 0.9 then
        jump = true -- small ledge with a landing on the far side
    end
    return dir, jump
end

-- tagged routing around the safe-zone square: a straight segment that
-- crosses the border is rerouted through the nearest zone corner (kept
-- outside by 10 studs). Returns nil when the destination itself is inside
-- the zone (unreachable while tagged).
local function crossesZone(a, b)
    local steps = math.max(2, math.floor((b - a).Magnitude / 6))
    for i = 1, steps - 1 do
        local p = a:Lerp(b, i / steps)
        if Grid.inSafeZone(p) then return true end
    end
    return false
end

local function zoneRoute(from, to)
    if not crossesZone(from, to) then return to end
    if Grid.inSafeZone(to) then return nil end
    local h = SPAWN_HALF_STUDS + 10
    local candidates = {
        Vector3.new(h, from.Y, h), Vector3.new(h, from.Y, -h),
        Vector3.new(-h, from.Y, h), Vector3.new(-h, from.Y, -h),
    }
    local best, bd
    for _, c in ipairs(candidates) do
        local d = crossesZone(from, c) and math.huge
            or ((c - from).Magnitude + (to - c).Magnitude)
        if d < (bd or math.huge) then bd = d best = c end
    end
    return best
end

-- destination for walking states: direct when untagged, corner-routed when
-- the border is up (nil = give up this tick)
local function walkDest(to)
    if combatTagged() then return zoneRoute(myPos(), to) end
    return to
end

-- ---------------- threat system ----------------
-- Hurt(char, dmg, crit, kb, attacker, soundType, info, showFx, silent)
track(HurtR.OnClientEvent:Connect(function(char, dmg, _, kb, attacker, _, info)
    if typeof(char) ~= "Instance" or char ~= lp.Character then return end
    -- VELOCITY: scale down the knockback impulse the server just applied.
    -- This connection runs after the game's own Hurt handler (connection
    -- order), so our velocity already carries the full knockback here —
    -- subtracting a fraction of the kb vector removes exactly that part.
    if EZ.Flags.Velocity ~= false and typeof(kb) == "Vector3" and kb.Magnitude > 0.01 then
        local vHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
        if vHrp then
            local keepH = math.clamp(tonumber(EZ.Flags.VelocityHorizontal) or 60, 0, 100) / 100
            local keepV = math.clamp(tonumber(EZ.Flags.VelocityVertical) or 100, 0, 100) / 100
            local cur = vHrp.AssemblyLinearVelocity
            vHrp.AssemblyLinearVelocity = Vector3.new(
                cur.X - kb.X * (1 - keepH),
                cur.Y - kb.Y * (1 - keepV),
                cur.Z - kb.Z * (1 - keepH))
        end
    end
    local d = tonumber(dmg) or 0
    Farm.Stats.damageTaken = Farm.Stats.damageTaken + d
    Farm.dmgWindow = (Farm.dmgWindow or {}) -- dmg seen in the last 5 s
    local now = os.clock()
    Farm.dmgWindow[#Farm.dmgWindow + 1] = { t = now, d = d }
    if typeof(attacker) ~= "Instance" then return end
    local player = Players:GetPlayerFromCharacter(attacker)
    local name = player and player.Name or attacker.Name
    local isBot = player == nil and (attacker.Parent == workspace:FindFirstChild("VL_Bots"))
    local w = player and 1.5 or (isBot and 0.5 or 0.4) -- real players weigh most
    local th = Farm.threat[name]
    if not th then
        th = { score = 0, isPlayer = player ~= nil, isBot = isBot ~= nil, char = attacker }
        Farm.threat[name] = th
    end
    th.score = (th.score or 0) + d * w
    th.lastAt = now
    th.char = attacker
    -- JUMP RESET tracking: the last attacker's hit cadence (their spacing)
    if typeof(kb) == "Vector3" or true then
        if not JumpReset.lastHitAt or now - JumpReset.lastHitAt > 0.3 then
            JumpReset.lastInterval = now - (JumpReset.lastHitAt or now)
        end
        JumpReset.lastHitAt = now
        JumpReset.lastAttacker = attacker
    end
    if EZ.Flags.FarmLog then
        farmLog("info", string.format("hit by %s for %d (threat %.0f)", name, d, th.score or 0))
    end
end))

local function dmg5()
    local now = os.clock()
    local sum, keep = 0, {}
    for _, e in ipairs(Farm.dmgWindow or {}) do
        if now - e.t < 5 then
            sum = sum + e.d
            keep[#keep + 1] = e
        end
    end
    Farm.dmgWindow = keep
    return sum
end

local function threatMaxNear(onlyPlayers)
    local now = os.clock()
    local best, bestName = 0, nil
    for name, th in pairs(Farm.threat) do
        if onlyPlayers and not th.isPlayer then
            -- skip non-players for this query
        else
            -- decay ~14 s half-life; stale attackers are forgotten
            local age = now - (th.lastAt or 0)
            if age < 30 then
                th.score = (th.score or 0) * math.exp(-age / 14)
                th.lastAt = now
                local pos = myPos()
                local c = th.char
                local near = c and c.Parent and c:FindFirstChild("HumanoidRootPart")
                    and pos and (c.HumanoidRootPart.Position - pos).Magnitude < 60
                if near and th.score > best then
                    best = th.score
                    bestName = name
                end
            elseif age >= 30 then
                Farm.threat[name] = nil
            end
        end
    end
    return best, bestName
end

-- ---------------- perception ----------------
local function isProtectedPlayer(player)
    local wl = EZ.Flags.AuraWhitelist
    if type(wl) == "table" and wl[player.Name] then return true end
    if EZ.Flags.AuraSkipFriends ~= false then
        local isFriend = false
        pcall(function() isFriend = player:IsFriendsWith(lp.UserId) == true end)
        if isFriend then return true end
    end
    return false
end

local function scanPerception()
    local pos = myPos()
    if not pos then return end
    local now = serverNow()
    local radius = Farm.Config.Radius
    -- bots
    local bots = {}
    local botsFolder = workspace:FindFirstChild("VL_Bots")
    if botsFolder then
        for _, b in ipairs(botsFolder:GetChildren()) do
            local hum = b:FindFirstChildOfClass("Humanoid")
            local hrp = b:FindFirstChild("HumanoidRootPart")
            if hum and hum.Health > 0 and hrp then
                local d = (hrp.Position - pos).Magnitude
                if d <= radius then
                    local cdLeft = 0
                    local last = Farm.killedAt[b.Name]
                    if last then cdLeft = math.max(0, last + 63 - now) end
                    bots[#bots + 1] = {
                        model = b, name = b.Name, hrp = hrp, hum = hum,
                        dist = d, hp = math.floor(hum.Health),
                        cd = cdLeft, zone = Grid.inSafeZone(hrp.Position),
                    }
                end
            end
        end
    end
    table.sort(bots, function(a, b) return a.dist < b.dist end)
    Farm.view.bots = bots
    -- mobs (grinch flagged, never targeted)
    local mobs = {}
    local mobsFolder = workspace:FindFirstChild("VL_Mobs")
    if mobsFolder then
        for _, m in ipairs(mobsFolder:GetChildren()) do
            local hum = m:FindFirstChildOfClass("Humanoid")
            local hrp = m:FindFirstChild("HumanoidRootPart")
            if hum and hum.Health > 0 and hrp then
                local d = (hrp.Position - pos).Magnitude
                if d <= radius then
                    local grinch = m.Name:lower():find("grinch", 1, true) ~= nil
                    mobs[#mobs + 1] = {
                        model = m, name = m.Name, hrp = hrp, hum = hum,
                        dist = d, hp = math.floor(hum.Health),
                        grinch = grinch, zone = Grid.inSafeZone(hrp.Position),
                    }
                end
            end
        end
    end
    table.sort(mobs, function(a, b) return a.dist < b.dist end)
    Farm.view.mobs = mobs
    -- real players (threats / optional engage targets)
    local players = {}
    local myHearts = tonumber(lp:GetAttribute("Hearts")) or 0
    local myKills = tonumber(lp:GetAttribute("TotalKills")) or 0
    for _, v in ipairs(Players:GetPlayers()) do
        if v ~= lp and v.Character then
            local hrp = v.Character:FindFirstChild("HumanoidRootPart")
            local hum = v.Character:FindFirstChildOfClass("Humanoid")
            if hrp and hum and hum.Health > 0 then
                local d = (hrp.Position - pos).Magnitude
                if d <= math.max(radius, 60) then
                    local hearts = tonumber(v:GetAttribute("Hearts")) or 0
                    local kills = tonumber(v:GetAttribute("TotalKills")) or 0
                    local th = Farm.threat[v.Name]
                    local score = th and th.score or 0
                    -- static out-kit proxies (armor/weapon are not readable)
                    if hearts > myHearts * 1.5 and hearts > 10 then score = score + 10 end
                    if kills > myKills * 2 and kills > 20 then score = score + 5 end
                    players[#players + 1] = {
                        player = v, char = v.Character, hrp = hrp, hum = hum,
                        name = v.Name, dist = d, hearts = hearts, kills = kills,
                        threat = score, protected = isProtectedPlayer(v),
                        zone = Grid.inSafeZone(hrp.Position),
                    }
                end
            end
        end
    end
    table.sort(players, function(a, b) return a.dist < b.dist end)
    Farm.view.players = players
    -- ground drops
    local drops = {}
    local dropsFolder = workspace:FindFirstChild("VL_Drops")
    if dropsFolder then
        for _, dd in ipairs(dropsFolder:GetChildren()) do
            local part = dd:IsA("BasePart") and dd or dd:FindFirstChildWhichIsA("BasePart", true)
            if part and part.Parent then
                local d = (part.Position - pos).Magnitude
                if d <= Farm.Config.LootRadius then
                    local id = dd:GetAttribute("Item")
                    local tier = lootTier(id or "")
                    if tier <= (Farm.Config.LootTier == "medium" and 2 or 1) then
                        local born = tonumber(dd:GetAttribute("Born")) or 0
                        local age = now - born
                        if age < 105 then
                            drops[#drops + 1] = {
                                part = part, item = id,
                                name = (ItemsCfg and ItemsCfg.Defs[id] and ItemsCfg.Defs[id].name) or id or "item",
                                count = tonumber(dd:GetAttribute("Count")) or 1,
                                glint = dd:GetAttribute("Glint") == true,
                                dist = d, tier = tier, age = age,
                            }
                        end
                    end
                end
            end
        end
    end
    table.sort(drops, function(a, b)
        if a.tier ~= b.tier then return a.tier < b.tier end
        return a.dist < b.dist
    end)
    Farm.view.drops = drops
    -- armor / weapon durability
    local armor = {}
    local inv = State and State.inv
    if inv and ItemsCfg then
        local held = State.selected
        for slot = 37, 40 do
            local e = inv[slot]
            local def = e and ItemsCfg.Defs[e.i]
            if e and e.d ~= nil and def and def.durability then
                armor[#armor + 1] = {
                    slot = slot, id = e.i, name = def.name or e.i,
                    pct = math.floor(e.d / def.durability * 100),
                    maxDur = def.durability, curDur = e.d,
                    fullCost = BlacksmithCfg and BlacksmithCfg.RepairFullCost and BlacksmithCfg.RepairFullCost[e.i] or nil,
                }
            end
        end
        local e = inv[held]
        local def = e and ItemsCfg.Defs[e.i]
        if e and e.d ~= nil and def and def.durability and def.weapon then
            armor[#armor + 1] = {
                slot = held, id = e.i, name = def.name or e.i,
                pct = math.floor(e.d / def.durability * 100),
                maxDur = def.durability, curDur = e.d,
                fullCost = BlacksmithCfg and BlacksmithCfg.RepairFullCost and BlacksmithCfg.RepairFullCost[e.i] or nil,
            }
        end
        table.sort(armor, function(a, b) return a.pct < b.pct end)
    end
    Farm.view.armor = armor
end

local function worstArmorPct()
    local worst = 100
    for _, a in ipairs(Farm.view.armor) do
        if a.pct < worst then worst = a.pct end
    end
    return worst
end

-- ---------------- eating: golden-apple heal ----------------
local function absorptionActive()
    local ok, t = pcall(function()
        return game:GetService("HttpService"):JSONDecode(lp:GetAttribute("Effects") or "{}")
    end)
    if ok and type(t) == "table" and t.absorption then
        local e = t.absorption.e
        return type(e) == "number" and e > serverNow()
    end
    return false
end

local function gappleSlot()
    local inv = State and State.inv
    if not (inv and ItemsCfg) then return nil end
    local first, second
    for slot = 1, 40 do
        if slot ~= OFFHAND then
            local it = inv[slot]
            if it and (it.i == "enchanted_golden_apple" or it.i == "golden_apple") then
                if it.i == "enchanted_golden_apple" then
                    first = first or slot
                else
                    second = second or slot
                end
            end
        end
    end
    return first or second
end

local function eatGappleNow()
    -- collision-safe with the auto-eat engine's own sessions
    if Eat.state ~= "idle" then return false, "eat engine busy" end
    -- PRESSURE ALWAYS: a swing kills the bite (probe-verified) - never try
    -- while the kill aura is engaging; the heal lands in the first gap
    if auraEngaged() then return false, "kill aura engaging" end
    local UseMod
    pcall(function() UseMod = require(lp.PlayerScripts.VLClient.Modules.Use) end)
    if UseMod and UseMod.isEating and UseMod.isEating() then return false, "already eating" end
    local slot = gappleSlot()
    if not slot then return false, "no golden apples" end
    local inv = State.inv
    local off = inv[OFFHAND]
    local swappedFrom
    if off then -- displace what sits in the off-hand (shield / buff item)
        local moved
        pcall(function() moved = State.predictMove(slot, OFFHAND, nil) end)
        if not moved then return false, "off-hand swap refused" end
        swappedFrom = slot
        task.wait(0.25)
    end
    -- the farm bite owns the off-hand now: the eat engine's click-protection
    -- hook swallows user presses so their release can't cancel this bite
    Eat.externalBite = true
    local before = (inv[slot] and inv[slot].n) or 0
    pcall(function() EatStartR:FireServer(OFFHAND) end)
    task.wait(EAT_TIME + 0.45)
    pcall(function() EatFinishR:FireServer() end)
    Eat.externalBite = false
    if swappedFrom then
        pcall(function() State.predictMove(OFFHAND, swappedFrom, nil) end)
    end
    local after = (State.inv[slot] and State.inv[slot].n) or 0
    if after < before or absorptionActive() then
        Farm.Stats.gapples = Farm.Stats.gapples + 1
        return true
    end
    return false, "bite refused (count unchanged)"
end

-- ---------------- repair trip ----------------
local function smithLevel()
    local ok, t = pcall(function()
        return game:GetService("HttpService"):JSONDecode(lp:GetAttribute("Upgrades") or "{}")
    end)
    if ok and type(t) == "table" then
        return tonumber(t.smith) or 0
    end
    return 0
end

local function doRepairSession()
    if not (RepairR and State and Rules) then return false, "repair remote/state missing" end
    local lvl = smithLevel()
    local mult = math.max(0.5, 1 - 0.05 * lvl)
    local budget = Farm.Config.RepairBudget - Farm.Stats.repairSpent
    if budget <= 0 then return false, "budget spent" end
    local repaired, spent = 0, 0
    for _, a in ipairs(Farm.view.armor) do
        if a.pct < 100 and a.fullCost then
            local missingFrac = 1 - a.curDur / a.maxDur
            local est = a.fullCost * missingFrac * mult
            if spent + est > budget then
                farmLog("warn", string.format("repair budget cap — %s left for the next trip", tostring(math.floor(Farm.Config.RepairBudget - Farm.Stats.repairSpent - spent))))
                break
            end
            local entry = State.inv and State.inv[a.slot]
            if entry and entry.i == a.id and (entry.d or 0) < a.maxDur then
                local moneyBefore = lp:GetAttribute("Money")
                local durBefore = entry.d
                local okReply, reply
                pcall(function() okReply, reply = RepairR:InvokeServer(a.slot, Rules.itemSig(entry)) end)
                local t0 = os.clock()
                local done = false
                while os.clock() - t0 < 1.5 and not done do
                    task.wait(0.15)
                    local e2 = State.inv and State.inv[a.slot]
                    if e2 and e2.i == a.id and (e2.d or 0) > (durBefore or 0) then done = true end
                end
                local e2 = State.inv and State.inv[a.slot]
                local moneyAfter = lp:GetAttribute("Money")
                if done or ((e2 and e2.d or 0) > (durBefore or 0)) then
                    local delta = (moneyBefore or 0) - (moneyAfter or 0)
                    spent = spent + math.max(0, delta)
                    repaired = repaired + 1
                    Farm.Stats.repairSpent = Farm.Stats.repairSpent + math.max(0, delta)
                    farmLog("info", string.format("repaired %s (-$%.1f)", a.name, math.max(0, delta)))
                else
                    local reason = type(reply) == "table" and tostring(reply.msg or reply.key or "?") or "no reply"
                    farmLog("warn", "repair refused: " .. reason)
                    break
                end
            end
        end
    end
    Farm.Stats.repairs = Farm.Stats.repairs + (repaired > 0 and 1 or 0)
    return repaired > 0, string.format("%d repaired, $%.1f spent this session", repaired, Farm.Stats.repairSpent)
end

-- ---------------- death / kill-reward tracking ----------------
-- Bots/mobs are despawned and replaced on death (Humanoid.Died does NOT
-- fire reliably on the replaced model — verified live: kills paid money
-- while every Died watcher stayed silent). Detection instead happens in the
-- decision core: when our engaged target vanishes (model gone / hp <= 0 /
-- humanoid lost), it died on us. killedAt + a money/points snapshot taken
-- at engagement classify whether the kill paid or hit the 60 s AntiFarm lock.
local function beginTargetWatch(name, model, hum)
    local prev = Farm.lastTargetName
    if prev then
        local pm = Farm.lastTargetModel
        local ph = Farm.lastTargetHum
        local elapsed = os.clock() - (Farm.lastTargetAt or 0)
        local gone = (pm == nil) or (pm.Parent == nil)
            or (ph == nil) or (ph.Parent ~= pm) or (ph.Health <= 0)
        if gone and elapsed > 1.2 then
            -- the previous body vanished while we were on it: a kill
            Farm.killedAt[prev] = serverNow()
            Farm.Stats.kills = Farm.Stats.kills + 1
            local snap = Farm.lastTargetSnap
            local nm = prev
            task.spawn(function()
                task.wait(2.5)
                local m1 = lp:GetAttribute("Money") or 0
                local h1 = lp:GetAttribute("Hearts") or 0
                local p1 = lp:GetAttribute("KillPoints") or 0
                local paid = (m1 - (snap.money or 0)) > 0.01
                    or (h1 - (snap.hearts or 0)) > 0
                    or (p1 - (snap.pts or 0)) > 0
                if paid then
                    Farm.Stats.killsRewarded = Farm.Stats.killsRewarded + 1
                    Farm.Stats.moneyEarned = Farm.Stats.moneyEarned + (m1 - (snap.money or 0))
                    if EZ.Flags.FarmLog then
                        farmLog("info", string.format("kill on %s PAID (+$%.1f, +%.0f pts, +%.0f hearts)",
                            nm, m1 - (snap.money or 0), p1 - (snap.pts or 0), h1 - (snap.hearts or 0)))
                    end
                else
                    Farm.Stats.killsLocked = Farm.Stats.killsLocked + 1
                    if EZ.Flags.FarmLog then
                        farmLog("info", "kill on " .. nm .. " was inside the 60s reward lock (no pay)")
                    end
                end
            end)
            prev = nil
        elseif pm == model and elapsed <= 8 then
            return -- same live body, keep watching it
        end
    end
    Farm.lastTargetName = name
    Farm.lastTargetModel = model
    Farm.lastTargetHum = hum
    Farm.lastTargetAt = os.clock()
    Farm.lastTargetSnap = {
        money = lp:GetAttribute("Money") or 0,
        hearts = lp:GetAttribute("Hearts") or 0,
        pts = lp:GetAttribute("KillPoints") or 0,
    }
end

-- ---------------- drive ----------------
local function setDrive(dirWorld, jump)
    Farm.driveDir = dirWorld
    if jump then Farm.jumpUntil = os.clock() + 0.15 end
end

local function applyDrive()
    local pos = myPos()
    local dir = Farm.driveDir
    -- manual override: any movement key held wins over the farm
    local manual = UIS:IsKeyDown(Enum.KeyCode.W) or UIS:IsKeyDown(Enum.KeyCode.A)
        or UIS:IsKeyDown(Enum.KeyCode.S) or UIS:IsKeyDown(Enum.KeyCode.D)
    if manual then
        pcall(function()
            Movement.touchMove = nil
            Movement.jumpHeld = false
        end)
        return
    end
    if not pos or not dir or dir.Magnitude < 1e-3 or Farm.state == "off" then
        pcall(function()
            Movement.touchMove = nil
            Movement.jumpHeld = false
        end)
        return
    end
    dir = avoidHazards(dir, pos)
    local tx, ty = toTouch(dir)
    if math.abs(tx) < 0.12 and math.abs(ty) < 0.12 then
        pcall(function() Movement.touchMove = nil end)
        return
    end
    pcall(function()
        Movement.touchMove = Vector2.new(tx, ty)
        Movement.jumpHeld = os.clock() < Farm.jumpUntil
    end)
end

local function stopDrive()
    Farm.driveDir = nil
    pcall(function()
        Movement.touchMove = nil
        Movement.jumpHeld = false
    end)
end

-- the one walking helper every state uses: path-step logic + trap dodge
local function driveToward(pos, dest)
    local dir, jump = steerPath(pos, dest)
    local safe = avoidHazards(dir, pos)
    if safe:Dot(dir) < 0.2 then
        safe = lateralAround(pos, dir)
        safe = avoidHazards(safe, pos)
    end
    setDrive(safe, jump)
end

-- CAMERA: always face the way we run, and snap onto the target while the
-- aura swings. Drives the game's own CameraFX.setLook (the same state mouse
-- input writes), so the movement sim's yaw, the touchMove conversion and the
-- aura's camera-origin payload all stay consistent. Never touches the camera
-- while your own WASD is held (manual override).
local function shortestAngleDeg(a)
    return (a + 180) % 360 - 180
end

local faceConn
faceConn = RunService.RenderStepped:Connect(function()
    if Farm.state == "off" or not (CamFX and CamFX.setLook and CamFX.yaw) then return end
    local manual = UIS:IsKeyDown(Enum.KeyCode.W) or UIS:IsKeyDown(Enum.KeyCode.A)
        or UIS:IsKeyDown(Enum.KeyCode.S) or UIS:IsKeyDown(Enum.KeyCode.D)
    if manual then return end
    local pos = myPos()
    if not pos then return end
    local now = os.clock()
    local dt = math.clamp(now - (Farm._faceT or now), 0, 0.1)
    Farm._faceT = now
    local desiredYaw, desiredPitch
    local t = Farm.target
    if Farm.state == "fight" and t and t.hrp and t.hrp.Parent then
        -- aiming: look AT the body we are swinging at (yaw + pitch)
        local v = t.hrp.Position - (pos + Vector3.new(0, 2.5, 0))
        if v.Magnitude > 0.05 then
            local u = v.Unit
            desiredYaw = math.deg(math.atan2(-u.X, -u.Z))
            desiredPitch = math.deg(math.asin(math.clamp(u.Y, -1, 1)))
        end
    elseif (Farm.state == "retreat" or Farm.state == "heal") then
        -- kiting: face whoever is hitting us while backing away
        local tp, bd
        for _, th in pairs(Farm.threat) do
            local c = th.char
            local h = c and c.Parent and c:FindFirstChild("HumanoidRootPart")
            if h then
                local d = (h.Position - pos).Magnitude
                if d < 50 and (th.score or 0) > 5 and d < (bd or math.huge) then
                    bd, tp = d, h.Position
                end
            end
        end
        if tp then
            local v = tp - (pos + Vector3.new(0, 2.5, 0))
            if v.Magnitude > 0.05 then
                local u = v.Unit
                desiredYaw = math.deg(math.atan2(-u.X, -u.Z))
                desiredPitch = math.deg(math.asin(math.clamp(u.Y, -1, 1)))
            end
        end
    elseif Farm.driveDir and Farm.driveDir.Magnitude > 0.01 then
        -- running: yaw follows the drive direction, pitch untouched
        local u = fflat(Farm.driveDir)
        desiredYaw = math.deg(math.atan2(-u.X, -u.Z))
    end
    if not desiredYaw then return end
    local ok, curYaw = pcall(function() return CamFX.yaw() end)
    if not ok or typeof(curYaw) ~= "number" then return end
    local rate = (Farm.state == "fight") and 18 or 10
    local a = shortestAngleDeg(desiredYaw - curYaw)
    local newYaw = curYaw + a * (1 - math.exp(-rate * dt))
    pcall(function() CamFX.setLook(newYaw, desiredPitch) end)
end)
track(faceConn)

-- ---------------- decision core ----------------
local function nearestThreatPos()
    local pos = myPos()
    if not pos then return nil end
    local best, bd
    for name, th in pairs(Farm.threat) do
        local c = th.char
        local hrp = c and c.Parent and c:FindFirstChild("HumanoidRootPart")
        if hrp then
            local d = (hrp.Position - pos).Magnitude
            if d < 50 and (th.score or 0) > 5 and d < (bd or math.huge) then
                bd = d
                best = hrp.Position
            end
        end
    end
    return best
end

local function pickTarget()
    -- bots first (trash gear, free hearts), cooldown-locked ones skipped;
    -- grinch never; safe-zone never; the brain only walks toward players
    -- when EngagePlayers is on (the aura defends regardless)
    local best, bestScore
    if EZ.Flags.FarmBots ~= false then
        for _, b in ipairs(Farm.view.bots) do
            if b.cd <= 0 and not b.zone then
                local score = b.dist + (b.hp * 0.15) -- soft prefer low-hp bots
                if not bestScore or score < bestScore then
                    best, bestScore = { model = b.model, name = b.name, kind = "bot", hrp = b.hrp, hum = b.hum, dist = b.dist, hp = b.hp }, score
                end
            end
        end
    end
    if EZ.Flags.FarmMobs ~= false then
        for _, m in ipairs(Farm.view.mobs) do
            if not m.grinch and not m.zone and m.dist <= Farm.Config.MobRange then
                local score = m.dist + 4 -- mobs rank below bots
                if not bestScore or score < bestScore then
                    best, bestScore = { model = m.model, name = m.name, kind = "mob", hrp = m.hrp, hum = m.hum, dist = m.dist, hp = m.hp }, score
                end
            end
        end
    end
    if Farm.Config.EngagePlayers then
        for _, p in ipairs(Farm.view.players) do
            if not p.zone and not p.protected and p.threat < (tonumber(EZ.Flags.FarmThreatMax) or 40) then
                local score = p.dist + 8 -- players rank below bots+mobs by default
                if not bestScore or score < bestScore then
                    best, bestScore = { model = p.char, name = p.name, kind = "player", hrp = p.hrp, hum = p.hum, dist = p.dist, hp = nil, player = p.player }, score
                end
            end
        end
    end
    return best
end

local function pickLoot()
    for _, d in ipairs(Farm.view.drops) do
        if d.part and d.part.Parent then
            -- a drop inside the safe zone is unreachable while tagged
            if not (combatTagged() and Grid.inSafeZone(d.part.Position)) then
                return d
            end
        end
    end
    return nil
end

local function retreatDirection()
    local pos = myPos()
    if not pos then return Vector3.zero end
    local away = Vector3.zero
    local tp = nearestThreatPos()
    if tp then away = fflat(pos - tp) end
    -- untagged: the spawn square blocks TAGGED pursuers — run there when close
    if not combatTagged() then
        local zc = Vector3.new(0, pos.Y, 0)
        if (pos - zc).Magnitude < 80 and Grid.inSafeZone(zc) == false then
            away = fflat(away + fflat(zc - pos) * 1.2)
        elseif (pos - zc).Magnitude < 120 then
            away = fflat(away + fflat(zc - pos) * 1.2)
        end
    end
    if away.Magnitude < 1e-3 then away = Vector3.new(math.random() - 0.5, 0, math.random() - 0.5) end
    return fflat(away)
end

-- flee-drive: same step/cliff logic as everything else (never retreat off a
-- cliff), plus border-slide when tagged so we do not grind the spawn wall
local function retreatDrive()
    local pos = myPos()
    if not pos then return end
    local dir = retreatDirection()
    if combatTagged() and Grid.inSafeZone(pos + dir * 8) then
        local cross = fflat(dir:Cross(Vector3.yAxis))
        for _, side in ipairs({ 1, -1 }) do
            local slide = fflat(dir + cross * side)
            if not Grid.inSafeZone(pos + slide * 8) then
                dir = slide
                break
            end
        end
    end
    local dest = pos + dir * 10
    local d2, jump = steerPath(pos, dest)
    d2 = avoidHazards(d2, pos)
    setDrive(d2, jump)
end

local function shouldRetreat()
    local tm, tn = threatMaxNear()
    if tm >= (tonumber(EZ.Flags.FarmThreatMax) or 40) then
        return true, "threat: " .. tostring(tn)
    end
    if dmg5() >= Farm.Config.DmgWindow then
        return true, "damage burst"
    end
    local nearReal = 0
    for _, p in ipairs(Farm.view.players) do
        if not p.protected and not p.zone and p.dist < 35 then
            nearReal = nearReal + 1
        end
    end
    if nearReal >= Farm.Config.MultiPlayers and dmg5() > 0 then
        return true, tostring(nearReal) .. " real players near"
    end
    return false, nil
end

local function farmDecide(dt)
    local pos = myPos()
    if not pos then return end
    local hum = lp.Character and lp.Character:FindFirstChildOfClass("Humanoid")
    if not (hum and hum.Health > 0) or spectator() then
        Farm.state = "idle"
        stopDrive()
        Farm.action = "waiting to respawn"
        return
    end

    -- stuck recovery: a drive exists but the character is not moving for
    -- 1.2 s -> hop and jink sideways (walls the probes missed, heads, etc.)
    local rootNow = myRoot()
    if Farm.driveDir and rootNow then
        local vel = rootNow.AssemblyLinearVelocity
        if Vector3.new(vel.X, 0, vel.Z).Magnitude < 0.7 then
            Farm.stuckAt = Farm.stuckAt or os.clock()
            if os.clock() - Farm.stuckAt > 1.2 then
                Farm.stuckJitter = (Farm.stuckJitter or 0) + 1
                Farm.jumpUntil = os.clock() + 0.35
                local jitter = fflat(Farm.driveDir:Cross(Vector3.yAxis))
                    * ((Farm.stuckJitter % 2 == 0) and 1 or -1)
                Farm.driveDir = fflat(Farm.driveDir + jitter * 0.9)
                Farm.stuckAt = os.clock() - 0.5
            end
        else
            Farm.stuckAt = nil
        end
    end

    -- healing in progress: keep backing off until the bite lands
    if os.clock() < Farm.healingUntil then
        Farm.state = "heal"
        retreatDrive()
        Farm.action = "eating a golden apple — backing off"
        return
    end

    -- UNDERGROUND HOLD (preempts all driving: the pocket walls punish it).
    -- After the last-resort warp, stand still until the hold expires - the
    -- aura and the eats keep working (a bite needs no movement), and the
    -- tag expires while we are somewhere the border cannot eject from.
    if os.clock() < (Farm.undergroundUntil or 0) and hrp.Position.Y < -10 then
        Farm.state = "retreat"
        Farm.action = "holding underground - waiting out the tag"
        if Movement then Movement.touchMove = Vector2.zero end
        local hpNow = hum.Health / math.max(1, hum.MaxHealth) * 100
        if hpNow < Farm.Config.GappleHP and not absorptionActive() and Farm.gappleInCombat ~= false then
            local okE = eatGappleNow()
            if okE then
                Farm.Stats.eats = Farm.Stats.eats + 1
                Farm.healingUntil = os.clock() + 2.4
                Farm.state = "heal"
                farmLog("info", "gapple eaten underground")
            end
        end
        return
    end

    -- retreat state
    if os.clock() < Farm.retreatUntil then
        Farm.state = "retreat"
        retreatDrive()
        Farm.action = "retreating"
        return
    end

    -- threat triggers
    local retreating, why = shouldRetreat()
    if retreating then
        Farm.Stats.retreats = Farm.Stats.retreats + 1
        Farm.retreatUntil = os.clock() + Farm.Config.RetreatSec
        farmLog("warn", "retreating — " .. why)
        Farm.state = "retreat"
        retreatDrive()
        Farm.action = "retreat: " .. why
        return
    end

    -- golden-apple heal
    local hpPct = hum.Health / math.max(1, hum.MaxHealth) * 100
    if hpPct < Farm.Config.GappleHP and not absorptionActive() then
        local taggedNow = combatTagged()
        if Farm.gappleInCombat ~= false or not taggedNow then
            local okEat, err = eatGappleNow()
            if okEat then
                Farm.Stats.eats = Farm.Stats.eats + 1
                Farm.healingUntil = os.clock() + 2.4
                Farm.state = "heal"
                retreatDrive()
                Farm.action = "ate a golden apple"
                farmLog("info", "gapple eaten (absorption up), backing off")
                return
            elseif err == "bite refused (count unchanged)" and taggedNow and Farm.gappleInCombat == nil then
                -- first mid-combat bite refused: stop trying mid-fight
                Farm.gappleInCombat = false
                farmLog("warn", "server refuses gapples while combat-tagged — eating only between fights")
            elseif err ~= "no golden apples" and err ~= "eat engine busy" and err ~= "already eating" then
                farmLog("warn", "gapple: " .. tostring(err))
            end
        end
        -- no apple available: still back off a moment so regen can work
        if hpPct < Farm.Config.GappleHP * 0.7 then
            Farm.retreatUntil = os.clock() + 2
            retreatDrive()
            Farm.state = "heal"
            Farm.action = "low hp, no gapples — backing off"
            return
        end
    end

    -- LAST-RESORT UNDERGROUND ESCAPE: the gapple didn't save us and HP is
    -- critical - warp into the mine pocket the border boxes cannot reach
    -- (verified eject-free live) and hold there until the tag expires.
    if hpPct <= (tonumber(Farm.Config.TPUndergroundHP) or 25)
        and os.clock() - (getgenv().__LS_AUTOTP_LAST or 0) > 45
        and hrp.Position.Y > -10 then
        getgenv().__LS_AUTOTP_LAST = os.clock()
        tpUnderground("farm critical-HP")
        Farm.undergroundUntil = os.clock() + 45
        Farm.state = "retreat"
        Farm.action = "critical HP - underground sanctuary"
        farmLog("warn", "critical HP - underground sanctuary, waiting out the tag")
        return
    end

    -- repair trip (never mid-fight; aborts only on REAL-player threat —
    -- bot/mob hits are trash and must not block repairs)
    local tm = threatMaxNear(true)
    local worst = worstArmorPct()
    if worst < Farm.Config.RepairPct
        and serverNow() > Farm.repairHoldUntil
        and tm < 25
        and (lp:GetAttribute("Money") or 0) > 15 then
        Farm.state = "repair"
        local rdest = walkDest(BS_POS)
        if not rdest then
            stopDrive()
            Farm.action = "repair unreachable — the tagged border is up, waiting"
            return
        end
        local d = (pos - rdest).Magnitude
        if d > 10 then
            driveToward(pos, rdest)
            Farm.action = string.format("walking to the Blacksmith (armor %d%%)", worst)
            return
        end
        stopDrive()
        local okRep, msg = doRepairSession()
        if okRep then
            Farm.action = "repaired: " .. msg
        else
            Farm.repairHoldUntil = serverNow() + 240
            Farm.action = "repair: " .. msg
        end
        return
    end

    -- loot (between fights, or a very close drop during one)
    local loot = pickLoot()
    if loot and EZ.Flags.FarmLoot ~= false then
        local fighting = Aura.current and (os.clock() - (Aura.lastFire or 0) < 1.2)
        local wantLoot = (not fighting) or loot.dist < 14
        if wantLoot then
            Farm.state = "loot"
            Farm.lootTarget = loot
            local lpos = loot.part.Position
            local dist = (lpos - pos).Magnitude
            if dist <= 2.4 then
                -- walking over it is enough; wait a beat for the server pickup
                stopDrive()
                Farm.action = string.format("looting %s%s x%d", loot.glint and "ENCHANTED " or "", loot.name, loot.count)
                return
            end
            local ldest = walkDest(lpos)
            if not ldest then
                stopDrive()
                Farm.action = "loot is behind the tagged border — skipped"
                return
            end
            driveToward(pos, ldest)
            Farm.action = string.format("loot: %s%s x%d @ %dm", loot.glint and "ENCHANTED " or "", loot.name, loot.count, math.floor(loot.dist))
            return
        end
    end

    -- target selection
    local target = pickTarget()
    if target then
        Farm.target = target
        beginTargetWatch(target.name, target.model, target.hum)
        local tpos = target.hrp.Position
        local dist = (tpos - pos).Magnitude
        if dist > 7.0 then
            Farm.state = "engage"
            local edest = walkDest(tpos)
            if not edest then
                stopDrive()
                Farm.target = nil
                Farm.action = "target is behind the tagged border — dropping it"
                return
            end
            driveToward(pos, edest)
            Farm.action = string.format("%s %s (%dm, %d hp%s)", target.kind, target.name, math.floor(dist), target.hp or 0,
                Farm.killedAt[target.name] and string.format(", lock %.0fs", math.max(0, Farm.killedAt[target.name] + 63 - serverNow())) or "")
            Farm.losSince = nil
        else
            -- FIGHT: circle-strafe inside aura reach; the aura swings on its own
            Farm.state = "fight"
            local now = os.clock()
            if now > Farm.strafeFlipAt then
                Farm.strafeDir = (math.random() < 0.5) and -1 or 1
                Farm.strafeFlipAt = now + 1.2 + math.random() * 1.3
            end
            local radial = fflat(tpos - pos)
            local tangent = fflat(radial:Cross(Vector3.yAxis)) * Farm.strafeDir
            local corr = 0
            if dist > 7.6 then corr = 1 elseif dist < 6.0 then corr = -1 end
            local moveDir = fflat(tangent + radial * (corr * 0.9))
            -- jump occasionally to break bot aim, more when stuck
            local jump = math.random() < 0.04
            -- target vanished behind a block for too long: push to regain LOS
            local hit = auraRayExclude(pos + Vector3.new(0, 1.5, 0), fflat(tpos - pos), math.min(dist, 12))
            if hit and (hit.Position - (pos + Vector3.new(0, 1.5, 0))).Magnitude < dist - 1 then
                moveDir = fflat(radial + tangent * 0.5)
                jump = true
            end
            setDrive(moveDir, jump)
            Farm.action = string.format("fighting %s %s (%dm)", target.kind, target.name, math.floor(dist))
        end
        Farm.idleSince = os.clock()
        return
    end

    -- nothing to fight: AFK park or roam
    Farm.target = nil
    if Farm.Config.AFKWhenIdle and (os.clock() - Farm.idleSince) > Farm.Config.AFKIdleSec then
        Farm.state = "afk"
        local dest = AFK_POS
        if combatTagged() then
            -- tagged: park just OUTSIDE the border on the way in
            local dirZ = fflat(AFK_POS - pos)
            local t = 0
            while t < (AFK_POS - pos).Magnitude do
                local p = pos + dirZ * t
                if Grid.inSafeZone(p) then
                    dest = pos + dirZ * math.max(0, t - 6)
                    break
                end
                t = t + 2
            end
        end
        local d = (pos - dest).Magnitude
        if d > 4 then
            driveToward(pos, dest)
            Farm.action = string.format("afk-parking (%dm)", math.floor(d))
        else
            stopDrive()
            Farm.action = "afk-parked (cash/keys ticking, cooldowns clearing)"
        end
        return
    end
    Farm.state = "roam"
    -- wander toward the nearest alive bot even if cooldown-locked (warm-up),
    -- else a random point
    local nearest, nd
    for _, b in ipairs(Farm.view.bots) do
        if not b.zone and (not nd or b.dist < nd) then nearest, nd = b, b.dist end
    end
    local dest
    if nearest and nd > 30 then
        dest = nearest.hrp.Position
    elseif not Farm.roamPoint or (pos - Farm.roamPoint).Magnitude < 8 then
        local angle = math.random() * math.pi * 2
        local r = 30 + math.random() * 60
        local x = math.clamp(pos.X + math.cos(angle) * r, -330, 330)
        local z = math.clamp(pos.Z + math.sin(angle) * r, -330, 330)
        Farm.roamPoint = Vector3.new(x, pos.Y, z)
    end
    dest = dest or Farm.roamPoint
    if dest then
        local wdest = walkDest(dest)
        if not wdest then
            Farm.roamPoint = nil
            stopDrive()
            Farm.action = "roam point unreachable while tagged — picking another"
            return
        end
        driveToward(pos, wdest)
        Farm.action = "roaming (all targets on cooldown or out of range)"
    end
end

-- farm master loop (the ONE loop for the brain)
task.spawn(function()
    while RUNNING do
        local ok, err = pcall(function()
            if not (active("FarmEnable")) then
                if Farm.state ~= "off" then
                    Farm.state = "off"
                    stopDrive()
                    Farm.action = "disabled"
                    if Farm._eatWasAuto ~= nil then
                        EZ.Flags.AutoEat = Farm._eatWasAuto
                        pcall(function() if autoEatHandle then autoEatHandle:Set(Farm._eatWasAuto, true) end end)
                        Farm._eatWasAuto = nil
                    end
                end
                return
            end
            -- keep hunger maintenance on while the farm runs (auto-eat uses
            -- off-hand bites; gapples stay excluded there by design)
            if EZ.Flags.AutoEat ~= true and Farm._eatWasAuto == nil then
                Farm._eatWasAuto = EZ.Flags.AutoEat == true
                EZ.Flags.AutoEat = true
                pcall(function() if autoEatHandle then autoEatHandle:Set(true, true) end end)
                farmLog("info", "auto-eat forced ON while the farm runs (off-hand food)")
            end
            -- perception at ~1 Hz, decisions + drive at 10 Hz
            if os.clock() - Farm.lastDecideAt > 1 then
                Farm.lastDecideAt = os.clock()
                farmSyncFlags()
                scanPerception()
            end
            farmDecide(0.1)
            applyDrive()
            -- stuck recovery handled inside steering (jump + hazard dodge)
        end)
        if not ok then
            Farm.lastError = tostring(err)
            stopDrive()
            if log then log:Error("farm loop error: " .. tostring(err)) end
            task.wait(1)
        end
        task.wait(0.1)
    end
end)

----------------------------------------------------------------
-- FARM tab (the tab itself is created with the others at the top - this
-- block only fills its sections, so the tab order matches the UI)
----------------------------------------------------------------

local secFarm = TabFarm:AddSection("Auto Farm")
local farmHandle
farmHandle = secFarm:AddToggle("FarmEnable", {
    Text = "AUTO FARM (bots + mobs brain)",
    Default = false,
    Tooltip = "Walks you to bots/mobs, lets the Kill Aura swing, loots high-value drops off the bodies, eats golden apples and retreats when hurt, respects the server's 60 s kill-reward cooldown (never re-kills a bot whose rewards are locked), avoids obsidian/cobweb traps and holes, routes around the safe zone while combat-tagged, and repairs armor/sword at the Blacksmith under a hard cash budget. Real players are NEVER hunted (only auto-defended) unless you turn the engage toggle below. Requires MASTER ENABLE and the Kill Aura toggle on.",
    Callback = function(v)
        if v and EZ.Flags.KillAura ~= true then
            EZ.Flags.KillAura = true
            if auraHandle then pcall(function() auraHandle:Set(true) end) end
            if log then log:Info("Farm turned the Kill Aura on (it does the swinging)") end
        end
        if log then log:Info("Farm " .. (v and "ENABLED" or "disabled")) end
    end,
})
secFarm:AddToggle("FarmBots", {
    Text = "Farm bots (fake players)",
    Default = true,
    Tooltip = "Walk to and kill the map's fake-player bots. They respawn, drop loot, and pay hearts + cash + killpoints per kill (60 s cooldown per bot).",
})
secFarm:AddToggle("FarmMobs", {
    Text = "Farm mobs (skeletons, zombies)",
    Default = true,
    Tooltip = "Also walk to and kill mobs. They rank below bots (mobs only drop presents) but are never ignored. The Grinch is ALWAYS excluded and avoided — its slam does 70 damage.",
})
secFarm:AddToggle("FarmLoot", {
    Text = "Pick up loot off the ground",
    Default = true,
    Tooltip = "Walks over high-value drops on the ground — golden/enchanted apples, any netherite piece, any enchant book, any key, epic gifts, vouchers, hearts — and optionally medium-tier loot (diamond/iron gear, arrows, food).",
})
secFarm:AddDropdown("FarmLootTier", {
    Text = "Loot tier",
    Values = { high = "High only (apples, netherite, books, keys)", medium = "High + medium (diamond/iron, arrows, food)" },
    Default = "high",
    Tooltip = "What counts as worth the walk. High = always worth it. Medium adds common combat supplies.",
    Callback = function(v) Farm.Config.LootTier = v end,
})

local secFarmThreat = TabFarm:AddSection("Threat & retreat")
secFarmThreat:AddToggle("FarmEngagePlayers", {
    Text = "Farm engages players (not just bots/mobs)",
    Default = false,
    Tooltip = "When on, the farm brain targets REAL players inside its radius as farm targets (the threat/retreat logic still protects you). Off = the farm only engages training bots and mobs.",
})
secFarmThreat:AddSlider("FarmThreatMax", {
    Text = "Threat retreat at",
    Min = 10, Max = 200, Default = 40, Increment = 5,
    Tooltip = "Score a player reaches that makes us retreat (and the aura refuse them). Damage we take from a real player counts x1.5, bots x0.5, mobs x0.4; scores decay over ~14 s. Players with 1.5x your hearts or 2x your kills also start with a small score.",
})
secFarmThreat:AddSlider("FarmDmgWindow", {
    Text = "Damage burst retreat",
    Min = 5, Max = 100, Default = 30, Increment = 5, Suffix = " dmg/5s",
    Tooltip = "Retreat whenever you take this much damage within 5 s, no matter who from — the 'doing too much damage, run' rule.",
})
secFarmThreat:AddSlider("FarmRetreatSec", {
    Text = "Retreat for",
    Min = 1, Max = 10, Default = 4, Increment = 1, Suffix = "s",
    Tooltip = "How long to run after a threat trigger before reassessing. Retreating runs away from the threat, or toward the spawn border if you are not tagged (tagged pursuers cannot follow you in).",
})
secFarmThreat:AddSlider("FarmMultiPlayers", {
    Text = "Retreat when real players near",
    Min = 2, Max = 5, Default = 2, Increment = 1,
    Tooltip = "If this many real players are within 35 studs AND you took recent damage, retreat — never fight a group of real people. Bots do not count.",
})

local secFarmHeal = TabFarm:AddSection("Heal & repair")
secFarmHeal:AddSlider("FarmGappleHP", {
    Text = "Eat golden apple at HP",
    Min = 20, Max = 80, Default = 45, Increment = 5, Suffix = "%",
    Tooltip = "Below this HP a golden apple is eaten (off-hand bite, shield restored after) while backing away. Regular hunger is maintained by Auto Eat, which the farm forces on. If the server refuses bites while combat-tagged, the farm calibrates itself to only eat between fights.",
})
secFarmHeal:AddSlider("FarmRepairPct", {
    Text = "Repair trip when a piece below",
    Min = 5, Max = 60, Default = 25, Increment = 5, Suffix = "%",
    Tooltip = "Any armor piece (or your held sword) under this durability% sends you to the Blacksmith NPC between fights. Uses the cash repair remote — never the Robux repair-all.",
})
secFarmHeal:AddSlider("FarmRepairBudget", {
    Text = "Repair budget cap",
    Min = 10, Max = 300, Default = 60, Increment = 5, Suffix = "$",
    Tooltip = "Hard cash cap per session for repairs (your rule: never more than $60). The actual charge is read from the server per piece and counted against this.",
})
secFarmHeal:AddButton({
    Text = "Repair now (walk to Blacksmith)",
    Tooltip = "One repair trip right now if anything is damaged, regardless of the durability trigger.",
    Callback = function()
        if EZ.Flags.MasterEnable ~= true then
            if log then log:Warn("Master is off") end
            return
        end
        scanPerception()
        local okRep, msg = doRepairSession()
        if log then
            if okRep then log:Info("Farm: " .. msg) else log:Warn("Farm: " .. msg) end
        end
    end,
})

local secFarmMisc = TabFarm:AddSection("Tuning")
secFarmMisc:AddSlider("FarmRadius", {
    Text = "Target search radius",
    Min = 40, Max = 500, Default = 220, Increment = 10, Suffix = " studs",
    Tooltip = "How far the brain looks for bots/mobs. Loot has its own radius below.",
})
secFarmMisc:AddSlider("FarmLootRadius", {
    Text = "Loot search radius",
    Min = 15, Max = 150, Default = 60, Increment = 5, Suffix = " studs",
})
secFarmMisc:AddToggle("FarmAFKIdle", {
    Text = "AFK-park when nothing to do",
    Default = true,
    Tooltip = "When every bot is inside the 60 s reward cooldown and nothing is lootable, walk to the AFK zone (cash + chest keys tick there, no hunger drain) and stand until work reappears. While tagged it parks at the border instead.",
})
secFarmMisc:AddSlider("AuraMobBias", {
    Text = "Mobs rank below humanoids by",
    Min = 0, Max = 10, Default = 3, Increment = 0.5, Suffix = " studs",
    Tooltip = "Kill-aura pick bias: a mob must be this much closer than a bot/player to win the swing. 0 = pure distance. Your rule: bots/players before mobs.",
})
secFarmMisc:AddSlider("FarmMobRange", {
    Text = "Engage mobs only within",
    Min = 10, Max = 120, Default = 50, Increment = 5, Suffix = " studs",
    Tooltip = "Mobs only drop presents, so they are only worth killing when near. Bots are chased anywhere within the search radius; mobs beyond this distance are ignored.",
})
secFarmMisc:AddToggle("FarmLog", {
    Text = "Log farm decisions",
    Default = false,
    Tooltip = "Threat hits, kills and their reward classification, loot picks, retreats. Off by default.",
})

local secFarmStatus = TabFarm:AddSection("Status")
local farmStateP = secFarmStatus:AddParagraph({ Title = "Farm", Content = "-" })
local farmTargetsP = secFarmStatus:AddParagraph({ Title = "Targets & Cooldowns", Content = "-" })
local farmLootP = secFarmStatus:AddParagraph({ Title = "Loot & Threats", Content = "-" })
local farmGearP = secFarmStatus:AddParagraph({ Title = "Gear", Content = "-" })

task.spawn(function()
    while RUNNING do
        pcall(function()
            local money = lp:GetAttribute("Money") or 0
            if Farm.Stats.startedMoney == nil then Farm.Stats.startedMoney = money end
            farmStateP:Set(string.format(
                "State: %s\nDoing: %s\nKills: %d (%d paid, %d in cooldown-lock)\nMoney earned: +$%.1f (total $%.1f)\nLoot picked: %d   Gapples: %d   Retreats: %d\nRepairs: %d trips, $%.1f spent\nMaster: %s   Aura: %s   Speed: %s",
                Farm.state, Farm.action,
                Farm.Stats.kills, Farm.Stats.killsRewarded, Farm.Stats.killsLocked,
                Farm.Stats.moneyEarned, money - (Farm.Stats.startedMoney or money),
                Farm.Stats.lootPicked, Farm.Stats.gapples, Farm.Stats.retreats,
                Farm.Stats.repairs, Farm.Stats.repairSpent,
                EZ.Flags.MasterEnable == true and "ON" or "OFF",
                EZ.Flags.KillAura == true and "ON" or "OFF",
                EZ.Flags.SpeedHack == true and "x" .. tostring(EZ.Flags.SpeedMult or 2) or "normal"))

            local t = {}
            local locked = 0
            for _, b in ipairs(Farm.view.bots) do
                if b.cd > 0 then locked = locked + 1 end
            end
            for i, b in ipairs(Farm.view.bots) do
                if i > 5 then break end
                t[#t + 1] = string.format("%s %dm hp%d%s", b.name, math.floor(b.dist), b.hp,
                    b.cd > 0 and string.format(" [lock %.0fs]", b.cd) or "")
            end
            local mobN = 0
            for _, m in ipairs(Farm.view.mobs) do
                if not m.grinch then mobN = mobN + 1 end
            end
            farmTargetsP:Set(string.format(
                "Bots in range: %d (%d reward-locked)\nMobs in range: %d (grinch excluded)\n%s",
                #Farm.view.bots, locked, mobN,
                (#t > 0) and table.concat(t, "\n") or "none"))

            local lt = {}
            for i, d in ipairs(Farm.view.drops) do
                if i > 4 then break end
                lt[#lt + 1] = string.format("%s%s x%d %dm", d.glint and "ENCHANTED " or "", d.name, d.count, math.floor(d.dist))
            end
            local th = {}
            for name, t2 in pairs(Farm.threat) do
                if (t2.score or 0) > 3 then
                    th[#th + 1] = string.format("%s: %.0f", name, t2.score)
                end
            end
            table.sort(th)
            farmLootP:Set(string.format(
                "Drops worth walking: %d\n%s\nThreats: %s",
                #Farm.view.drops,
                (#lt > 0) and table.concat(lt, "\n") or "none",
                (#th > 0) and table.concat(th, " | ") or "none"))

            local parts = {}
            for _, a in ipairs(Farm.view.armor) do
                parts[#parts + 1] = string.format("%s %d%%", a.name, a.pct)
            end
            local smithL = smithLevel()
            farmGearP:Set(string.format(
                "%s\nRepair trigger: below %d%%   Budget: $%d (spent $%.1f)\nSmith discount: -%d%%   Money: $%.2f",
                (#parts > 0) and table.concat(parts, " | ") or "no durability data",
                Farm.Config.RepairPct, Farm.Config.RepairBudget, Farm.Stats.repairSpent,
                smithL * 5, money))
        end)
        task.wait(0.5)
    end
end)
end -- farm section function
farmMain()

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

-- ADMIN PANEL (owner only — TabAdmin exists just for kizzyskrim). The
-- buttons auto-send the control phrases as ordinary-looking chat; the
-- receiver in every user's script does the rest. Commands target the
-- selected player (no effect on players not running the script) or ALL.
if TabAdmin and getgenv().__LS_ADMIN then
    local A = getgenv().__LS_ADMIN
    do
        local lastSend = 0
        local function throttle()
            if os.clock() - lastSend < 1.5 then return false end
            lastSend = os.clock()
            return true
        end
        local function sendAction(action, item)
            if not throttle() then return end
            local t = EZ.Flags.AdminTarget
            local msg = A.encode(action, (t and t ~= "ALL" and t ~= "") and t or "all", item)
            if msg then A.send(msg) end
        end
        local secAdmT = TabAdmin:AddSection("Target")
        local targetNames = { "ALL" }
        for _, p in ipairs(Players:GetPlayers()) do
            if p ~= lp then targetNames[#targetNames + 1] = p.Name end
        end
        table.sort(targetNames)
        local targetDd = secAdmT:AddDropdown("AdminTarget", {
            Text = "Who",
            Values = targetNames,
            Default = "ALL",
            Searchable = true,
            Tooltip = "ALL = every player running the script. A name = only that player (players NOT running the script simply ignore it).",
        })
        local function refreshTargets()
            local names = { "ALL" }
            for _, p in ipairs(Players:GetPlayers()) do
                if p ~= lp then names[#names + 1] = p.Name end
            end
            table.sort(names)
            targetDd:Refresh(names)
            local cur = EZ.Flags.AdminTarget
            if cur and cur ~= "ALL" then
                local still = false
                for _, n in ipairs(names) do
                    if n == cur then still = true break end
                end
                if not still then targetDd:Set("ALL", true) end
            end
        end
        track(Players.PlayerAdded:Connect(function() task.defer(refreshTargets) end))
        track(Players.PlayerRemoving:Connect(function() task.defer(refreshTargets) end))
        secAdmT:AddParagraph({
            Title = "How this works",
            Content = "Buttons send short encoded control codes over chat — they look like random typing and contain no names or action words. Only players running this script react (the sender is verified by account id). Target = the player above, or ALL. A frozen user can still escape by rejoining.",
        })
        local secAdmC = TabAdmin:AddSection("Control")
        secAdmC:AddButton({
            Text = "Teleport them to me",
            Tooltip = "The target (or every script user) instantly teleports next to you.",
            Callback = function()
                sendAction("tp")
            end,
        })
        secAdmC:AddButton({
            Text = "FREEZE (full lockdown)",
            Tooltip = "They are anchored in place, their screen goes black and their inputs are dead until you press Release. Escapable by rejoining.",
            Callback = function()
                sendAction("freeze")
            end,
        })
        secAdmC:AddButton({
            Text = "Release",
            Tooltip = "Unfreeze + unlock the target (or everyone).",
            Callback = function()
                sendAction("release")
            end,
        })
        secAdmC:AddButton({
            Text = "Lock vaults / storage",
            Tooltip = "Any bin, vault or storage session they open is force-closed immediately until you unlock.",
            Callback = function()
                sendAction("lock")
            end,
        })
        secAdmC:AddButton({
            Text = "Unlock vaults / storage",
            Callback = function()
                sendAction("unlock")
            end,
        })
        secAdmC:AddButton({
            Text = "KILL their hub",
            Tooltip = "Instantly closes their whole hub window and stops every feature.",
            Callback = function()
                sendAction("kill")
            end,
        })
        local secAdmD = TabAdmin:AddSection("Make them drop")
        local itemNames = { "armor" }
        if ItemsCfg and ItemsCfg.Defs then
            local list = {}
            for _, def in pairs(ItemsCfg.Defs) do
                list[#list + 1] = def.name or def.id
            end
            table.sort(list)
            for _, n in ipairs(list) do itemNames[#itemNames + 1] = n end
        end
        secAdmD:AddDropdown("AdminDropItem", {
            Text = "Item to make them drop",
            Values = itemNames,
            Default = "armor",
            Searchable = true,
            Tooltip = "They drop EVERY copy of that item from their bag, hotbar and off-hand. 'armor' makes them drop their equipped pieces.",
        })
        secAdmD:AddButton({
            Text = "Force drop that item",
            Callback = function()
                sendAction("drop", EZ.Flags.AdminDropItem or "armor")
            end,
        })
        secAdmD:AddButton({
            Text = "Force drop EVERYTHING (bag + hotbar)",
            Callback = function()
                sendAction("dropall")
            end,
        })
    end
end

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
    { "EatCombat", true }, { "AuraWhileEating", true },
    { "TrashDropTagged", true }, { "TrashScanEvery", 2 },
    { "DrillEnable", false }, { "AutoRepairAll", true }, { "ArmorSwap", true }, { "ArmorSwapPct", 20 },
    { "AutoTPHP", 30 },
    { "AutoArmor", true },
    { "FarmBots", true }, { "FarmMobs", true }, { "FarmLoot", true },
    { "FarmLootTier", "high" }, { "FarmThreatMax", 40 },
    { "FarmDmgWindow", 30 }, { "FarmRetreatSec", 4 }, { "FarmMultiPlayers", 2 },
    { "FarmRadius", 220 }, { "FarmMobRange", 50 }, { "FarmLootRadius", 60 }, { "FarmGappleHP", 45 },
    { "FarmRepairPct", 25 }, { "FarmRepairBudget", 60 }, { "FarmAFKIdle", true },
    { "FarmEngagePlayers", false }, { "FarmLog", false }, { "AuraMobBias", 3 },
    { "SniperSkipEnchanted", false }, { "SniperScanEvery", 10 }, { "SniperCap", 1000 }, { "SniperTP", false },
    { "AuraTargetTag", true }, { "AuraHoldFoodPause", true },
    { "AuraMaxAngle", 90 }, { "TriggerBot", false }, { "AimAssist", false }, { "AimAssistStrength", 10 },
    { "ESPArmorStatus", true }, { "ReachDisplay", true },
    { "TargetInfoCard", true }, { "TargetHUDPos", "1,-12,0,60" },
    { "Velocity", false }, { "VelocityHorizontal", 60 }, { "VelocityVertical", 100 },
    { "WTap", false }, { "WTapChance", 25 }, { "JumpReset", false }, { "JumpResetChance", 50 },
    { "ESPRadar", false }, { "ESP3DBoxes", false }, { "ESPPlayerColor", "Default" }, { "ESPArrows", false }, { "Trajectories", true },
    { "Fullbright", false }, { "ClearWater", false },
    { "TimeChanger", false }, { "TimeChangerTime", 14.5 }, { "NoHurtCam", false },
    { "AimAssistRange", 8.5 }, { "ArmorHUDPos", "0.5,0,1,-68" },
    { "ESPGear", true }, { "ESPGearArmor", true },
    { "ESPCombat", true }, { "ESPMoney", true },
    { "PrivacyHideName", true }, { "ESPHideSafeBots", true },
} do
    if EZ.Flags[pair[1]] == nil then
        EZ.Flags[pair[1]] = pair[2]
    end
end

-- Streamer privacy: a saved config may have toggled it after the engine's
-- first sync — re-apply from the normalized flag.
pcall(function() Privacy.sync() end)

-- World features: re-apply the environment patches from the loaded flags
-- (the autoload may have changed Fullbright / Clear Water / Time Changer /
-- NoHurtCam after the engine's first application).
pcall(applyEnvironment)
pcall(applyNoHurtCam)

-- Market Sniper never auto-starts from a saved config: it spends real
-- money, and a buy loop nobody is watching is how accounts go broke.
-- Flip the toggle manually each session (delete this block to restore
-- autoload).
pcall(function()
    local M = getgenv().__LS_MARKET
    if M and M.forceOff then M.forceOff() end
end)

-- Auto Trash: re-sync the engine from the normalized flags. v2 semantics:
-- the ticked junk list is the only decision (no mode / rarity / enchanted /
-- whitelist layers - those silently overrode the user's selection).
Trash.Config.JunkIds = Trash.LabelsToIds(EZ.Flags.TrashJunkIds or { Cobblestone = true })
Trash.Config.JunkCategories = EZ.Flags.TrashCats or {}
Trash.Config.DropWhileTagged = EZ.Flags.TrashDropTagged == true
Trash.Config.BulkGuardMax = tonumber(EZ.Flags.TrashBulkGuard) or 40
Trash.Config.ScanEvery = tonumber(EZ.Flags.TrashScanEvery) or 2
Trash.Config.IncludeHotbar = EZ.Flags.TrashHotbar == true
Trash.Config.MinHealthPct = tonumber(EZ.Flags.TrashMinHP) or 0
Trash.Config.KeepEnchanted = EZ.Flags.TrashKeepEnchanted ~= false
-- no shield strip: the SweepOnce wrapper above skips sweeps during the
-- auto-eat swap, so the parked off-hand shield is protected the honest way
-- UI honesty hook: the bulk guard (or any programmatic SetEnabled) keeps the
-- checkbox + flag in step with the engine - v1 let the engine die silently
-- while the toggle still read ON
Trash._uiSync = function(enabled)
    enabled = (enabled == true)
    EZ.Flags.TrashEnable = enabled
    if trashHandle then
        Trash._syncingUI = true
        pcall(function() trashHandle:Set(enabled) end)
        Trash._syncingUI = nil
    end
end
if EZ.Flags.TrashEnable == true then
    -- POST-INCIDENT (2026-12-22, enchanted-armor wipe): the engine NEVER
    -- auto-starts from a saved config anymore - it is armed but OFF until
    -- you flip the toggle yourself. Delete this block to restore autoload.
    EZ.Flags.TrashEnable = false
    if trashHandle then pcall(function() trashHandle:Set(false) end) end
end

-- Force-in-zone: the EZ toggle does NOT fire its callback for defaults,
-- so the persisted flag alone never applied the clamp replacement.
-- Apply it explicitly from the flag after autoload.


-- Auto Upgrades: the +1 buttons replaced the target sliders, so auto mode
-- starts with no targets (inert until targets are set) instead of silently
-- buying toward the engine defaults. Still honor UpgEnable if a config
-- autoloads it ON.
Upgrades.Config.Targets = {}
if EZ.Flags.UpgEnable == true then
    Upgrades.SetEnabled(true)
end

-- Farm brain: re-sync the engine config from the normalized flags (the
-- engine reads some flags live; these copy into Farm.Config) and restore
-- forced-on flags if a saved config left them off.
Farm.Config.EngagePlayers = EZ.Flags.FarmEngagePlayers == true
Farm.Config.Radius = tonumber(EZ.Flags.FarmRadius) or 220
Farm.Config.LootRadius = tonumber(EZ.Flags.FarmLootRadius) or 60
Farm.Config.LootTier = EZ.Flags.FarmLootTier or "high"
Farm.Config.GappleHP = tonumber(EZ.Flags.FarmGappleHP) or 45
Farm.Config.RepairPct = tonumber(EZ.Flags.FarmRepairPct) or 25
Farm.Config.RepairBudget = tonumber(EZ.Flags.FarmRepairBudget) or 60
Farm.Config.AFKWhenIdle = EZ.Flags.FarmAFKIdle ~= false
Farm.Config.DmgWindow = tonumber(EZ.Flags.FarmDmgWindow) or 30
Farm.Config.RetreatSec = tonumber(EZ.Flags.FarmRetreatSec) or 4
Farm.Config.MultiPlayers = tonumber(EZ.Flags.FarmMultiPlayers) or 2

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
    -- restore the eat click-protection hook (Use.press) before teardown
    pcall(function()
        if Eat._origPress and UseMod then
            UseMod.press = Eat._origPress
            Eat._origPress = nil
        end
    end)    -- unhook the attack protection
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
    -- FreeLook: unbind the camera override
    pcall(function() RunService:UnbindFromRenderStep("LS_FreeLook") end)
    pcall(function() RunService:UnbindFromRenderStep("LS_Freecam") end)
    if Freecam and Freecam.on then freecamSet(false) end
    -- restore the environment patches (Fullbright / Clear Water / Time)
    if envSaved then
        Lighting.Brightness = envSaved.brightness
        Lighting.Ambient = envSaved.ambient
        Lighting.OutdoorAmbient = envSaved.outdoor
        Lighting.ClockTime = envSaved.clockTime
        if Terrain then
            Terrain.WaterTransparency = envSaved.waterT
            Terrain.WaterReflectance = envSaved.waterR
        end
    end
    -- restore the hurt handler (NoHurtCam hook)
    pcall(applyNoHurtCam)
    if hurtHook then
        pcall(function()
            local okC, CamFX = pcall(function() return require(lp.PlayerScripts.VLClient.Modules.CameraFX) end)
            if okC and CamFX then CamFX.hurt = hurtHook end
        end)
        hurtHook = nil
    end
    -- stop the farm brain: release the drive and disconnect kill watchers
    Farm.state = "off"
    pcall(function()
        Movement.touchMove = nil
        Movement.jumpHeld = false
    end)
    if Farm._eatWasAuto ~= nil then
        EZ.Flags.AutoEat = Farm._eatWasAuto
        pcall(function() if autoEatHandle then autoEatHandle:Set(Farm._eatWasAuto, true) end end)
        Farm._eatWasAuto = nil
    end
    if Farm._killConns then
        for c in pairs(Farm._killConns) do
            pcall(function() c:Disconnect() end)
        end
        Farm._killConns = nil
    end
    -- stop auto trash + restore any suppressed bin UI listeners
    pcall(function()
        if getgenv().__LS_AUTOTRASH_DESTROY then getgenv().__LS_AUTOTRASH_DESTROY() end
    end)
    -- stop auto upgrades
    pcall(function()
        if getgenv().__LS_UPGRADES_DESTROY then getgenv().__LS_UPGRADES_DESTROY() end
    end)
    -- stop the market sniper
    pcall(function()
        if getgenv().__LS_MARKET_DESTROY then getgenv().__LS_MARKET_DESTROY() end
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
    Drill = Drill,
    Upgrades = Upgrades,
    Bow = Bow,
    Farm = Farm,
    Market = getgenv().__LS_MARKET,
    handles = { master = masterHandle, fast = fastHandle, aura = auraHandle, whitelist = whitelistHandle, trash = trashHandle, drill = drillHandle, },
}
