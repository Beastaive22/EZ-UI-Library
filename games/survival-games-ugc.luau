-- Survival Games: AFK frame-lock strike + retreat/heal + auto requeue (Potassium autoexec)
-- Play-Again teleports to a new server, so this must start itself again in every DataModel
if game.GameId ~= 10777148863 then return end
if not game:IsLoaded() then game.Loaded:Wait() end
local RS = game:GetService("ReplicatedStorage")
-- one copy per DataModel: the canary lives on ReplicatedStorage and dies with the DataModel.
-- It is claimed LAST, just before the window is built: a run that gives up early must not
-- leave the claim behind, or nothing ever starts here (autoexec sees "already loaded").
local canary = RS:FindFirstChild("SG_Canary")
if canary and canary:GetAttribute("Loaded") == true then return end
canary = Instance.new("BindableEvent")
canary.Name = "SG_Canary"

local Players = game:GetService("Players")
local LP = Players.LocalPlayer

local Client = LP:WaitForChild("PlayerScripts", 15)
Client = Client and Client:WaitForChild("Client", 15)
if not Client then canary:Destroy() return end
local S = { Enabled = true, Attack = true, Refusals = 0, Strikes = 0, State = "init", Target = "-", Log = {},
    Requeues = 0, Results = {} }
getgenv().SG = S

