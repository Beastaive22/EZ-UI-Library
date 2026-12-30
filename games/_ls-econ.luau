-- LS ECONOMY SUBSYSTEM: Auto Trash engine + Auto Upgrades engine.
-- Loaded by the core module with the shared state passed as varargs —
-- this chunk gets its own Luau register budget.
local SHARED = ...
local EZ = SHARED.EZ
local lp = SHARED.lp
local Players = SHARED.Players
local State = SHARED.State
local Items = SHARED.Items
local Rules = SHARED.Rules
local Net = SHARED.Net
local VL = SHARED.VL
local VLRemotes = SHARED.VLRemotes
local HttpService = SHARED.HttpService
local log = SHARED.log
local track = SHARED.track
local RUNNING = SHARED.running()
local UpgradesCfg = SHARED.UpgradesCfg
local game = SHARED.game

local MenuCommand = Net and Net.get and Net.get("MenuCommand")
local BinOpen = Net and Net.get and Net.get("BinOpen")
local BinQuick = Net and Net.get and Net.get("BinQuick")
local BinClose = Net and Net.get and Net.get("BinClose")
local InvSync = Net and Net.get and Net.get("InvSync")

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


end
SHARED.econLoaded = true