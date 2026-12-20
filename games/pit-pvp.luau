-- Game guard: this module only runs in its own game.
-- game.GameId is the universe id (10767748128), so every place in that
-- game matches. Anywhere else (autoexec, a shared hub, a wrong map
-- entry) it exits before touching anything.
if game.GameId ~= 10767748128 then return end

--[[
	PitLoop v1 — auto drop-in + auto kill for "PIT PVP" (EZ Hub)
	Built on EZ-UI-Library (https://github.com/Beastaive22/EZ-UI-Library)
	Executor: Potassium / sUNC

	The game is a Minecraft-style PvP pit on a custom MC engine: block units
	(1 block = 3 studs), 20 TPS, 20 HP, 1.9 attack cooldown. The client runs
	the whole physics simulation and streams its state to the server, which
	rubber-bands invalid movement (Setback) and range-checks hits. So this
	module never writes positions and never fires attack packets itself.
	It drives the game's own input layer and the game's own pipelines:
	  movement  MovementController.PreStep(state, input) runs right before
	            Sim.step every tick; input = {forward, back, left, right, jump,
	            sneak, sprint, ...}. Writing it is the same as pressing keys,
	            so the physics (and everything the server sees) stays legit.
	  look      the player yaw/pitch are two upvalues of MovementController
	            .FaceYaw (their slots are found by value at start, never
	            hardcoded). Ray.look(pitch, yaw) =
	            (-sin(yaw)cos(pitch), -sin(pitch), cos(yaw)cos(pitch)):
	            yaw 0 faces +Z, yaw 90 faces -X, POSITIVE pitch looks DOWN.
	  attack    CombatController._queueClick() -> the game's own pick (3-block
	            reach, lobby / spawn-protection checks) -> attackEntity ->
	            UseEntity(model, flags). Order inside one game tick:
	            CombatController picks (PreTick listener) -> key sample ->
	            this module's PreStep. So a click queued in PreStep is consumed
	            next tick with the look set now. The module therefore runs the
	            game's own Pick.getMouseOver on the look it is about to set and
	            queues the click in the same tick, against the target's box
	            refreshed this tick plus one tick of motion lead.
	  drop in   LobbyHudController.Drop() -> DropIn:InvokeServer("Drop") -> the
	            client teleports itself to the server-issued spot (with ack).
	  respawn   DeathScreenController._bigPress("drop") — the same entry point
	            as holding the quick-drop button; the game then respawns AND
	            re-drops by itself.
	  health    character attribute Health (MC units, 20 = full) on every
	            entity - that is how a landed swing is measured (verified live:
	            a manual 5-hit fight took a bot 20 -> 15 -> 12 -> 8 -> 4 -> 0).
	  results   Remotes.HitReport (server -> client). A 40s remote spy showed the
	            server sends NONE for normal hits, so "landed" = the target's
	            Health dropped within 0.5s of the swing. The listener stays for
	            the codes in Combat.Constants.Result (6 = INVALID); 5 INVALID in
	            a row turn Auto Kill off.

	Features (all default OFF):
	  Auto Farm     master switch: turns the four toggles below on/off together
	  Auto Drop In  drops into the pit whenever you are alive in the lobby
	  Auto Kill     aims at, chases and attacks enemies (bots and/or players)
	  Auto Respawn  quick-drops you back in after a death
	  Auto Sword    while a fight is on and a non-melee item is held, presses
	                the hotbar key of your best sword (then axe, then spear).
	                Never touches the hotbar while you are not fighting.
	  Pause while   the farm steps aside while you move the mouse or hold a
	  you play     movement/attack key, and resumes after 4s hands-off.

	Measured live 2026-12-08 (Potassium, PlaceVersion 5613, targets = Bots
	only, defaults): 8m45s hands-free - 146 clicks queued, 127 reached the
	target, 116 landed (target Health dropped), 12 no damage, 19 air swings;
	22 killing blows = 22 kills credited (~2.5/min); 16 deaths, every one
	back in the pit ~2s later through the game's own quick-drop; 0 tick errors.
	The first build aimed off a box refreshed every 4 ticks and confirmed the
	pick one tick late: 8 swings, 0 kills. Fresh box + motion lead + the
	game's own pick on the about-to-set look is what made swings land.

	Info hooks (callable any time, e.g. from an MCP probe):
	  getgenv().PITLOOP()               full status dump (short string values)
	  getgenv().PITLOOPSTART()          flip Auto Farm on
	  getgenv().PITLOOPSTOP()           flip everything off
	  getgenv().PITLOOPSET(key, value)  set one cfg entry
	  getgenv().PITLOOPTARGETS()        live enemy table
	  getgenv().PITLOOPDEBUG()          last tick's aim + pick numbers (for "why is it not swinging")
	  getgenv().__PITLOOP_EZ_DESTROY()  stop everything and close the window
]]

print("[PITLOOP] starting")
if getgenv().__PITLOOP_EZ_LOADED then
	pcall(function() getgenv().__PITLOOP_EZ_DESTROY() end)
end

----------------------------------------------------------------
-- Game access. Resolved BEFORE the library loads: a missing script bails
-- out with a warning instead of leaving a half-built window behind.
----------------------------------------------------------------
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local UIS = game:GetService("UserInputService")
local lp = Players.LocalPlayer