local LOG_FILE = "sg-afk.log" -- workspace/sg-afk.log: outlives the DataModel, so rounds can be compared
local function log(msg)
    local line = string.format("%s %s %s", game.JobId:sub(1, 8), S.Place or "init", msg)
    S.Log[#S.Log + 1] = string.format("%.1f %s", os.clock() % 10000, msg)
    if #S.Log > 30 then table.remove(S.Log, 1) end
    pcall(appendfile, LOG_FILE, os.date("%H:%M:%S ") .. line .. "\n")
    if S.OnLog then S.OnLog(msg) end -- the window's console, if a window was built
end
S.Place = "arena"

local Shared = RS:WaitForChild("Shared", 15)
local function sh(path)
    local n = Shared
    for seg in string.gmatch(path, "[^.]+") do n = n and n:WaitForChild(seg, 15) end
    return n and require(n)
end
local Remotes = sh("Net.Remotes")
if not Remotes then canary:Destroy() return end

-- manual kill switch; the loops below all exit on S.Enabled = false
local conns = {}
local function unloadEngine()
    S.Enabled = false
    for c in pairs(conns) do pcall(function() c:Disconnect() end) end
    S.State = "unloaded"
    -- the name is only released while it is still ours: a newer copy may have taken it already
    if getgenv().SG_Unload == unloadEngine then getgenv().SG_Unload = nil end
    pcall(function() canary:Destroy() end)
end
getgenv().SG_Unload = unloadEngine
-- the claim: taken here, with the state, the log and the unload switch all in place
canary.Parent = RS
canary:SetAttribute("Loaded", true)

-- LOBBY PHASE: the lobby is a separate place with its own scripts (LobbyController, no
-- Combat/MatchController). Press PLAY (the lobby PLAY button's own call, rate-limited 2/s by
-- the server) until the queue launches us; the teleport starts this file again in the arena.
local settled = os.clock()
while not (Client:FindFirstChild("Intake") or Client:FindFirstChild("Combat")) and os.clock() - settled < 30 do
    task.wait(0.25)
end
-- The lobby loop runs in its own thread and the file goes on to build the window: a hub
-- module that showed nothing in the lobby would look dead there.
local isLobby = Client:FindFirstChild("Intake") ~= nil and Client:FindFirstChild("Combat") == nil
if isLobby then
task.spawn(function()
    local Lobby = require(Client.Controllers.LobbyController)
    S.Place = "lobby"
    log("lobby: joining queue")
    local lastTry, refused = -math.huge, 0
    while S.Enabled and Remotes do
        local ok, st = pcall(Lobby.status)
        st = ok and type(st) == "table" and st or {}
        S.State = "lobby:" .. tostring(st.state)
        if st.state == "idle" and os.clock() - lastTry > 3 + refused * 6 then
            lastTry = os.clock()
            local joined, why = Remotes.invoke("QueueJoin")
            if joined then
                refused, S.Requeues = 0, S.Requeues + 1
                log("lobby: queue joined")
            else
                refused = refused + 1
                log("lobby: QueueJoin refused: " .. tostring(why))
            end
        end
        task.wait(1)
    end
end)
end

-- settings: a table, not locals, so the window's controls can write them at any time. Declared
-- before the phase split: the window needs it in the lobby too.
local cfg = {
    SETTLE_S = 0.5, -- retreat only; the attack lock has no delay
    MAX_TP_DIST = math.huge, -- AFK: no distance cap, the last player must be reachable or the match never ends
    BEHIND_DIST = 4.5,
    HEAL_PCT = 45,
    FULL_PCT = 100,
    MAX_REFUSALS = 6,
    AIM_GRACE_S = 0.5, -- strike anyway if the aim has not converged by then
    PREFER_BOTS = true,
    USE_CHESTS = true, -- Pickups is empty when a round begins: chests are the round-start weapon
}

-- ARENA PHASE. The modules are loaded first; everything after that is skipped in the lobby and
-- in a round where one of them never loads, and the window is still built either way. The
-- engine body keeps its own indentation: it is the engine that has run live, untouched.
local function mod(name)
    local node = Client
    for seg in string.gmatch(name, "[^.]+") do
        node = node and node:WaitForChild(seg, 15)
    end
    return node and require(node)
end
-- the lobby has none of these: waiting 15 s per module there would keep the window from
-- appearing for over a minute, so in the lobby they are simply not loaded
local Hand = not isLobby and mod("Combat.Hand") or nil
local Strikes = not isLobby and mod("Combat.Strikes") or nil
local Holds = not isLobby and mod("Combat.Holds") or nil
local Match = not isLobby and mod("Controllers.MatchController") or nil
local Camera = not isLobby and mod("Controllers.CameraController") or nil
local Context = not isLobby and mod("Effects.Context") or nil
local Inv = not isLobby and mod("Controllers.InventoryController") or nil
local Strike = not isLobby and sh("Logic.Strike") or nil
local Items = not isLobby and sh("Config.Items") or nil
-- a missing module must not end the file: the window is still built below, and the main
-- loop is simply never started
local arenaReady = (Hand and Strikes and Holds and Camera and Context and Inv and Match and Remotes and Strike and Items) ~= nil

if arenaReady then

local function char() return LP.Character end
local function root() local c = char() return c and c:FindFirstChild("HumanoidRootPart") end
local function hum() local c = char() return c and c:FindFirstChildOfClass("Humanoid") end
local function hpPct() local h = hum() return h and h.MaxHealth > 0 and h.Health / h.MaxHealth * 100 or 0 end
local function meAlive() return char() ~= nil and char():GetAttribute("Alive") == true end
local function isBot(m) return Players:FindFirstChild(m.Name) == nil end
local function freeze()
    local r = root()
    if r then r.AssemblyLinearVelocity = Vector3.zero r.AssemblyAngularVelocity = Vector3.zero end
end
-- aim by queueing a look DELTA through the game's own input queue, so the camera controller stays
-- the only writer of camera angles (calling setAngles every frame fights it and flickers)
-- measured 2026-12-12: a queued dx turns yaw by -0.01396 rad per unit, linear up to dx=100.
-- yaw = wrap(yaw - rad(dx*sens)), pitch = pitch + rad(-dy*sens) in the game camera loop
local LOOK_GAIN = -0.01396
local LOOK_STEP = 230 -- units per frame; a full half-turn (pi rad) lands in ONE frame: a hard lock
local function aimAt(pos)
    local r = root()
    if not r or type(Camera.addLookInput) ~= "function" then return end
    local u = pos - r.Position
    if u.Magnitude < 0.5 then return end
    local wantYaw = math.atan2(-u.X, -u.Z)
    local wantPitch = math.asin(math.clamp(u.Y / u.Magnitude, -1, 1))
    local yaw, pitch = Camera.angles()
    if type(yaw) ~= "number" or type(pitch) ~= "number" then return end
    local dYaw = (wantYaw - yaw + math.pi) % (2 * math.pi) - math.pi
    local dPitch = wantPitch - pitch
    -- game loop: yaw -= dx*gain, pitch += -dy*gain (measured: dy=-10 turns pitch +0.14 rad)
    Camera.addLookInput(Vector2.new(
        math.clamp(dYaw / LOOK_GAIN, -LOOK_STEP, LOOK_STEP),
        math.clamp(dPitch / LOOK_GAIN, -LOOK_STEP, LOOK_STEP)))
    return math.abs(dYaw) < 0.12 and math.abs(dPitch) < 0.12 -- true once the aim has converged
end
local function groundAt(pos, up)
    local rp = workspace:Raycast(pos + Vector3.new(0, up, 0), Vector3.new(0, -up * 2, 0))
    return rp and rp.Position + Vector3.new(0, 3, 0) or pos
end

-- nearest alive enemy: bots first, never my own team
local function pickTarget()
    local r = root()
    if not r then return nil, "-" end
    local myTeam = char():GetAttribute("Team")
    local bBot, dBot, bAny, dAny = nil, math.huge, nil, math.huge
    for _, m in Context.enemyBodies() do
        if m:GetAttribute("Alive") == true and m:GetAttribute("Team") ~= myTeam then
            local h = m:FindFirstChildOfClass("Humanoid")
            if h and h.Health > 0 then
                local d = (m:GetPivot().Position - r.Position).Magnitude
                if d <= cfg.MAX_TP_DIST then
                    if d < dAny then bAny, dAny = m, d end
                    if isBot(m) and d < dBot then bBot, dBot = m, d end
                end
            end
        end
    end
    -- bots first when preferred, otherwise simply whoever is nearest
    local t = cfg.PREFER_BOTS and bBot or bAny
    return t, t and (isBot(t) and "bot" or "player") or "-"
end

-- stand behind the target, facing their back
local function tpBehind(m)
    local r = root()
    if not r then return false end
    local piv = m:GetPivot()
    local back = -Vector3.new(piv.LookVector.X, 0, piv.LookVector.Z)
    if back.Magnitude < 1e-3 then back = Vector3.zAxis end
    local spot = groundAt(piv.Position + back.Unit * cfg.BEHIND_DIST, 12)
    r.CFrame = CFrame.lookAt(spot, Vector3.new(piv.Position.X, spot.Y, piv.Position.Z))
    freeze()
    return true
end

-- farthest ring point from every living enemy
local function safeSpot()
    local foes = {}
    for _, m in Context.enemyBodies() do
        if m:GetAttribute("Alive") == true then foes[#foes + 1] = m:GetPivot().Position end
    end
    if #foes == 0 then return nil end
    local best, bestScore = nil, -1
    for radius = 80, 400, 80 do
        for k = 1, 24 do
            local a = (k - 1) * math.pi / 12
            local c = Vector3.new(math.cos(a) * radius, 0, math.sin(a) * radius)
            local nearest = math.huge
            for _, p in foes do
                local d = (c - p).Magnitude
                if d < nearest then nearest = d end
            end
            if nearest > bestScore then best, bestScore = c, nearest end
        end
    end
    return best
end

local function tpSafe()
    local r = root()
    local spot = safeSpot()
    if not r or not spot then return false end
    r.CFrame = CFrame.new(groundAt(spot, 300))
    freeze()
    return true
end

-- melee weapon in a hotbar slot that has a strike profile (bows/blowgun have none)
local function weaponSlot()
    local st = Inv.get()
    if type(st) ~= "table" or type(st.hotbar) ~= "table" then return nil end
    for i = 1, 6 do
        local s = st.hotbar[i]
        if type(s) == "table" and type(s.item) == "string" and Strike.profile(s.item) then return i end
    end
    return nil
end

-- no weapon at all: run over the nearest weapon pickup (the server collects it)
local function grabWeapon()
    local r = root()
    if not r then return false end
    local best, bestD = nil, math.huge
    local folder = workspace:FindFirstChild("Pickups")
    if not folder then return false end -- no pickups at all: the chest fallback takes over
    for _, p in ipairs(folder:GetChildren()) do
        if Strike.profile(p:GetAttribute("Item")) then
            local d = (p:GetPivot().Position - r.Position).Magnitude
            if d < bestD then best, bestD = p, d end
        end
    end
    if not best then
        if not S.NoGrab then
            S.NoGrab = true -- one line per round, so an idle round says why instead of staying silent
            log(string.format("no weapon pickup: %d pickups, none with a strike profile", #folder:GetChildren()))
        end
        return false
    end
    S.NoGrab = nil
    log("grab: " .. tostring(best:GetAttribute("Item")))
    r.CFrame = CFrame.new(groundAt(best:GetPivot().Position, 12))
    freeze()
    return true
end

local function ensureWeapon()
    if Hand.state.class ~= "hands" then return true end
    local slot = weaponSlot()
    if slot then
        Inv.select(slot)
        task.wait(0.5)
        return Hand.state.class ~= "hands"
    end
    return false
end

-- CHESTS: the other weapon source. workspace.Pickups only holds what has already been dropped
-- (seen live: 40 closed chests on the map, hotbar empty, Pickups empty). The cards a chest
-- reveals are the ChestOpen reply, which only ChestController sees, so keep the latest reply
-- by wrapping the game's own invoke (an unlocked plain table; installed once per DataModel).
local ChestCtl = Client:FindFirstChild("Controllers") and Client.Controllers:FindFirstChild("ChestController")
ChestCtl = ChestCtl and require(ChestCtl)
local ChestReply = nil
local ChestBad = {} -- chest ids that answered with nothing worth taking; skipped from then on
local ChestOpen = {} -- chest id -> the ChestOpen reply we already hold (cards, startsAt)
local ChestThaw = {} -- chest id -> how many times it has answered Frozen/NotYet in a row
if ChestCtl and not Remotes.__sgInvokeWrapped then
    local orig = Remotes.invoke
    -- the game calls this with a dot (Remotes.invoke("ChestOpen", id)): the first argument IS
    -- the remote name, so match on it instead of assuming a self parameter
    Remotes.invoke = function(...)
        local name = ...
        local a, b, c = orig(...)
        if name == "ChestOpen" then ChestReply = { ok = a, why = b, open = c, at = os.clock() } end
        return a, b, c
    end
    Remotes.__sgInvokeWrapped = true
end
local ChestLogged = false
-- cards from a ChestOpen reply; its shape is not declared anywhere (Types/Chest is an empty
-- stub), so the first real reply is logged raw and both an array and a `cards` field are read
local function chestCards(open)
    if type(open) ~= "table" then return nil end
    if not ChestLogged then
        ChestLogged = true
        local parts = {}
        for k, v in pairs(open) do
            parts[#parts + 1] = tostring(k) .. "=" .. (type(v) == "table" and "table" or tostring(v))
        end
        log("chest reply keys: " .. table.concat(parts, " "))
    end
    local list = open.cards
    if type(list) ~= "table" then
        list = {}
        for _, v in ipairs(open) do list[#list + 1] = v end
    end
    local out = {}
    for _, c in ipairs(list) do
        if type(c) == "table" and type(c.item) == "string" then out[#out + 1] = c end
    end
    return out
end
-- nearest closed, unlocked chest. A chest that is being opened is no longer "closed", so the
-- one in progress is returned first: seen live as a chest answering with cards and the engine
-- walking to the next one before taking from it.
local currentChest = nil -- the chest we have opened or are waiting to open, until it is done
local function closedChest()
    local r = root()
    local folder = workspace:FindFirstChild("Chests")
    if not r or not folder then return nil end
    local best, bestD = nil, math.huge
    local n = 0
    for _, x in ipairs(folder:GetChildren()) do
        local id = x:GetAttribute("ChestId")
        if x == currentChest and not ChestBad[id] then
            return x, (x:GetPivot().Position - r.Position).Magnitude, 1
        end
        if x:GetAttribute("ChestState") == "closed" and x:GetAttribute("Locked") ~= true then
            n = n + 1
            local d = (x:GetPivot().Position - r.Position).Magnitude
            if d < bestD and not ChestBad[id] then best, bestD = x, d end
        end
    end
    return best, bestD, n
end
-- one chest per call: stand on it, open it through the game's own controller, take the
-- first weapon card. Returns true when a take was sent (the hotbar is re-read next frame).
-- Every call resumes the chest in progress; currentChest is cleared when it is done or given up.
local function lootChest()
    local x, dist = closedChest()
    local r = root()
    if not x or not r then return false end
    currentChest = x
    if not ChestCtl then
        if not S.NoChestCtl then S.NoChestCtl = true log("chests: no ChestController in this place") end
        return false
    end
    local id = x:GetAttribute("ChestId")
    if not id then return false end
    -- stand right on it: the head must be within the chest reach and in sight. dist is from the
    -- HumanoidRootPart; the spot below puts it ~4.6 studs from the chest pivot, and the previous
    -- offset (0,4.5,5) never came under 7 against a test of 6, so "am I there" is 8
    local spot = x:GetPivot().Position + Vector3.new(0, 3.5, 3)
    if dist > 8 then
        log(string.format("chest: going to %s (%.0f studs)", tostring(id), dist))
        r.CFrame = CFrame.lookAt(spot, x:GetPivot().Position)
        freeze()
        return false
    end
    -- an opened chest is open for a while: take from the reply we already have
    local rep = ChestOpen[id]
    if not rep then
        ChestReply = nil
        ChestCtl.open(id)
        task.wait(0.6)
        rep = ChestReply
        ChestReply = nil
        if not rep or not rep.ok then
            local why = rep and tostring(rep.why) or "no reply"
            -- Three reasons are timing, not a verdict on the chest, so stay put and ask again
            -- (bounded: one that never clears is given up):
            --   Frozen/NotYet: the game's own "NOT YET" (its reason table maps both to that
            --     toast). Seen live as seven chests in a row answering Frozen while the old
            --     code ran to the next one each time.
            --   no reply: not the server at all. ChestController.open() returns without
            --     invoking while another open is still in flight, or when this chest is already
            --     revealed on the client (its open(), line 1382). Seen as "no reply" one second
            --     after arriving at a chest, which was then blacklisted for our own timing.
            if why == "no reply" or why == "Frozen" or why == "NotYet" then
                ChestThaw[id] = (ChestThaw[id] or 0) + 1 -- per chest: one chest's wait is not another's
                if ChestThaw[id] <= 10 then
                    task.wait(0.5)
                    return false
                end
                log("chest " .. tostring(id) .. ": still " .. why .. " after " .. (ChestThaw[id] - 1) * 1.1 .. "s, moving on")
            end
            -- TooFar/Claimed/Empty/Locked: no use to us, move on
            ChestBad[id] = true
            currentChest = nil
            log("chest " .. tostring(id) .. ": " .. why)
            return false
        end
        ChestOpen[id] = rep
        ChestThaw[id] = nil
    end
    local open = rep.open
    -- cards cannot be taken the instant a chest opens: the server unlocks them at startsAt,
    -- which is on the server clock (the game compares it with GetServerTimeNow)
    local waitS = (type(open.startsAt) == "number" and open.startsAt or 0) - workspace:GetServerTimeNow()
    if waitS > 0 then
        if not S.ChestWait or S.ChestWait ~= id then
            S.ChestWait = id
            log(string.format("chest %s: opens in %.1fs", tostring(id), waitS))
        end
        task.wait(math.min(waitS, 1.5))
        return false
    end
    S.ChestWait = nil
    local cards = chestCards(open)
    if not cards or #cards == 0 then
        ChestBad[id] = true
        currentChest = nil
        return false
    end
    for i, c in ipairs(cards) do
        if not c.taken and Strike.profile(c.item) then
            local took, why = Remotes.invoke("ChestTake", id, i, c.item)
            if took then
                c.taken = true
                currentChest = nil -- armed: this chest is done with
                log("chest " .. tostring(id) .. ": take " .. c.item)
                return true
            end
            log("chest " .. tostring(id) .. ": take " .. c.item .. " refused: " .. tostring(why))
            if why == "NotYet" then return false end -- unlocked a moment late: try again
            c.taken = true -- Taken/Changed/Full/None: this card is gone
        end
    end
    ChestBad[id] = true -- nothing left to fight with in this one
    currentChest = nil
    return false
end

-- food: best hotbar slot by heal amount
local function foodSlot()
    local st = Inv.get()
    if type(st) ~= "table" or type(st.hotbar) ~= "table" then return nil end
    local best, bestHeal = nil, -1
    for i = 1, 6 do
        local s = st.hotbar[i]
        if type(s) == "table" and type(s.item) == "string" then
            local def = Items.byId[s.item]
            local food = def and def.food
            if food and type(food.heal) == "number" and food.heal > bestHeal then
                best, bestHeal = i, food.heal
            end
        end
    end
    return best
end

-- one eat: select the food slot, hold UseBegin for the food's eat time, release
local function eatOnce()
    local slot = foodSlot()
    if not slot then return false end
    local st = Inv.get()
    local def = Items.byId[st.hotbar[slot].item]
    local eatS = (def.food.eatS or 1) + 0.25
    Inv.select(slot)
    task.wait(0.35) -- equip
    if Hand.state.class ~= "food" then return false end
    Holds.eatBegin()
    task.wait(eatS)
    Holds.eatEnd(false) -- let it finish, no cancel
    task.wait(0.25)
    return true
end

local function healUp()
    S.State = "heal"
    log("heal: start at " .. math.floor(hpPct()) .. "%")
    if not tpSafe() then log("heal: no safe spot") return end
    task.wait(cfg.SETTLE_S)
    local t0 = os.clock()
    while S.Enabled and meAlive() and os.clock() - t0 < 30 do
        if hpPct() >= cfg.FULL_PCT - 0.5 then break end
        -- threatened? move again
        local r = root()
        local close = false
        if r then
            for _, m in Context.enemyBodies() do
                if m:GetAttribute("Alive") == true and (m:GetPivot().Position - r.Position).Magnitude < 40 then
                    close = true
                    break
                end
            end
        end
        if close then
            log("heal: enemy close, moving")
            tpSafe()
            task.wait(cfg.SETTLE_S)
        end
        if foodSlot() then
            eatOnce()
        else
            task.wait(0.5) -- regen is 4 HP/s after 10 s
        end
    end
    log("heal: done at " .. math.floor(hpPct()) .. "%")
end

-- lock: stand at a fixed point behind the target every frame and strike whenever the
-- weapon is ready (the game's own cadence) until the target is dead
local Heartbeat = game:GetService("RunService").Heartbeat
local lastKillAt = nil -- os.clock() of the last target we brought down; set in fight(), read by the
-- refusal listener below, so it has to be declared above both
local function fight()
    if Hand.state.class == "hands" then
        S.State = "weapon"
        if not ensureWeapon() then
            -- a weapon on the ground first, otherwise a closed chest
            if not grabWeapon() and cfg.USE_CHESTS then lootChest() end
            task.wait(0.8)
        end
        return
    end
    local t, kind = pickTarget()
    if not t then
        S.State = "idle"
        S.Target = "-"
        return
    end
    S.Target = t.Name .. "(" .. kind .. ")"
    local aimSince = nil
    while S.Enabled and meAlive() do
        local h = t:FindFirstChildOfClass("Humanoid")
        if t:GetAttribute("Alive") ~= true or not h or h.Health <= 0 then
            S.Kills = (S.Kills or 0) + 1
            lastKillAt = os.clock()
            log("target down: " .. t.Name)
            return
        end
        if hpPct() < cfg.HEAL_PCT or Hand.state.class == "hands" then return end
        if not tpBehind(t) then return end
        local head = t:FindFirstChild("Head")
        local aimed = aimAt(head and head.Position or t:GetPivot().Position + Vector3.new(0, 1.5, 0))
        -- seen live: a stuck aim meant a whole round with 0 swings, so give up waiting
        if aimed then aimSince = nil elseif not aimSince then aimSince = os.clock() end
        if (aimed or os.clock() - aimSince > cfg.AIM_GRACE_S) and Strikes.ready(os.clock()) then
            S.State = "strike"
            Strikes.try("strike")
            S.Strikes = S.Strikes + 1
        else
            S.State = "lock"
        end
        Heartbeat:Wait()
    end
end

-- server verdicts
local refuseTimes = {}
local conn = Remotes.onClient("CombatConfirm", function(pkt)
    if type(pkt) == "table" and pkt.refused ~= nil then
        local now = os.clock()
        S.Refusals = S.Refusals + 1
        -- "Dead" right after a target went down is the killing blow confirming, not a fault:
        -- seen live as four kills in 8s each paired with REFUSED Dead, which tripped the cap on
        -- the best round of the session. Only a Dead within 2s of our own kill is excused, so a
        -- Dead at any other time still counts. It always counts in the total.
        if pkt.refused == "Dead" and lastKillAt and now - lastKillAt <= 2 then
            return
        end
        refuseTimes[#refuseTimes + 1] = now
        log("REFUSED " .. tostring(pkt.refused))
        for i = #refuseTimes, 1, -1 do
            if now - refuseTimes[i] > 60 then table.remove(refuseTimes, i) end
        end
        if #refuseTimes >= cfg.MAX_REFUSALS then
            S.Attack = false -- pauses attacking only; the AFK requeue must keep working
            S.State = "stopped:refusals"
            log("STOP: " .. #refuseTimes .. " refusals in 60s")
        end
    end
end)

conns[conn] = true

-- AFK: once a round has ended for us (death or match end), press Play Again, then wait for the next round
local function requeue(why)
    if S.State == "requeue" then return end
    S.State = "requeue"
    local res = Match.result()
    log(string.format("round over (%s): place %s/%s kills %s swings %s refusals %s -> play again", tostring(why),
        tostring(res and res.place), tostring(res and res.of), tostring(res and res.kills),
        tostring(S.Strikes), tostring(S.Refusals)))
    -- a fresh round starts on a new server, but if the same DataModel ever runs another one
    -- these per-round facts must not carry over
    S.NoGrab, S.WonSince = nil, nil
    task.wait(2) -- let the result settle, like a player reading it
    local joined = false
    for attempt = 1, 20 do
        if not S.Enabled then return end
        local ok, why = Match.playAgain()
        if ok then
            joined = true
            S.Requeues = S.Requeues + 1
            log("queued (attempt " .. attempt .. ")")
            break
        end
        log("playAgain refused: " .. tostring(why))
        task.wait(3)
    end
    if not joined then return end
    -- wait until the next round has actually started. A won round ends with us still standing at
    -- full health, so "alive and healthy" is already true and would hand straight back to the
    -- main loop, which saw the same finished round and pressed Play Again a second time. A round
    -- that is running has more than one player left.
    while S.Enabled do
        task.wait(0.5)
        if Match.alive() > 1 and meAlive() and hpPct() > 0 then break end
    end
    S.State = "running"
    log("new round")
end

local resultConn = Match.Result:Connect(function(res)
    if type(res) == "table" then
        S.Results[#S.Results + 1] = tostring(res.place) .. "/" .. tostring(res.of)
    end
end)
conns[resultConn] = true

S.State = "running"
log("started")
task.spawn(function()
    while S.Enabled do
        local ok, err = pcall(function()
            if not meAlive() then
                -- out of the round: death, or the lobby between rounds
                if S.State ~= "requeue" and Match.result() ~= nil then
                    requeue()
                else
                    S.State = Match.result() and "dead" or "lobby"
                end
                task.wait(0.5)
                return
            end
            -- AFK: the match ended while we are still standing
            if Match.out() and S.State ~= "requeue" then
                requeue()
                return
            end
            -- AFK: we are the last one standing (won) and nothing is left to fight. The server only
            -- moves us on when its own timer runs out, so press Play Again ourselves once the win holds
            if Match.alive() <= 1 and not pickTarget() then
                S.WonSince = S.WonSince or os.clock()
                if os.clock() - S.WonSince > 3 then
                    S.WonSince = nil
                    requeue("won")
                    return
                end
                task.wait(0.25)
                return
            end
            S.WonSince = nil
            S.WasAlive = true
            if not S.Attack then
                S.State = "stopped:refusals"
                task.wait(0.5)
            elseif hpPct() < cfg.HEAL_PCT then
                healUp()
            else
                fight()
                if S.State == "idle" then task.wait(0.5) end
            end
        end)
        if not ok then
            log("ERR " .. tostring(err))
            S.State = "error"
            task.wait(1)
        end
        task.wait(0.1)
    end
end)

end -- arenaReady

----------------------------------------------------------------
-- Window (canonical EZ-UI-Library setup)
----------------------------------------------------------------
local repo = "https://raw.githubusercontent.com/Beastaive22/EZ-UI-Library/main/"
local EZ = loadstring(game:HttpGet(repo .. "Library.lua"))()
local Icons = loadstring(game:HttpGet(repo .. "addons/Icons.lua"))()
local SaveManager = loadstring(game:HttpGet(repo .. "addons/SaveManager.lua"))()
local ThemeManager = loadstring(game:HttpGet(repo .. "addons/ThemeManager.lua"))()

-- the window must not take the engine down with it if the library fails to load
if not EZ then
    log("window: EZ library did not load - the engine runs without a window")
    return
end
EZ:SetIcons(Icons)
pcall(function() SaveManager:Bind(EZ, "SurvivalGamesAfkConfigs") end)
pcall(function()
    ThemeManager:Bind(EZ, { File = "SurvivalGamesAfk_Theme.txt" })
    ThemeManager:LoadSaved()
    for name, tbl in EZ.Themes do ThemeManager:AddTheme(name, tbl) end
end)

local Window = EZ:CreateWindow({
    Title = "Survival Games",
    SubTitle = "afk frame-lock",
    ToggleKey = Enum.KeyCode.RightShift,
    ToggleIcon = "swords",
})

local mainTab = Window:AddTab("Main", "target")
local statusBox = mainTab:AddLeftGroupbox("Status", "activity")
local fightBox = mainTab:AddLeftGroupbox("Fighting", "swords")
local lootBox = mainTab:AddRightGroupbox("Looting", "box")
local consoleBox = mainTab:AddRightGroupbox("Activity", "list")

local master = statusBox:AddToggle("SgAfkMaster", {
    Text = "Enabled",
    Description = "Off stops the engine where it stands, without unloading it",
    Default = true,
    Callback = function(v) S.Enabled = v end,
})
local attack = fightBox:AddToggle("SgAfkAttack", {
    Text = "Attack",
    Description = "Off holds position and keeps the lock, but swings at nothing",
    Default = true,
    Callback = function(v) S.Attack = v end,
})
local preferBots = fightBox:AddToggle("SgAfkPreferBots", {
    Text = "Prefer bots",
    Description = "Nearest bot before the nearest player",
    Default = true,
    Callback = function(v) cfg.PREFER_BOTS = v end,
})
local behind = fightBox:AddSlider("SgAfkBehind", {
    Text = "Distance behind target",
    Min = 2, Max = 10, Increment = 0.5, Suffix = " studs", Default = cfg.BEHIND_DIST,
    Callback = function(v) cfg.BEHIND_DIST = v end,
})
local heal = fightBox:AddSlider("SgAfkHeal", {
    Text = "Retreat below",
    Min = 10, Max = 80, Increment = 5, Suffix = "%", Default = cfg.HEAL_PCT,
    Callback = function(v) cfg.HEAL_PCT = v end,
})
local grace = fightBox:AddSlider("SgAfkGrace", {
    Text = "Aim grace",
    Min = 0, Max = 2, Increment = 0.1, Suffix = " s", Default = cfg.AIM_GRACE_S,
    Callback = function(v) cfg.AIM_GRACE_S = v end,
})
local chests = lootBox:AddToggle("SgAfkChests", {
    Text = "Loot chests",
    Description = "Round-start weapon source: Pickups is empty when a round begins",
    Default = true,
    Callback = function(v) cfg.USE_CHESTS = v end,
})
statusBox:AddDivider()
local labels = {}
for _, key in ipairs({ "state", "target", "score" }) do
    labels[key] = statusBox:AddLabel({ Text = key == "score" and "Kills 0 | Swings 0" or "-", DoesWrap = true, Size = 1.0 })
end
local barHp = statusBox:AddProgressBar("SgAfkHpBar", { Max = 100, Default = 0, Text = "Health" })
statusBox:AddParagraph({
    Title = "How it plays",
    Content = "Locks a fixed spot behind the nearest enemy every frame, camera on their head, and strikes until they are down. Below the retreat health it backs off and eats; at full it resumes. On death or match end it presses Play Again and starts the next round.",
})
statusBox:AddButton({ Text = "Unload", Tooltip = "Stops the engine and removes the window", Callback = function()
    EZ:Destroy()
end })

local console = consoleBox:AddLog({ MaxLines = 60, Height = 200 })
-- The engine's log() runs on the engine's own threads, and those cannot create instances in
-- this executor ("The current thread cannot access 'Instance'"), so log() only queues here.
-- The status loop below drains the queue from the thread that built the window, which can.
local pending = {}
S.OnLog = function(msg) pending[#pending + 1] = msg end
local function level(msg)
    if msg:find("REFUSED") or msg:find("STOP") or msg:find("refused") or msg:find("ERR") then return "Error" end
    if msg:find("down") or msg:find("queued") or msg:find("join") then return "Success" end
    return "Info"
end
for i = math.max(1, #S.Log - 20), #S.Log do console:Info(S.Log[i]) end

-- live status: read from the engine's state, never kept as a second copy. Health is read from
-- the character here because the engine's hpPct is local to its arena block.
local function hpNow()
    local c = LP.Character
    local h = c and c:FindFirstChildOfClass("Humanoid")
    return h and h.MaxHealth > 0 and h.Health / h.MaxHealth * 100 or 0
end
task.spawn(function()
    while not EZ._destroyed do
        for i = 1, #pending do console[level(pending[i])](console, pending[i]) end
        table.clear(pending)
        labels.state:Set("State: " .. tostring(S.State) .. (isLobby and " (lobby)" or ""))
        labels.target:Set("Target: " .. tostring(S.Target))
        labels.score:Set(string.format("Kills %d | Swings %d | Refusals %d | Requeues %d",
            S.Kills or 0, S.Strikes, S.Refusals, S.Requeues))
        barHp:Set(math.floor(hpNow()))
        task.wait(0.25)
    end
end)

-- Only ever this copy's own engine. Library.lua tears down the previous load of itself as the
-- next one starts, which runs this handler for a copy that has already been replaced; looking
-- the unload up by name then unloaded the new engine, the one owning the name by then. Seen
-- live as a server booting with no engine and an orphaned window.
EZ:OnDestroy(function()
    S.OnLog = nil -- log() stops queueing; the drainer is stopped by _destroyed
    pcall(unloadEngine)
end)

pcall(function() EZ:SetAntiAFK(true) end)
SaveManager:LoadAutoloadConfig()