local missing = {}
local function need(parent, name)
	local inst = parent and parent:WaitForChild(name, 15)
	local ok, mod = false, nil
	if inst then
		ok, mod = pcall(require, inst)
	end
	if not ok or type(mod) ~= "table" then
		missing[#missing + 1] = (parent and parent.Name or "?") .. "." .. name
		return nil
	end
	return mod
end

local PlayerScripts = lp:WaitForChild("PlayerScripts", 15)
local Controllers = PlayerScripts and PlayerScripts:WaitForChild("Controllers", 15) or nil
local MC = need(Controllers, "MovementController") -- sim, camera, input
local CC = need(Controllers, "CombatController") -- pick + attack pipeline
local LH = need(Controllers, "LobbyHudController") -- drop-in
local DS = need(Controllers, "DeathScreenController") -- respawn / quick-drop
local HB = need(Controllers, "HotbarController") -- slot selection
local KP = need(Controllers, "KitPickerController") -- kit sheet -> drop
local Combat = RS:WaitForChild("Combat", 15)
local Economy = RS:WaitForChild("Economy", 15)
local Movement = RS:WaitForChild("Movement", 15)
local Ray = need(Combat, "Ray") -- block ray (line of sight)
-- Pick lives under the CombatController script, not ReplicatedStorage.Combat
local Pick = need(Controllers and Controllers:WaitForChild("CombatController", 15), "Pick") -- the game's own crosshair pick
local Combat19 = need(Combat, "Combat19") -- weapon damage table
local Constants = need(Combat, "Constants") -- hit result codes, reach
local Items = need(Economy, "Items") -- item kinds, reach
local Sim = need(Movement, "Sim") -- f32, eye height
local World = need(Movement, "World") -- collision world (rally points)

if #missing > 0 then
	warn(("[PitLoop] game scripts not found - the game may have updated (%s)"):format(table.concat(missing, ", ")))
	return
end

local world = World.Get()
if not world then
	warn("[PitLoop] the collision world is not built yet - run the script again once the game has loaded")
	return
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
SaveManager:Bind(EZ, "PitLoopConfigs")
ThemeManager:Bind(EZ, { File = "PitLoop_Theme.txt" })
ThemeManager:LoadSaved() -- apply saved theme before the window builds: no colour flash
for name, tbl in EZ.Themes do
	ThemeManager:AddTheme(name, tbl)
end

----------------------------------------------------------------
-- Game internals we hook. Found by shape, never by a hardcoded slot, so a
-- game update that reorders upvalues cannot hand us the wrong table.
----------------------------------------------------------------
-- CombatController's model -> entry table (its own entity list). The hit
-- protection check wants the game's entry object, so take the upvalue
-- table whose keys are Instances.
local entries
for i = 1, 10 do
	local ok, v = pcall(debug.getupvalue, CC.WhyHitView, i)
	if not ok then
		break
	end
	if type(v) == "table" then
		for k in pairs(v) do
			if typeof(k) == "Instance" then
				entries = v
				break
			end
		end
		if entries then
			break
		end
	end
end

-- Player yaw / pitch are two numeric upvalues of MovementController.FaceYaw.
-- Match them against GetLook() instead of trusting indices 1 and 2.
local yawSlot, pitchSlot = 1, 2
do
	local y, p = MC.GetLook()
	for i = 1, 8 do
		local ok, v = pcall(debug.getupvalue, MC.FaceYaw, i)
		if not ok then
			break
		end
		if type(v) == "number" and v == y then
			for j = 1, 8 do
				local ok2, v2 = pcall(debug.getupvalue, MC.FaceYaw, j)
				if not ok2 then
					break
				end
				if j ~= i and type(v2) == "number" and v2 == p then
					yawSlot, pitchSlot = i, j
					break
				end
			end
			break
		end
	end
end

local RESULT = Constants.Result
local RESULT_NAME = {
	[RESULT.FULL] = "full hit",
	[RESULT.EXCESS] = "excess",
	[RESULT.NO_DAMAGE] = "no damage",
	[RESULT.TARGET_DEAD] = "target dead",
	[RESULT.TOO_FAR] = "too far",
	[RESULT.INVALID] = "INVALID",
	[RESULT.SAFE_ZONE] = "safe zone",
}
local PICK_ENTITY = 3 -- Pick.ENTITY
local PICK_BORDER = Combat19.Is19 and Combat19.Is19() and Constants.Reach.BORDER_19 or Constants.Reach.BORDER
local f32 = Sim.f32

----------------------------------------------------------------
-- State
----------------------------------------------------------------
local Running = true
local Conns = {}
local log -- Activity log on the Farm tab
local toggles = {} -- flag id -> toggle handle
local labels = {} -- label name -> label handle
local barHp

local cfg = {
	farm = false, -- master switch
	autoDrop = false, -- drop into the pit from the lobby
	autoKill = false, -- aim at, chase and attack enemies
	autoRespawn = false, -- quick-drop back in after a death
	autoSword = false, -- select the best melee weapon while a fight is on
	yield = true, -- step aside while the player is moving / attacking
	targets = "Bots only", -- "Bots only" | "Bots + Players" | "Players only"
	chase = true, -- walk to targets that are out of reach (off = aura only)
	aimSpeed = 45, -- degrees per tick the view may turn (20 ticks/s)
	settle = 4, -- ticks the crosshair must sit on a target before the first swing
	lead = 1.5, -- ticks of target motion added to the aim point
	fightDist = 2.4, -- blocks (centre to centre) to stand from the target; reach is 3.0
	strength = 0.92, -- click only when the 1.9 meter is at least this full
	sprint = true, -- sprint while chasing
	strafe = false, -- circle-strafe while in range
	rally = true, -- walk to the drop zone while nothing is there to fight
	unstick = true, -- sidestep + hop when walking gets nowhere
	respawnDelay = 1.6, -- seconds after death (the death screen ignores input for 1.0)
	maxDist = 60, -- ignore enemies farther than this (blocks)
}

-- Auto Farm turns these four on and off together
local FARM_SET = { PitAutoDropIn = true, PitAutoKill = true, PitAutoRespawn = true, PitAutoSword = true }

local stats = {
	phase = "—",
	kills0 = lp:GetAttribute("Kills") or 0,
	gold0 = lp:GetAttribute("Gold") or 0,
	deaths = 0,
	kills = 0,
	goldEarned = 0,
	sent = 0, -- clicks queued
	melee = 0, -- of those: consumed next tick as a hit on the target (UseEntity out)
	air = 0, -- of those: consumed as an air swing (the pick lost the target)
	swallowed = 0, -- of those: dropped by the game (menu open / penalty)
	landed = 0, -- melee swings after which the target's Health dropped (verified live)
	missed = 0, -- melee swings with no health drop: server said no
	killBlows = 0, -- landed swings that took the target to 0
	results = {}, -- HitReport result codes, if the server ever sends one
	lastResult = "—",
	equips = 0,
	lastKill = "—",
	rate = 0, -- kills/min
	kpmT = os.clock(),
	kpmK = lp:GetAttribute("Kills") or 0,
	drops0 = LH.Stats and LH.Stats.drops or 0, -- every accepted Drop() bumps this
	note = "", -- one-line note for the log, raised from the tick thread
	noteShown = "",
	errCount = 0,
	lastError = "none",
	respawnWarn = 0,
}
local sessionStart = os.clock()

----------------------------------------------------------------
-- Helpers
----------------------------------------------------------------
local function track(conn)
	Conns[#Conns + 1] = conn
	return conn
end

local function logLine(level, text)
	if log then
		pcall(log[level], log, text)
	end
end

-- Run a side-effecting game call on its own thread, so the loops never call
-- game code (and UI code) from the same thread.
local function later(fn)
	task.defer(function()
		local ok, err = pcall(fn)
		if not ok then
			stats.lastError = tostring(err)
			logLine("Error", "action failed: " .. tostring(err))
		end
	end)
end

local function wrap180(a)
	a = a % 360
	if a > 180 then
		a = a - 360
	end
	return a
end

local function isDead()
	local ch = lp.Character
	if not ch then
		return true
	end
	if ch:GetAttribute("Dead") == true then
		return true
	end
	local hum = ch:FindFirstChildOfClass("Humanoid")
	return hum ~= nil and hum.Health <= 0
end

local function inLobby(state)
	local z = CC._lobbyZone
	if type(z) == "table" and z.on then
		return state.x >= z.minX and state.x <= z.maxX
			and state.y >= z.minY and state.y <= z.maxY
			and state.z >= z.minZ and state.z <= z.maxZ
	end
	return LH.InZone() == true
end

local function hp()
	local ch = lp.Character
	if not ch then
		return 0, 20
	end
	local v = tonumber(ch:GetAttribute("Health"))
	if v == nil then
		local hum = ch:FindFirstChildOfClass("Humanoid")
		v = hum and hum.Health / 5 or nil
	end
	return v or 0, tonumber(ch:GetAttribute("MaxHealth")) or 20
end

local function setLook(yaw, pitch)
	pitch = math.clamp(pitch, -89, 89)
	debug.setupvalue(MC.FaceYaw, yawSlot, f32(wrap180(yaw)))
	debug.setupvalue(MC.FaceYaw, pitchSlot, f32(pitch))
	if MC.IsFreelook() then
		-- third person aims with the camera, not the body
		local fc = MC._freeCam and MC._freeCam()
		if type(fc) == "table" then
			fc.yaw = f32(wrap180(yaw))
			fc.pitch = f32(pitch)
		end
	end
end

local function clearLine(x0, y0, z0, x1, y1, z1)
	local ok, kind = pcall(Ray.traceBlocks, world, x0, y0, z0, x1, y1, z1, true, false)
	return ok and kind ~= Ray.BLOCK
end

-- first height in this column where a player (1.8 tall) fits on something
local function floorAt(x, z, yTop)
	for i = 0, 24 do
		local y = yTop - i * 0.5
		local okFree, occupied = pcall(World.AnyBox, world, x - 0.29, y + 0.05, z - 0.29, x + 0.29, y + 1.75, z + 0.29)
		if not okFree then
			return nil
		end
		local okGround, ground = pcall(World.AnyBox, world, x - 0.29, y - 0.6, z - 0.29, x + 0.29, y, z + 0.29)
		if okGround and ground and not occupied then
			return y
		end
	end
	return nil
end

-- melee weapons only: a bow in hand is the player's choice, not a gap to fix
local function weaponScore(id)
	local plain = type(id) == "string" and id:match("^[^#@]+") or nil -- "iron_sword#ch2" -> "iron_sword"
	if not plain then
		return nil
	end
	local def = Items.Get and Items.Get(plain)
	if not def then
		return nil
	end
	if def.kind == "sword" then
		return 100 + (Combat19.damageOf(plain) or 0)
	elseif def.kind == "axe" then
		return 50 + (Combat19.damageOf(plain) or 0)
	elseif def.kind == "spear" then
		return 40 + (def.damage or 0)
	end
	return nil
end

local function reachOf()
	local ok, r = pcall(Items.ReachOf, HB.GetHeldId())
	if ok and type(r) == "number" and r > 0 then
		return r
	end
	return nil -- Pick's default (3 blocks)
end

local function anyOn()
	return Running and (cfg.autoKill or cfg.autoSword or cfg.autoDrop or cfg.autoRespawn)
end

local function botArmed()
	return Running and (cfg.autoKill or cfg.autoSword)
end

local MANUAL_KEYS = { Enum.KeyCode.W, Enum.KeyCode.A, Enum.KeyCode.S, Enum.KeyCode.D, Enum.KeyCode.Space, Enum.KeyCode.LeftShift }
local function manualKeysDown()
	if UIS:IsMouseButtonPressed(Enum.UserInputType.MouseButton1) or UIS:IsMouseButtonPressed(Enum.UserInputType.MouseButton2) then
		return true
	end
	for _, k in ipairs(MANUAL_KEYS) do
		if UIS:IsKeyDown(k) then
			return true
		end
	end
	return false
end

----------------------------------------------------------------
-- Targets. Everything comes from the game's own entity boxes
-- (CombatController.ForEachEntityBox: block-unit AABBs of every live
-- MCEntity it tracks — players under Workspace, bots under Workspace.Bots).
----------------------------------------------------------------
local cur = {
	target = nil, -- current target record
	driving = false, -- we wrote movement keys last tick
	swing = nil, -- { clicks0, swallowed0, name, model, before, untilTick, consumed, melee }: the swing in flight
	strThresh = cfg.strength, -- jittered copy of cfg.strength
	swingAt = 0,
	onTicks = 0, -- consecutive ticks our own pick says the crosshair is on the target
	offTicks = 0,
	engaged = false, -- settle time served for the current target
	invalidStreak = 0,
	strafeDir = 1,
	strafeUntil = 0,
	strafeNext = 0,
	expYaw = nil, -- the look we set last tick (nil = we did not touch it)
	expPitch = nil,
	extTicks = 0, -- consecutive ticks the look changed by something else
	manualUntil = 0, -- hands-off guard: do nothing before this time
	dbg = nil, -- last tick's aim/pick numbers (read by PITLOOPDEBUG)
}
local blacklist = {} -- [Model] = os.clock() until which it is left alone
local stuck = { x = 0, z = 0, checkAt = 0, count = 0, untilT = 0, dir = 1, active = false }
local rallyPt = { x = nil, z = nil, nextAt = 0 }
local equip = { next = 0 }
local tickN = 0
local pickTmp = Pick.newResult() -- scratch for the game's own pick
local boxTmp = { 0, 0, 0, 0, 0, 0 }

local function collect()
	local list = {}
	pcall(CC.ForEachEntityBox, function(model, x0, y0, z0, x1, y1, z1)
		list[#list + 1] = { model = model, x0 = x0, y0 = y0, z0 = z0, x1 = x1, y1 = y1, z1 = z1 }
	end)
	return list
end

local function isBot(model)
	local parent = model.Parent
	if parent and parent.Name == "Bots" then
		return true
	end
	return CollectionService:HasTag(model, "MCDummy")
end

local function modeAccepts(bot)
	if cfg.targets == "Bots only" then
		return bot
	elseif cfg.targets == "Players only" then
		return not bot
	end
	return true
end

local function isBlacklisted(model)
	local untilT = blacklist[model]
	if not untilT then
		return false
	end
	if os.clock() >= untilT then
		blacklist[model] = nil
		return false
	end
	return true
end

-- True when we cannot trade hits right now: the game's own rule (spawn /
-- landing protection, lobby box, cobweb bubbles), plus two of ours that
-- the game does not need: "the target is not in the pit at all" (it
-- exempts training dummies from the lobby box) and our own spawn shield.
local function protected(rec, state)
	local model = rec.model
	if model:GetAttribute("DropProtect") == true or model:GetAttribute("LandGrace") == true then
		return true
	end
	local z = CC._lobbyZone
	if type(z) == "table" and z.on then
		local cx, cy, cz = (rec.x0 + rec.x1) * 0.5, (rec.y0 + rec.y1) * 0.5, (rec.z0 + rec.z1) * 0.5
		if cx >= z.minX and cx <= z.maxX and cy >= z.minY and cy <= z.maxY and cz >= z.minZ and cz <= z.maxZ then
			return true
		end
	end
	local entry = entries and entries[model]
	if entry and CC._lobbyProtected then
		local ok, res = pcall(CC._lobbyProtected, state, entry)
		if ok then
			return res == true
		end
	end
	local ch = lp.Character
	return ch ~= nil and ch:GetAttribute("DropProtect") == true
end

local function targetAlive(t)
	local m = t.model
	return m ~= nil and m ~= lp.Character and m.Parent ~= nil and m:GetAttribute("Dead") ~= true and not isBlacklisted(m)
end

-- Nearest acceptable enemy; visible ones win over hidden ones, the current
-- target keeps a 30% bonus so we do not flip between two equally near ones.
local function pickTarget(prev, state, ex, ey, ez)
	local list = collect()
	local reachOnly = not cfg.chase
	local best, bestScore = nil, math.huge
	for _, rec in ipairs(list) do
		local model = rec.model
		if modeAccepts(isBot(model)) and not isBlacklisted(model) and not protected(rec, state) then
			local cx, cz = (rec.x0 + rec.x1) * 0.5, (rec.z0 + rec.z1) * 0.5
			local dx, dy, dz = cx - ex, (rec.y0 + rec.y1) * 0.5 - ey, cz - ez
			local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
			local flat = math.sqrt(dx * dx + dz * dz)
			local vis = clearLine(ex, ey, ez, cx, math.clamp(ey, rec.y0 + 0.4, rec.y1 - 0.2), cz)
			local okDist = dist <= cfg.maxDist
			if reachOnly then
				okDist = flat <= 3.2 and vis
			end
			if okDist then
				local score = dist
				if not vis then
					score = score * 1.6 + 6
				end
				if prev and model == prev.model then
					score = score * 0.7
				end
				if score < bestScore then
					best, bestScore = rec, score
				end
			end
		end
	end
	return best
end

-- The aim has to be fresh: a bot strafes about 17 degrees per 4 ticks at
-- 2 blocks, which is wider than its hitbox. So the box is re-read every tick.
local function refreshBox(t)
	pcall(CC.ForEachEntityBox, function(model, x0, y0, z0, x1, y1, z1)
		if model == t.model then
			t.x0, t.y0, t.z0, t.x1, t.y1, t.z1 = x0, y0, z0, x1, y1, z1
		end
	end)
end

----------------------------------------------------------------
-- Movement. World-space direction -> the game's key booleans, relative to
-- the yaw we are looking at this tick (Sim: forward = (-sin, cos),
-- left = (cos, sin)). Keys are only ever written while the bot is driving,
-- so a user who holds W with the bot idle still walks.
----------------------------------------------------------------
local function drive(input, yaw, wx, wz, jump, sprint)
	cur.driving = true
	local r = math.rad(yaw)
	local sy, cy = math.sin(r), math.cos(r)
	local fwd = -wx * sy + wz * cy
	local left = wx * cy + wz * sy
	input.forward = fwd > 0.4
	input.back = fwd < -0.4
	input.left = left > 0.4
	input.right = left < -0.4
	input.jump = jump
	input.sprint = sprint
end

local function release(input)
	if not cur.driving then
		return
	end
	cur.driving = false
	input.forward, input.back, input.left, input.right = false, false, false, false
	input.jump = false
end

-- Let go of the keys we were holding from outside the tick (stop/teardown).
-- The input table is the one upvalue of SetUsingItem; the game's own key
-- sample overwrites everything again next tick.
local function releaseInputNow()
	local ok, input = pcall(debug.getupvalue, MC.SetUsingItem, 1)
	if ok and type(input) == "table" and cur.driving then
		input.forward, input.back, input.left, input.right = false, false, false, false
		input.jump = false
	end
	cur.driving = false
end

-- Sidestep + hop when we keep asking to move but do not get anywhere.
-- Returns the direction to walk this tick; "giveup" after three strikes.
local function unstick(state, now, wx, wz)
	if now < stuck.untilT then
		return -wz * stuck.dir, wx * stuck.dir, state.onGround
	end
	if now >= stuck.checkAt then
		if stuck.active then
			local dx, dz = state.x - stuck.x, state.z - stuck.z
			if dx * dx + dz * dz < 0.16 then
				stuck.count += 1
				stuck.untilT = now + 0.7
				stuck.dir = math.random() < 0.5 and 1 or -1
				if stuck.count >= 3 then
					return "giveup"
				end
			else
				stuck.count = 0
			end
		end
		stuck.x, stuck.z, stuck.checkAt, stuck.active = state.x, state.z, now + 1.5, true
	end
	return wx, wz, false
end

-- Nothing to fight: drift back towards the drop zone (enemies fall in
-- around 0,0) instead of standing wherever the last fight ended.
local function rally(input, state, now)
	if now >= rallyPt.nextAt then
		rallyPt.nextAt = now + 3 + math.random() * 3
		rallyPt.x = nil
		for _ = 1, 8 do
			local x, z = (math.random() - 0.5) * 22, (math.random() - 0.5) * 22
			local y = floorAt(x, z, state.y + 1.5)
			if y and math.abs(y - state.y) <= 1.6 then
				rallyPt.x, rallyPt.z = x, z
				break
			end
		end
	end
	local rx, rz = (rallyPt.x or 0) - state.x, (rallyPt.z or 0) - state.z
	local d = math.sqrt(rx * rx + rz * rz)
	if not rallyPt.x or d < 1.2 then
		release(input)
		return
	end
	local cy, cp = MC.GetLook()
	local dyaw = wrap180(math.deg(math.atan2(-rx, rz)) - cy)
	local step = math.min(math.abs(dyaw), cfg.aimSpeed * 0.5)
	local nyaw = wrap180(cy + (dyaw > 0 and step or -step))
	local npitch = cp + (0 - cp) * 0.2
	setLook(nyaw, npitch)
	cur.expYaw, cur.expPitch = f32(nyaw), f32(npitch)
	drive(input, nyaw, rx / d, rz / d, false, cfg.sprint and d > 5 and (state.food or 20) > 6)
end

-- Auto Sword: hold the best melee weapon while a fight is on and something
-- else is selected. Returns true when a melee weapon is in hand.
local function maybeEquip(now)
	if now < equip.next then
		return false
	end
	equip.next = now + 1.2
	local bestSlot, bestScore = nil, -1
	local slots = HB.GetSlots()
	for slot = 1, 9 do
		local st = slots[slot]
		if st and (st.count or 0) > 0 then
			local sc = weaponScore(st.id)
			if sc and sc > bestScore then
				bestSlot, bestScore = slot, sc
			end
		end
	end
	if not bestSlot then
		return false
	end
	HB.RequestSelect(bestSlot)
	stats.equips += 1
	return false
end

----------------------------------------------------------------
-- The per-tick brain. Runs inside MovementController.PreStep, i.e. on the
-- game's own tick right before the physics step. No UI calls in here.
----------------------------------------------------------------
local function botStep(state, input)
	if not botArmed() then
		return
	end
	tickN += 1
	local now = os.clock()

	if isDead() or inLobby(state) then
		cur.target, cur.swing = nil, nil
		release(input)
		stats.phase = isDead() and "dead" or "in the lobby"
		return
	end

	if now < cur.manualUntil then
		cur.target, cur.swing = nil, nil
		release(input)
		stats.phase = "paused (you are playing)"
		return
	end

	local ex, ey, ez = state.x, state.y + Sim.getEyeHeight(state), state.z

	-- keep the target while it stays valid; re-evaluate the choice every 12 ticks
	local t = cur.target
	if t and not targetAlive(t) then
		t = nil
	end
	if not t or tickN % 12 == 0 then
		local fresh = pickTarget(t, state, ex, ey, ez)
		if fresh and (not t or fresh.model ~= t.model) then
			stuck.count, stuck.active = 0, false
			cur.onTicks, cur.offTicks, cur.engaged = 0, 0, false
		end
		t = fresh
	end
	cur.target = t

	if not t then
		if cfg.chase and cfg.rally then
			rally(input, state, now)
			stats.phase = "no enemy nearby - rallying"
		else
			release(input)
			stats.phase = "no enemy in range"
		end
		return
	end

	-- fresh box every tick + a short velocity estimate (blocks per tick)
	refreshBox(t)
	local tcx, tcy, tcz = (t.x0 + t.x1) * 0.5, (t.y0 + t.y1) * 0.5, (t.z0 + t.z1) * 0.5
	if t.px and math.abs(tcx - t.px) < 2 and math.abs(tcz - t.pz) < 2 and math.abs(tcy - t.py) < 2 then
		t.vx = (t.vx or 0) * 0.5 + (tcx - t.px) * 0.5
		t.vy = (t.vy or 0) * 0.5 + (tcy - t.py) * 0.5
		t.vz = (t.vz or 0) * 0.5 + (tcz - t.pz) * 0.5
	end
	t.px, t.py, t.pz = tcx, tcy, tcz
	local vx, vy, vz = t.vx or 0, t.vy or 0, t.vz or 0

	-- aim a little ahead of where the target is going
	local h = t.y1 - t.y0
	local ax, az = tcx + vx * cfg.lead, tcz + vz * cfg.lead
	local ay = math.clamp(ey + vy * cfg.lead, t.y0 + h * 0.35, t.y1 - h * 0.12)
	local ddx, ddy, ddz = ax - ex, ay - ey, az - ez
	local flat = math.sqrt(ddx * ddx + ddz * ddz)
	local wantYaw = math.deg(math.atan2(-ddx, ddz))
	local wantPitch = -math.deg(math.atan2(ddy, flat))
	local ly, lp = MC.GetLook()
	local dyaw, dpitch = wrap180(wantYaw - ly), wantPitch - lp
	local mag = math.sqrt(dyaw * dyaw + dpitch * dpitch)
	local lim = cfg.aimSpeed
	if mag > lim then
		dyaw, dpitch = dyaw * lim / mag, dpitch * lim / mag
	end
	local nyaw, npitch = wrap180(ly + dyaw), math.clamp(lp + dpitch, -89, 89)
	setLook(nyaw, npitch)
	cur.expYaw, cur.expPitch = f32(nyaw), f32(npitch)

	-- movement
	local rx, rz = tcx - state.x, tcz - state.z
	local distXZ = math.sqrt(rx * rx + rz * rz)
	local wx, wz, wantMove = 0, 0, false
	if cfg.chase then
		if distXZ > cfg.fightDist and distXZ > 0.05 then
			wx, wz, wantMove = rx / distXZ, rz / distXZ, true
		elseif distXZ < cfg.fightDist - 1.4 and distXZ > 0.05 then
			wx, wz, wantMove = -rx / distXZ, -rz / distXZ, true -- far too close: step out
		elseif cfg.strafe and distXZ <= cfg.fightDist + 0.6 then
			-- circle-strafe while trading hits
			if now >= cur.strafeNext then
				cur.strafeDir = math.random() < 0.5 and 1 or -1
				cur.strafeUntil = now + 0.45 + math.random() * 0.45
				cur.strafeNext = cur.strafeUntil + 0.25 + math.random() * 0.5
			end
			if now < cur.strafeUntil and distXZ > 0.05 then
				wx, wz, wantMove = -rz / distXZ * cur.strafeDir, rx / distXZ * cur.strafeDir, true
			end
		end
	end
	if wantMove and cfg.unstick then
		local ux, uz, jump = unstick(state, now, wx, wz)
		if ux == "giveup" then
			blacklist[t.model] = now + 8
			cur.target = nil
			stuck.count, stuck.active = 0, false
			release(input)
			stats.note = ("cannot reach %s - trying someone else"):format(t.model.Name)
			return
		end
		if cfg.chase then
			-- step up ledges: a full block needs a hop
			jump = jump or (state.onGround and state.collidedH == true)
		end
		drive(input, nyaw, ux, uz, jump, cfg.sprint and distXZ > 4 and (state.food or 20) > 6)
	else
		release(input)
	end

	-- what the game's pick will say next tick, computed now with the look we
	-- just set, against where the box will be one tick from now
	local dirX, dirY, dirZ = Ray.look(npitch, nyaw)
	boxTmp[1], boxTmp[2], boxTmp[3] = t.x0 + vx, t.y0 + vy, t.z0 + vz
	boxTmp[4], boxTmp[5], boxTmp[6] = t.x1 + vx, t.y1 + vy, t.z1 + vz
	local okP, res = pcall(Pick.getMouseOver, world, ex, ey, ez, dirX, dirY, dirZ, boxTmp, 1, pickTmp, PICK_BORDER, reachOf())
	local onTarget = okP and res ~= nil and res.kind == PICK_ENTITY

	-- settle: the crosshair must sit on the target for a moment first
	if onTarget then
		cur.onTicks += 1
		cur.offTicks = 0
		if cur.onTicks >= cfg.settle then
			cur.engaged = true
		end
	else
		cur.onTicks = 0
		cur.offTicks += 1
		if cur.offTicks > 6 then
			cur.engaged = false
		end
	end

	-- bookkeeping for the swing in flight
	local ro = CC._readout
	local sw = cur.swing
	if sw then
		if not sw.consumed and (ro.clicks > sw.clicks0 or ro.swallowed > sw.swallowed0) then
			sw.consumed = true
			if ro.clicks > sw.clicks0 then
				if ro.kind == PICK_ENTITY and ro.target == sw.name then
					sw.melee = true
					stats.melee += 1
				else
					stats.air += 1
				end
			else
				stats.swallowed += 1
			end
		end
		local hpNow = tonumber(sw.model:GetAttribute("Health"))
		if type(hpNow) == "number" and hpNow < sw.before then
			stats.landed += 1
			if hpNow <= 0 then
				stats.killBlows += 1
			end
			cur.swing = nil
		elseif tickN >= sw.untilTick then
			if sw.melee then
				stats.missed += 1
			end
			cur.swing = nil
		end
	end

	-- attack, only through the game's own click queue and only with a melee
	-- weapon in hand
	local heldMelee = weaponScore(HB.GetHeldId()) ~= nil
	if not onTarget or cur.swing then
		-- nothing to swing at, or the last swing is still being measured
	elseif not cur.engaged then
		-- still settling
	elseif not heldMelee then
		if cfg.autoSword then
			maybeEquip(now)
		end
	elseif now >= cur.swingAt and CC.GetCooledAttackStrength() >= cur.strThresh then
		CC._queueClick()
		cur.strThresh = cfg.strength + math.random() * 0.07
		cur.swingAt = now + 0.1 + math.random() * 0.12
		stats.sent += 1
		cur.swing = {
			clicks0 = ro.clicks,
			swallowed0 = ro.swallowed,
			name = t.model.Name,
			model = t.model,
			before = tonumber(t.model:GetAttribute("Health")) or math.huge,
			untilTick = tickN + 10,
		}
	end

	cur.dbg = {
		tick = tickN,
		wy = wantYaw,
		wp = wantPitch,
		ly = ly,
		lp = lp,
		err = math.max(0, mag - lim),
		pk = okP and res and res.kind or -1,
		rt = CC.GetRangeTarget(),
		dist = distXZ,
		on = onTarget,
		v = math.sqrt(vx * vx + vz * vz) * 20,
	}

	local name = t.model.Name
	if onTarget and cur.engaged and not heldMelee then
		if cfg.autoSword then
			stats.phase = ("switching to a melee weapon for %s (%.1f bl)"):format(name, distXZ)
		else
			stats.phase = ("needs a melee weapon in hand for %s (Auto Sword is off)"):format(name)
		end
	elseif onTarget and cur.engaged then
		stats.phase = ("attacking %s (%.1f bl)"):format(name, distXZ)
	elseif onTarget then
		stats.phase = ("settling on %s (%.1f bl)"):format(name, distXZ)
	elseif cfg.chase then
		stats.phase = ("chasing %s (%.1f bl)"):format(name, distXZ)
	else
		stats.phase = ("waiting for %s to enter reach (%.1f bl)"):format(name, distXZ)
	end
end

----------------------------------------------------------------
-- Hands-off guard ("Pause while you play"). Called every tick while
-- anything is on: the look we set last tick must still be there, and no
-- movement / attack key may be held. Otherwise the whole farm steps aside
-- for 4s. Runs on the game's tick thread: notes only, no UI calls.
----------------------------------------------------------------
local function senseManual()
	if not anyOn() then
		return
	end
	if not cfg.yield then
		cur.manualUntil = 0
		cur.expYaw, cur.expPitch = nil, nil
		return
	end
	local now = os.clock()
	local active = false
	local cy, cp = MC.GetLook()
	if cur.expYaw then
		if math.abs(wrap180(cy - cur.expYaw)) > 5 or math.abs(cp - cur.expPitch) > 4 then
			cur.extTicks += 1
		else
			cur.extTicks = 0
		end
		if cur.extTicks >= 2 then
			active = true
		end
	end
	cur.expYaw, cur.expPitch = nil, nil -- botStep re-marks them when it aims
	if manualKeysDown() then
		active = true
	end
	if active then
		if now >= cur.manualUntil then
			stats.note = "paused - you are playing; the farm resumes after 4s hands-off"
		end
		cur.manualUntil = now + 4
	end
end

----------------------------------------------------------------
-- Hit results (passive: the server's HitReport, decoded like the game)
----------------------------------------------------------------
local function onHitReport(code)
	-- the server sends no HitReport for a normal hit (verified with a 40s
	-- remote spy), so this only fills the results line if it ever does
	stats.results[code] = (stats.results[code] or 0) + 1
	stats.lastResult = RESULT_NAME[code] or ("code " .. tostring(code))
	if code ~= RESULT.INVALID then
		cur.invalidStreak = 0
		return
	end
	cur.invalidStreak += 1
	if cur.invalidStreak >= 5 then
		cur.invalidStreak = 0
		-- this runs on the game's remote-event thread: hop off it first
		later(function()
			if toggles.PitAutoKill then
				toggles.PitAutoKill:Set(false)
			end
			logLine("Error", "the server answered INVALID to 5 swings in a row - Auto Kill turned off")
		end)
	end
end

----------------------------------------------------------------
-- Life loop (10 Hz, own thread): death -> quick-drop -> back in the pit
----------------------------------------------------------------
local life = {
	dead = false,
	deadAt = 0,
	respawnAt = 0,
	pressed = false,
	pressAt = 0,
	holdKey = false, -- using the plain respawn key (non-"big" death screen)
	dropNext = 0,
	dropTries = 0,
}

local function lifeTick()
	local now = os.clock()
	local dead = isDead()

	if dead and not life.dead then
		life.dead, life.deadAt = true, now
		life.respawnAt = now + cfg.respawnDelay + math.random() * 0.4
		life.pressed, life.holdKey, life.dropTries = false, false, 0
		cur.target = nil
		stats.deaths += 1
		logLine("Info", ("died (%d this session)"):format(stats.deaths))
	elseif life.dead and not dead then
		life.dead = false
		if life.holdKey then
			life.holdKey = false
			later(function()
				pcall(DS._onHold, "key", false)
			end)
		end
		-- the game's own quick-back goes first; we are only the backup
		life.dropNext = now + 1.2 + math.random() * 0.8
		logLine("Info", "respawned")
	end

	-- "Pause while you play" covers respawn and drop-in too
	if cfg.yield and now < cur.manualUntil then
		return
	end

	if dead then
		if cfg.autoRespawn and not life.pressed and now >= life.respawnAt then
			life.pressed, life.pressAt = true, now
			later(function()
				local ok, res = pcall(DS._bigPress, "drop", os.clock(), Enum.UserInputType.MouseButton1)
				if not (ok and res == true) then
					-- flat death screen: hold the plain respawn key instead
					life.holdKey = true
					pcall(DS._onHold, "key", true)
				end
			end)
		elseif life.pressed and now - life.pressAt > 3.5 then
			-- nothing happened (an open menu blocks the death screen): retry
			if life.holdKey then
				life.holdKey = false
				later(function()
					pcall(DS._onHold, "key", false)
				end)
			end
			life.pressed = false
			life.respawnAt = now + 0.6
			stats.respawnWarn += 1
			if stats.respawnWarn % 3 == 1 then
				logLine("Warn", "respawn input is not going through - close any open menu")
			end
		end
		return
	end

	-- alive
	if not cfg.autoDrop then
		return
	end
	local state = MC.GetState()
	if not state or not inLobby(state) then
		life.dropTries = 0
		return
	end
	if now < life.dropNext then
		return
	end
	if life.dropTries >= 8 then
		-- the server keeps refusing: back off instead of hammering
		life.dropTries = 0
		life.dropNext = now + 12
		logLine("Error", ("drop refused (%s) - waiting 12s, stand inside the lobby drop zone"):format(
			tostring(LH.Stats and LH.Stats.lastReason or "?")
		))
		return
	end
	life.dropTries += 1
	life.dropNext = now + 2.6 + math.random() * 0.9
	later(function()
		if KP.IsOpen() then
			pcall(KP.DropIn) -- closes the kit sheet and drops
		else
			pcall(LH.Drop)
		end
	end)
end

----------------------------------------------------------------
-- Entity list for the Enemies tab / PITLOOPTARGETS()
----------------------------------------------------------------
local function enemyList()
	local state = MC.GetState()
	local out = {}
	if not state then
		return out
	end
	local list = collect()
	for _, rec in ipairs(list) do
		local m = rec.model
		if m ~= lp.Character and m.Parent and m:GetAttribute("Dead") ~= true then
			local dx = (rec.x0 + rec.x1) * 0.5 - state.x
			local dz = (rec.z0 + rec.z1) * 0.5 - state.z
			local dy = (rec.y0 + rec.y1) * 0.5 - (state.y + 0.9)
			out[#out + 1] = {
				name = m.Name,
				bot = isBot(m),
				accepted = modeAccepts(isBot(m)) and not protected(rec, state),
				dist = math.sqrt(dx * dx + dy * dy + dz * dz),
			}
		end
	end
	table.sort(out, function(a, b)
		return a.dist < b.dist
	end)
	return out
end

local function enemyLines()
	local list = enemyList()
	if #list == 0 then
		return "Nobody tracked yet."
	end
	local lines = {}
	for i, e in ipairs(list) do
		if i > 18 then
			lines[#lines + 1] = ("... and %d more"):format(#list - 18)
			break
		end
		lines[#lines + 1] = ("%s%s  %s  %.1f bl"):format(
			e.bot and "[bot] " or "[player] ",
			e.name,
			e.accepted and "target" or "skipped",
			e.dist
		)
	end
	return table.concat(lines, "\n")
end

----------------------------------------------------------------
-- UI
----------------------------------------------------------------
local Window = EZ:CreateWindow({
	Title = "PitLoop · Auto Farm",
	ToggleKey = Enum.KeyCode.RightShift,
	ToggleIcon = "swords",
})

local FarmTab = Window:AddTab("Farm", "zap")
local CombatTab = Window:AddTab("Combat", "swords")
local StatsTab = Window:AddTab("Stats", "activity")
local EnemiesTab = Window:AddTab("Enemies", "users")

----------------------------------------------------------------
-- Farm tab
----------------------------------------------------------------
local farm = FarmTab:AddLeftGroupbox("Auto Farm", "zap")
local death = FarmTab:AddRightGroupbox("Death & drop-in", "arrow-down")

local function offHands()
	-- the player just flipped a switch: start at once, not after a pause
	cur.manualUntil = 0
	cur.extTicks = 0
	cur.expYaw, cur.expPitch = nil, nil
end

-- Auto Farm is the master switch: on -> the four toggles below; off -> all
-- of them. handle:Set fires their callbacks, which is what moves the cfg.
local function setFarm(v)
	cfg.farm = v
	offHands()
	for id in pairs(FARM_SET) do
		local h = toggles[id]
		if h and (EZ.Flags[id] == true) ~= v then
			h:Set(v)
		end
	end
end

toggles.PitAutoFarm = farm:AddToggle("PitAutoFarm", {
	Text = "Auto Farm",
	Description = "The whole loop hands-free: drop into the pit, hunt enemies, kill them, quick-drop straight back in after every death. Turning this on enables the four toggles it is made of; turning it off stops everything.",
	Default = false,
	Callback = setFarm,
	Tooltip = "The main switch",
})

toggles.PitAutoKill = farm:AddToggle("PitAutoKill", {
	Text = "Auto Kill",
	Description = "Turns your view onto the nearest enemy (limited turn speed), walks up to it, and swings through the game's own attack path only when the crosshair has sat on it for a moment and the 1.9 cooldown meter is full.",
	Default = false,
	Callback = function(v)
		cfg.autoKill = v
		offHands()
	end,
	Tooltip = "Aims, chases and attacks. Never moves you with Chase off",
})

toggles.PitAutoSword = farm:AddToggle("PitAutoSword", {
	Text = "Auto Sword",
	Description = "While a fight is on and a non-melee item is held (bow, food, blocks), presses the hotbar key of your best sword (then axe, then spear). Leaves the hotbar alone whenever you are not fighting.",
	Default = false,
	Callback = function(v)
		cfg.autoSword = v
	end,
	Tooltip = "Fists and food do 1 damage - a sword does 4-8",
})

toggles.PitYield = farm:AddToggle("PitYield", {
	Text = "Pause while you play",
	Description = "The farm steps aside the moment you move the mouse or hold a movement / attack key, and resumes 4 seconds after you go hands-off. Leave it on unless you want the farm to fight you for the controls.",
	Default = true,
	Callback = function(v)
		cfg.yield = v
		offHands()
	end,
	Tooltip = "Nothing runs while your hands are on the controls",
})

farm:AddButton({
	Text = "Stop everything",
	Callback = function()
		if toggles.PitAutoFarm then
			toggles.PitAutoFarm:Set(false)
		end
	end,
	Tooltip = "Same as flipping Auto Farm off",
})

toggles.PitAutoDropIn = death:AddToggle("PitAutoDropIn", {
	Text = "Auto Drop In",
	Description = "Whenever you are alive in the lobby, presses the game's own Drop button (closes the kit sheet if it is open). Does nothing once you are in the pit.",
	Default = false,
	Callback = function(v)
		cfg.autoDrop = v
	end,
	Tooltip = "Drops you into the pit from the lobby",
})

toggles.PitAutoRespawn = death:AddToggle("PitAutoRespawn", {
	Text = "Auto Respawn",
	Description = "After a death, holds the quick-drop button on the death screen exactly like a player would, so the game itself respawns you and drops you back in.",
	Default = false,
	Callback = function(v)
		cfg.autoRespawn = v
		if not v and life.holdKey then
			life.holdKey = false
			later(function()
				pcall(DS._onHold, "key", false)
			end)
		end
	end,
	Tooltip = "Needed for the farm to keep going after a death",
})

death:AddSlider("PitRespawnDelay", {
	Text = "Respawn delay",
	Min = 1.0,
	Max = 5,
	Increment = 0.1,
	Suffix = "s",
	Default = 1.6,
	Callback = function(v)
		cfg.respawnDelay = v
	end,
	Tooltip = "The death screen ignores input for the first second; 1.6-2.0 reads like a player tapping straight through",
	VisibleWhen = "PitAutoRespawn",
})

local stSec = FarmTab:AddSection("Status")
labels.phase = stSec:AddLabel({ Text = "Status: —", Size = 1.0, DoesWrap = true })
labels.hint = stSec:AddLabel({
	Text = "All switches are OFF until you flip them. Bots only by default - switch Targets on the Combat tab to fight players too. Hands off the mouse and keys for 4 seconds to let it run.",
	Size = 0.9,
	DoesWrap = true,
})

local act = FarmTab:AddSection("Activity")
log = act:AddLog({ Text = "Activity", Height = 150 })

----------------------------------------------------------------
-- Combat tab
----------------------------------------------------------------
local tg = CombatTab:AddLeftGroupbox("Targets", "crosshair")
local aimBox = CombatTab:AddRightGroupbox("Aiming & movement", "move")

tg:AddDropdown("PitTargets", {
	Text = "Targets",
	Values = { "Bots only", "Bots + Players", "Players only" },
	Default = "Bots only",
	Callback = function(v)
		cfg.targets = v
		cur.target = nil
	end,
	Tooltip = "Bots are the AI players (under Workspace.Bots) - they never report you. Real players can, so think before adding them.",
})

toggles.PitChase = tg:AddToggle("PitChase", {
	Text = "Chase targets",
	Description = "Walks to enemies that are out of reach. Off = aura only: it aims and swings at whoever is already inside your 3-block reach and never moves you.",
	Default = true,
	Callback = function(v)
		cfg.chase = v
	end,
})

tg:AddSlider("PitFightDist", {
	Text = "Fight distance",
	Min = 1.5,
	Max = 3.2,
	Increment = 0.1,
	Suffix = " bl",
	Default = 2.4,
	Callback = function(v)
		cfg.fightDist = v
	end,
	Tooltip = "How close to stand from the target's centre (blocks). The game's reach is 3.0 to the hitbox",
	VisibleWhen = "PitChase",
})

tg:AddSlider("PitMaxDist", {
	Text = "Max target distance",
	Min = 10,
	Max = 100,
	Increment = 5,
	Suffix = " bl",
	Default = 60,
	Callback = function(v)
		cfg.maxDist = v
	end,
	Tooltip = "Enemies farther than this are ignored (the pit is about 120 blocks across)",
	VisibleWhen = "PitChase",
})

aimBox:AddSlider("PitAimSpeed", {
	Text = "Aim speed",
	Min = 8,
	Max = 120,
	Increment = 1,
	Suffix = "°/tick",
	Default = 45,
	Callback = function(v)
		cfg.aimSpeed = v
	end,
	Tooltip = "How many degrees the view may turn per game tick (20 ticks/s). 45 = a 180° flick in 4 ticks; low values track smoothly but reach the target later",
})

aimBox:AddSlider("PitSettle", {
	Text = "Aim settle",
	Min = 0,
	Max = 12,
	Increment = 1,
	Suffix = " ticks",
	Default = 4,
	Callback = function(v)
		cfg.settle = math.floor(v + 0.5)
	end,
	Tooltip = "The crosshair must sit on a new target this many ticks (1 tick = 50ms) before the first swing - a human tracks before clicking",
})

aimBox:AddSlider("PitLead", {
	Text = "Motion lead",
	Min = 0,
	Max = 4,
	Increment = 0.5,
	Suffix = " ticks",
	Default = 1.5,
	Callback = function(v)
		cfg.lead = v
	end,
	Tooltip = "Aims this many ticks ahead of a moving target. 1.5 matches the swing's own delay; raise it for fast strafing bots",
})

aimBox:AddSlider("PitStrength", {
	Text = "Swing at meter",
	Min = 0.85,
	Max = 1,
	Increment = 0.01,
	Default = 0.92,
	Callback = function(v)
		cfg.strength = v
	end,
	Tooltip = "Only swing once the 1.9 attack meter has recharged this far. Early swings do reduced damage AND reset the meter",
})

toggles.PitSprint = aimBox:AddToggle("PitSprint", {
	Text = "Sprint",
	Description = "Sprints while chasing (needs more than 6 hunger). Sprint hits knock the target back.",
	Default = true,
	Callback = function(v)
		cfg.sprint = v
	end,
})

toggles.PitStrafe = aimBox:AddToggle("PitStrafe", {
	Text = "Circle-strafe",
	Description = "Sidesteps around the target while trading hits. Off by default: standing still keeps every swing on a steady aim.",
	Default = false,
	Callback = function(v)
		cfg.strafe = v
	end,
})

toggles.PitRally = aimBox:AddToggle("PitRally", {
	Text = "Rally to drop zone",
	Description = "With no enemy around, walks back under the lobby where enemies land instead of waiting wherever the last fight ended.",
	Default = true,
	Callback = function(v)
		cfg.rally = v
	end,
})

toggles.PitUnstick = aimBox:AddToggle("PitUnstick", {
	Text = "Anti-stuck",
	Description = "If walking gets nowhere for 1.5s, sidesteps and hops; after three strikes gives up on that target for 8s.",
	Default = true,
	Callback = function(v)
		cfg.unstick = v
	end,
})

----------------------------------------------------------------
-- Stats tab
----------------------------------------------------------------
local you = StatsTab:AddLeftGroupbox("You", "user")
local fight = StatsTab:AddRightGroupbox("Fight", "swords")

labels.hp = you:AddLabel({ Text = "HP: —", Size = 1.1 })
barHp = you:AddProgressBar("PitHpBar", { Max = 20, Default = 20, Text = "Health" })
labels.kills = you:AddLabel({ Text = "Kills: —", Size = 1.1 })
labels.gold = you:AddLabel({ Text = "Gold: —", Size = 1.1 })
labels.session = you:AddLabel({ Text = "Session: —", Size = 1.1 })

labels.swings = fight:AddLabel({ Text = "Swings: —", Size = 1.0, DoesWrap = true })
labels.results = fight:AddLabel({ Text = "Results: —", Size = 1.0, DoesWrap = true })
labels.target = fight:AddLabel({ Text = "Target: —", Size = 1.0, DoesWrap = true })
labels.rate = fight:AddLabel({ Text = "Rate: —", Size = 1.1 })
labels.error = fight:AddLabel({ Text = "Last error: none", Size = 1.0, DoesWrap = true })

----------------------------------------------------------------
-- Enemies tab
----------------------------------------------------------------
local enSec = EnemiesTab:AddSection("Enemies tracked by the game")
labels.enemies = enSec:AddLabel({ Text = "Loading…", Size = 1.0, DoesWrap = true })
enSec:AddButton({
	Text = "Refresh",
	Callback = function()
		pcall(function()
			labels.enemies:Set(enemyLines())
		end)
	end,
})

----------------------------------------------------------------
-- Listeners: hit results + kill credit
----------------------------------------------------------------
local Remotes = RS:WaitForChild("Remotes", 15)
local HitReport = Remotes and Remotes:WaitForChild("HitReport", 10)
if HitReport then
	-- server -> client only; we just read it (same layout as CombatController)
	track(HitReport.OnClientEvent:Connect(function(_, buf)
		if typeof(buf) == "buffer" and buffer.len(buf) >= 2 then
			onHitReport(buffer.readu8(buf, 0))
		end
	end))
else
	warn("[PitLoop] Remotes.HitReport not found - hit results will not be counted")
end

track(lp:GetAttributeChangedSignal("Kills"):Connect(function()
	local now = lp:GetAttribute("Kills") or 0
	if now > (stats.lastKillCount or stats.kills0) then
		stats.lastKill = cur.target and cur.target.model.Name or "—"
		logLine("Success", ("kill: %s - %d this session"):format(stats.lastKill, now - stats.kills0))
	end
	stats.lastKillCount = now
end))

----------------------------------------------------------------
-- Loops (own threads; the tick brain is hooked further down)
----------------------------------------------------------------
task.spawn(function()
	while Running do
		local ok, err = pcall(lifeTick)
		if not ok then
			stats.lastError = "life: " .. tostring(err)
		end
		task.wait(0.1)
	end
end)

-- The game's own PreStep (nil, or a mythic item's). Our wrapper is chained
-- after it so our keys win. Declared here because the stats loop's watchdog
-- re-chains the wrapper if the game ever assigns PreStep again.
local prevPreStep = MC.PreStep
local inWrap = false
local preStepWrapper

local function refreshStats(n)
	local kills = lp:GetAttribute("Kills") or 0
	local gold = lp:GetAttribute("Gold") or 0
	local now = os.clock()
	stats.kills = kills - stats.kills0
	stats.goldEarned = math.max(0, gold - stats.gold0)
	if now - stats.kpmT >= 30 then
		stats.rate = (kills - stats.kpmK) / ((now - stats.kpmT) / 60)
		stats.kpmT, stats.kpmK = now, kills
	end

	local hpNow, hpMax = hp()
	barHp:SetMax(hpMax)
	barHp:Set(math.floor(hpNow + 0.5))
	local r = stats.results
	labels.hp:Set(("HP: %.1f / %d%s"):format(hpNow, hpMax, isDead() and "  (dead)" or ""))
	labels.kills:Set(("Kills: %d  (+%d this session)   Deaths: %d"):format(kills, stats.kills, stats.deaths))
	labels.gold:Set(("Gold: %d  (+%d this session)"):format(gold, stats.goldEarned))
	labels.session:Set(("Session: %dm%02ds   Drops via drop-in: %d   Equips: %d"):format(
		(now - sessionStart) / 60,
		(now - sessionStart) % 60,
		math.max(0, (LH.Stats and LH.Stats.drops or 0) - stats.drops0),
		stats.equips
	))
	labels.swings:Set(("Swings: %d queued · %d reached the target · %d air · %d dropped by the game\nLanded (target HP dropped): %d · no damage: %d · killing blows: %d"):format(
		stats.sent, stats.melee, stats.air, stats.swallowed, stats.landed, stats.missed, stats.killBlows
	))
	labels.results:Set(("Server results (HitReport is not sent for normal hits): full %d · excess %d · no damage %d · target dead %d · too far %d · INVALID %d · safe zone %d   (last: %s)"):format(
		r[RESULT.FULL] or 0,
		r[RESULT.EXCESS] or 0,
		r[RESULT.NO_DAMAGE] or 0,
		r[RESULT.TARGET_DEAD] or 0,
		r[RESULT.TOO_FAR] or 0,
		r[RESULT.INVALID] or 0,
		r[RESULT.SAFE_ZONE] or 0,
		stats.lastResult
	))
	local t = cur.target
	labels.target:Set(("Target: %s%s   Phase: %s"):format(
		t and t.model.Name or "—",
		t and (isBot(t.model) and " (bot)" or " (player)") or "",
		stats.phase
	))
	labels.rate:Set(("Rate: %.1f kills/min (30s window)   Tick errors: %d"):format(stats.rate, stats.errCount))
	labels.error:Set("Last error: " .. stats.lastError)
	if stats.note ~= stats.noteShown then
		stats.noteShown = stats.note
		logLine("Warn", stats.note)
	end
	pcall(function()
		labels.phase:Set("Status: " .. stats.phase)
	end)
	if n % 4 == 0 then
		pcall(function()
			labels.enemies:Set(enemyLines())
		end)
	end
	if not anyOn() then
		stats.phase = "off (nothing enabled)"
	end

	-- the game assigns PreStep once at init; re-chain if it ever does again
	if MC.PreStep ~= preStepWrapper then
		local foreign = MC.PreStep
		if type(foreign) == "function" then
			prevPreStep = foreign
		end
		MC.PreStep = preStepWrapper
	end
end

task.spawn(function()
	local n = 0
	while Running do
		n += 1
		local ok, err = pcall(refreshStats, n)
		if not ok then
			stats.lastError = "stats: " .. tostring(err)
		end
		task.wait(0.5)
	end
end)

----------------------------------------------------------------
-- Hook the game's tick. Chained AFTER the game's own PreStep (a mythic
-- item owns it) so our keys win. A re-entry flag keeps a foreign wrapper
-- from recursing through us. No UI calls on this thread: notes go through
-- stats.note and the stats loop prints them.
----------------------------------------------------------------
preStepWrapper = function(state, input)
	if prevPreStep then
		prevPreStep(state, input)
	end
	if inWrap then
		return
	end
	inWrap = true
	local ok, err = pcall(function()
		senseManual()
		botStep(state, input)
	end)
	inWrap = false
	if not ok then
		stats.errCount += 1
		stats.lastError = tostring(err)
		if stats.errCount % 20 == 1 then
			stats.note = ("tick error #%d: %s"):format(stats.errCount, tostring(err))
		end
	end
end
MC.PreStep = preStepWrapper

----------------------------------------------------------------
-- Info hooks
----------------------------------------------------------------
getgenv().PITLOOP = function()
	local hpNow, hpMax = hp()
	local state = MC.GetState()
	local drops = LH.Stats and LH.Stats.drops or 0
	return {
		phase = stats.phase,
		farm = cfg.farm,
		autoKill = cfg.autoKill,
		autoDrop = cfg.autoDrop,
		autoRespawn = cfg.autoRespawn,
		autoSword = cfg.autoSword,
		dead = isDead(),
		hp = hpNow .. "/" .. hpMax,
		pos = state and string.format("%.1f,%.1f,%.1f", state.x, state.y, state.z) or "none",
		inLobby = state and inLobby(state) or false,
		target = cur.target and cur.target.model.Name or "none",
		kills = lp:GetAttribute("Kills"),
		killsThisSession = stats.kills,
		deaths = stats.deaths,
		swings = stats.sent .. " queued / " .. stats.melee .. " at target / " .. stats.air .. " air / " .. stats.landed .. " landed / " .. stats.missed .. " no damage / " .. stats.killBlows .. " kill blows",
		lastResult = stats.lastResult,
		drops = drops - stats.drops0,
		equips = stats.equips,
		hold = tostring(HB.GetHeldId()),
		paused = os.clock() < cur.manualUntil,
		hookOk = MC.PreStep == preStepWrapper,
		tickErrors = stats.errCount,
		lastError = stats.lastError,
		sessionSecs = math.floor(os.clock() - sessionStart),
	}
end

getgenv().PITLOOPTARGETS = enemyList

-- Last-tick aim/pick numbers, for diagnosing "why is it not swinging".
getgenv().PITLOOPDEBUG = function()
	local d = cur.dbg or {}
	local t = cur.target
	local s = MC.GetState()
	local GuiService = game:GetService("GuiService")
	return {
		tick = d.tick or -1,
		target = t and string.format("%s box %.2f,%.2f,%.2f>%.2f,%.2f,%.2f", t.model.Name, t.x0, t.y0, t.z0, t.x1, t.y1, t.z1) or "none",
		me = s and string.format("%.2f,%.2f,%.2f", s.x, s.y, s.z) or "none",
		want = string.format("%.1f,%.1f", d.wy or 0, d.wp or 0),
		lookThen = string.format("%.1f,%.1f", d.ly or 0, d.lp or 0),
		lookNow = string.format("%.1f,%.1f", MC.GetLook()),
		aimErr = string.format("%.1f", d.err or -1),
		dist = string.format("%.2f", d.dist or -1),
		targetSpeed = string.format("%.1f bl/s", d.v or -1),
		selfPickKind = tostring(d.pk),
		selfOnTarget = tostring(d.on),
		gameRangeTarget = tostring(d.rt),
		onTicks = cur.onTicks,
		engaged = tostring(cur.engaged),
		strength = string.format("%.2f", CC.GetCooledAttackStrength()),
		guiOpen = tostring(MC.IsGuiOpen and MC.IsGuiOpen()),
		textbox = tostring(UIS:GetFocusedTextBox() ~= nil),
		menu = tostring(GuiService.MenuIsOpen),
	}
end

getgenv().PITLOOPSTART = function()
	if toggles.PitAutoFarm then
		toggles.PitAutoFarm:Set(true)
	end
end

getgenv().PITLOOPSTOP = function()
	if toggles.PitAutoFarm then
		toggles.PitAutoFarm:Set(false)
	end
	releaseInputNow()
end

getgenv().PITLOOPSET = function(key, value)
	if cfg[key] == nil then
		return false, "no such setting: " .. tostring(key)
	end
	cfg[key] = value
	offHands()
	return true
end

----------------------------------------------------------------
-- Wire-up (order matters)
----------------------------------------------------------------
QuickBar:Bind(EZ, Window)
NotifHistory:Bind(EZ, Window)
QuickBar:Pin("PitAutoFarm", { Icon = "zap" })
QuickBar:Pin("PitAutoKill", { Icon = "crosshair" })
QuickBar:Pin("PitAutoDropIn", { Icon = "arrow-down" })
SaveManager:LoadAutoloadConfig() -- LAST: pushes saved values into elements

----------------------------------------------------------------
-- Teardown
----------------------------------------------------------------
local destroyed = false
local function teardown()
	if destroyed then
		return
	end
	destroyed = true
	Running = false
	releaseInputNow()
	if life.holdKey then
		pcall(DS._onHold, "key", false)
	end
	if MC.PreStep == preStepWrapper then
		MC.PreStep = prevPreStep
	end
	for _, conn in ipairs(Conns) do
		pcall(function()
			conn:Disconnect()
		end)
	end
	pcall(function() QuickBar:Destroy() end)
	pcall(function() NotifHistory:Destroy() end)
	pcall(function() Window:Destroy() end) -- close the UI too, so re-runs are clean
	getgenv().__PITLOOP_EZ_LOADED = nil
	getgenv().__PITLOOP_EZ_DESTROY = nil
	for _, name in ipairs({ "PITLOOP", "PITLOOPSTART", "PITLOOPSTOP", "PITLOOPSET", "PITLOOPTARGETS", "PITLOOPDEBUG" }) do
		getgenv()[name] = nil
	end
end
getgenv().__PITLOOP_EZ_DESTROY = teardown
EZ:OnDestroy(teardown)

getgenv().__PITLOOP_EZ_LOADED = true
local startState = MC.GetState()
local where = "loading"
if startState then
	where = isDead() and "dead" or (inLobby(startState) and "in the lobby" or "in the pit")
end
log:Info(("loaded - you are %s · flip Auto Farm to run the whole loop"):format(where))
EZ:Notify({ Title = "PitLoop · Auto Farm", Content = "RightShift toggles the menu. Auto Farm drops in, hunts and quick-drops back after deaths.", Type = "info" })
