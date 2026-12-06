-- Game guard: this module only runs in its own game.
-- game.GameId is the universe id (10776896401), so every place in that
-- game matches. Anywhere else (autoexec, a shared hub, a wrong map
-- entry) it exits before touching anything.
if game.GameId ~= 10776896401 then return end

--[[
	CraterLoop — kill aura + auto play for "+1 UPGRADE PER KILL" (EZ Hub)
	Built on EZ-UI-Library (https://github.com/Beastaive22/EZ-UI-Library)
	Executor: Potassium / sUNC

	The game is a custom Minecraft-clone voxel engine (internal name CRATER):
	128x80x128 block grid, 3 studs per block, 20 TPS, NO Humanoid physics.
	Players AND the lobby "players" (bots) are entities in
	ReplicatedStorage.Entities/<id> replicated through binary Snap buffers.
	The client engine exposes everything through two cached modules:
	  Views     require(lp.PlayerScripts.Client.Views) -> .list[id] (entities),
	            .localId, .latestSnapTick, .onAdded/.onRemoved
	  Controller require(lp.PlayerScripts.Client.Controller) -> .act(...) (the
	            game's own action sender), .phys (own entity, client-authoritative
	            position — writing x/y/z moves you on the server next tick),
	            .alive, .hotbar, .selected

	Verified protocol (live-tested in client, incl. what the server REJECTS):
	  melee   : Controller.act("attack", entityId, slot, Views.latestSnapTick)
	            + act("swing") — reach ~3.1 blocks
	  pacing  : the server enforces a GLOBAL attack cooldown of exactly 0.625s
	            (MC 1.9 sword swing, 1.6 attacks/s — measured: hits land only
	            at 0.75/1.4/2.45s cumulative on a 0.1-0.6s attack ladder).
	            Every faster swing is silently rejected, so the loops pace at
	            the cooldown (+4% jitter) instead of guessing.
	  aim     : engine pitch is INVERTED (+pitch looks DOWN) — face the torso
	            with pitch = -deg(atan2(dy, flat)). Server-truth positions are
	            the view's tx/ty/tz (x/y/z lags ~3 interpolation ticks).
	  safezone: attacks fired while YOU stand on the spawn island are
	            rejected (protection is one-way for you, not for the bots
	            fighting there) — the loops gate on it and Auto Play drops
	            out of spawn with the game's own Play action first
	  hops    : write Controller.phys.x/y/z, then wait TWO Heartbeats (~33ms)
	            before the first swing — the attack must arrive AFTER the Move
	            packet carries the new position, or the server still sees the
	            old one
	  kills   : Evt broadcasts ("death", victimId, killerId, ...) — exact kill
	            credit for the log when killerId == our entity id
	  heal    : golden_head/steak = instant act("use", slot, yaw, pitch);
	            gapple = use, hold ~1.8s, release
	  respawn : act("play") — both the death screen and the SPAWN button

	Features (all default OFF except the safe ones):
	  Kill Aura  — attacks the nearest acceptable entity in reach at adaptive,
	               humanized pace (re-evaluates nearest every swing so it
	               rotates naturally, aims at the target, micro pauses,
	               drops a target that stops taking damage). Never moves you.
	  Auto Play  — the farm: drops out of spawn (Play) if needed, hops to the
	               nearest arena bot (random angle, 1-2 blocks off), kills,
	               re-targets, auto-eats when low, respawns when dead.
	  Auto Eat   — golden head / steak (instant) or golden apple (held), picked
	               from YOUR hotbar, restores the slot after.
	  Auto Respawn — deaths counted, act("play") after a delay.

	Info hooks (callable any time, e.g. from an MCP probe):
	  getgenv().CRAURA()               full status dump
	  getgenv().CRAURASTART()          flip Kill Aura + Auto Play on
	  getgenv().CRAURASTOP()           flip both off
	  getgenv().CRAURATARGETS()        live entity table (id, name, bot, hp, dist)
	  getgenv().__CRAURA_EZ_DESTROY()  stop everything and close the window
]]

print("[CRAURA] starting")
if getgenv().__CRAURA_EZ_LOADED then
	pcall(function() getgenv().__CRAURA_EZ_DESTROY() end)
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
SaveManager:Bind(EZ, "CraterAuraConfigs")
ThemeManager:Bind(EZ, { File = "CraterAura_Theme.txt" })
ThemeManager:LoadSaved() -- apply saved theme before the window builds: no colour flash
for name, tbl in EZ.Themes do
	ThemeManager:AddTheme(name, tbl)
end

----------------------------------------------------------------
-- Game access
----------------------------------------------------------------
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local lp = Players.LocalPlayer
local PSC = lp.PlayerScripts:WaitForChild("Client")

local Views = require(PSC:WaitForChild("Views"))
local Controller = require(PSC:WaitForChild("Controller"))
local Net = require(game.ReplicatedStorage.Shared.Net)
local Config = require(game.ReplicatedStorage.Shared.Config)
local Items = require(game.ReplicatedStorage.Shared.Items)
local World = require(game.ReplicatedStorage.Shared.World)
local Blocks = require(game.ReplicatedStorage.Shared.Blocks)

-- measured server attack cooldown: 0.625s (MC 1.9 sword swing). Swings
-- faster than this are silently rejected, so this IS the swing pace.
local SWING_CD = 0.625

----------------------------------------------------------------
-- Safe zone (spawn island): geometric check from the game's own config
-- constants. World.isSafeZone answers inconsistently for distant points,
-- but the protection region is exactly: y >= SPAWN_FLOOR_Y-6 and XZ within
-- SAFE_RADIUS of the island center (verified against live rejections).
----------------------------------------------------------------
local SAFE_MIN_Y = Config.SPAWN_FLOOR_Y - 6 -- 63
local SAFE_R2 = Config.SAFE_RADIUS * Config.SAFE_RADIUS
local SAFE_CX = Config.CENTER_X + 0.5
local SAFE_CZ = Config.CENTER_Z + 0.5

local function inSafe(x, y, z)
	if y < SAFE_MIN_Y then
		return false
	end
	local dx, dz = x - SAFE_CX, z - SAFE_CZ
	return dx * dx + dz * dz <= SAFE_R2
end

----------------------------------------------------------------
-- State
----------------------------------------------------------------
local Running = true
local Conns = {}
local log -- Activity log on the Aura tab
local auraToggle, playToggle -- toggle handles (assigned when UI builds)
local lblStatus -- status label on Stats tab

local function track(conn)
	Conns[#Conns + 1] = conn
	return conn
end

local cfg = {
	aura = false, -- kill aura (attacks in reach, no movement)
	autoPlay = false, -- full farm: drop in, hop to bots, kill, re-target
	targets = "Bots only", -- "Bots only" | "Bots + Players" | "Players only"
	range = 3.0, -- attack reach in blocks (server checks ~3.1)
	fightDist = 2.7, -- where hops put you: at the edge of your reach, so
	-- bots have to walk into range to hit back
	behind = true, -- hops land behind the bot's facing, not on a random side
	jitter = true, -- +/-3% randomization on every swing gap
	microPause = true, -- occasional 0.4-1.2s "human" pauses
	autoAim = true, -- camera-lock the engaged target every frame
	hopAssist = false, -- teleport to targets when out of reach (aura-only)
	hopRange = 24, -- max hop distance in blocks
	strafe = true, -- tiny position nudges between swings
	skipSafe = true, -- never swing at bots standing on the spawn island
	autoEat = false, -- heal when HP below threshold
	eatBelow = 8, -- HP threshold
	autoRespawn = false, -- act("play") when dead (part of Auto Play too)
	respawnDelay = 1.5,
	skipTeammates = true, -- never swing at Team == mine
	antiStuck = true, -- drop a target that stops taking damage
}

local stats = {
	phase = "—",
	kills0 = lp:GetAttribute("Kills") or 0,
	gold0 = lp:GetAttribute("Gold") or 0,
	deaths = 0,
	sent = 0,
	landed = 0, -- swings where the target's HP dropped within 0.45s
	kills = 0,
	goldEarned = 0,
	lastHit = "—",
	lastKill = "—",
	botsAlive = 0,
	playersAlive = 0,
	rate = 0, -- kills/min
	kpmWindow = { t = os.clock(), k0 = lp:GetAttribute("Kills") or 0 },
}

local auraToken = 0 -- invalidates the aura loop on toggle
local playToken = 0 -- invalidates the farm loop on toggle
local sessionStart = os.clock()

----------------------------------------------------------------
-- Helpers
----------------------------------------------------------------
local function setState(text)
	stats.phase = text
	if lblStatus then
		pcall(function() lblStatus:Set("Status: " .. text) end)
	end
end

local function alive()
	return Controller.alive == true
end

local function entName(e)
	local n = e.folder:GetAttribute("Name")
	if type(n) == "string" then
		return n
	end
	return e.model.model.Name
end

local function isBot(e)
	return e.folder:GetAttribute("UserId") == 0
end

local function entHealth(e)
	local h = e.folder:GetAttribute("Health")
	if type(h) ~= "number" then
		return 20
	end
	return h
end

-- server-truth position: the Snap target (tx/ty/tz) is where the server
-- put the entity; the interpolated x/y/z trails it by ~3 ticks, which is
-- 0.5+ blocks for a moving bot — enough to miss. Fall back to x/y/z.
local function srv(e)
	return e.tx or e.x, e.ty or e.y, e.tz or e.z
end

local function isTeammate(e)
	if not cfg.skipTeammates then
		return false
	end
	local mine = lp:GetAttribute("Team")
	if type(mine) ~= "string" then
		return false
	end
	return e.folder:GetAttribute("Team") == mine
end

-- wantTarget(e): does the current target filter accept this entity?
-- Safe-zone entities are skipped: we can't hurt them from there anyway
-- (they trade blows among themselves; our swings from the island get
-- rejected), and chasing them is how the old loop got stuck.
local function wantTarget(e)
	if not e or e.isLocal or not e.alive or not e.seen or e.mine then
		return false
	end
	local sx, sy, sz = srv(e)
	if cfg.skipSafe and inSafe(sx, sy, sz) then
		return false
	end
	if isTeammate(e) then
		return false
	end
	local bot = isBot(e)
	local mode = cfg.targets
	if mode == "Bots only" then
		return bot
	elseif mode == "Players only" then
		return not bot
	end
	return true -- Bots + Players
end

-- squared distance in BLOCKS between me and a view's server-truth position
local function dist2(e)
	local p = Controller.phys
	local sx, sy, sz = srv(e)
	local dx, dy, dz = sx - p.x, sy - p.y, sz - p.z
	return dx * dx + dy * dy + dz * dz
end

local function inSafeNow()
	local p = Controller.phys
	return inSafe(p.x, p.y, p.z)
end

-- face a block-space point. Engine convention: dir = (-sin yaw, sin pitch,
-- cos yaw) and pitch is INVERTED — +pitch looks DOWN (verified: look(0,45)
-- returns dy=-0.707). So face a target below the eye with a POSITIVE pitch.
local function facePoint(x, y, z)
	local p = Controller.phys
	local dx, dy, dz = x - p.x, y - p.y, z - p.z
	local flat = math.sqrt(dx * dx + dz * dz)
	p.yaw = math.deg(math.atan2(-dx, dz))
	if flat > 0.05 then
		p.pitch = -math.deg(math.atan2(dy, flat))
	end
end

local function faceEntity(e)
	local sx, sy, sz = srv(e)
	facePoint(sx, sy + 0.9 * (e.scale or 1), sz)
end

-- first clear standing height for a column (for raw hop endpoints that may
-- sit inside terrain — e.g. midpoints of a long trip)
local function safeY(x, y, z)
	if landingClear(x, y + 0.05, z) then
		return y + 0.05
	end
	for _, dy in { 1, 2, 3, -1, -2, -3, 4, 5 } do
		if landingClear(x, y + dy + 0.05, z) then
			return y + dy + 0.05
		end
	end
	return nil
end

-- hop: client-authoritative teleport (the Move packet carries the write
-- the same tick). Auto Play hops land at `fightDist` from the bot — the
-- edge of OUR reach, so a bot has to walk into range to hit back — and
-- behind its facing by default, so it must turn around to swing.
local function hopTo(x, y, z, standOff)
	local p = Controller.phys
	if Controller.carts and Controller.carts.riding then
		pcall(function()
			Controller.carts.dismount(p, false)
		end)
	end
	local ang = math.random() * math.pi * 2
	local r = standOff or (0.9 + math.random() * 1.1)
	local lx, ly, lz = x + math.cos(ang) * r, y, z + math.sin(ang) * r
	if standOff == 0 then
		-- pathing midpoint: snap to the first clear height in this column
		ly = safeY(lx, ly, lz) or (ly + 2)
	else
		ly = safeY(lx, ly, lz) or (ly + 2)
	end
	p.x, p.z = lx, lz
	p.y = ly
	p.mx, p.my, p.mz = 0, 0, 0
	p.fallDistance = 0
end

-- solid-cell check against the client's own world data: landing inside a
-- block is what makes teleports look slow — Physics.pushOut shoves the
-- capsule out over several ticks (a visible glide). Only write a position
-- whose feet+head cells (and the capsule's edge columns) are actually free.
local function solidAt(bx, by, bz)
	local id = World.get(bx, by, bz)
	return id ~= nil and Blocks.SOLID[id + 1] == true
end

local function landingClear(x, y, z)
	local bx, by, bz = math.floor(x), math.floor(y), math.floor(z)
	-- feet cell, head cell, and the capsule's edge columns (0.3 half-width)
	if solidAt(bx, by, bz) or solidAt(bx, by + 1, bz) then
		return false
	end
	for _, off in { -0.3, 0.3 } do
		local ex = math.floor(x + off)
		local ez = math.floor(z + off)
		if solidAt(ex, by, ez) or solidAt(ex, by + 1, ez) then
			return false
		end
	end
	return true
end

-- the engaged target, shared with the camera-lock loop
local focus = { id = nil }

-- combat hop: crisp landing (position pinned for a few frames — no falling
-- wobble), at the fight-distance ring around the bot's SERVER position.
-- Candidates are tested against the world data so we never land inside a
-- block — an instant cut, not a push-out glide.
local function hopToEntity(e)
	local sx, sy, sz = srv(e)
	local r = math.clamp((cfg.fightDist or 2.7) + (math.random() - 0.5) * 0.3, 1.2, (cfg.range or 3) + 0.05)
	local p = Controller.phys
	if Controller.carts and Controller.carts.riding then
		pcall(function()
			Controller.carts.dismount(p, false)
		end)
	end
	-- candidate angles: behind-the-facing first (if enabled), then the rest
	local angles, behindFirst = {}, false
	if cfg.behind and type(e.tyaw) == "number" then
		table.insert(angles, math.rad(e.tyaw)) -- behind = pos + (sin, -cos)*r
		behindFirst = true
	end
	local base = math.random() * math.pi * 2
	for i = 0, 9 do
		table.insert(angles, base + i * (math.pi * 2 / 10))
	end
	local hx, hz, hy, pinned
	for ai, ang in ipairs(angles) do
		local cx, cz
		if ai == 1 and behindFirst then
			cx = sx + math.sin(ang) * r
			cz = sz - math.cos(ang) * r
		else
			cx = sx + math.cos(ang) * r
			cz = sz + math.sin(ang) * r
		end
		-- try the bot's floor level, then a step up/down (bots on ledges)
		for _, dy in { 0, 1, -1 } do
			if landingClear(cx, sy + dy + 0.05, cz) then
				hx, hz, hy = cx, cz, sy + dy + 0.05
				pinned = true
				break
			end
		end
		if hx then
			break
		end
	end
	if not hx then
		-- nothing verified clear (shouldn't happen in open arena): take the
		-- behind point raw, no pin — physics resolves it
		local ang = angles[1]
		hx = sx + math.sin(ang) * r
		hz = sz - math.cos(ang) * r
		hy = sy + 0.05
		pinned = false
	end
	p.x, p.z = hx, hz
	p.y = hy
	p.mx, p.my, p.mz = 0, 0, 0
	p.fallDistance = 0
	if pinned then
		-- pin the landing for 2 frames: gravity can't start a falling arc
		task.spawn(function()
			for _ = 1, 2 do
				RunService.Heartbeat:Wait()
				p.y = hy
				p.my = 0
				p.mx, p.mz = 0, 0
			end
		end)
	end
end

-- tiny strafe nudge between swings: like sidestepping in a 1.8 fight
local function strafeNudge()
	if not cfg.strafe then
		return
	end
	local p = Controller.phys
	local ang = math.random() * math.pi * 2
	p.x += math.cos(ang) * 0.15
	p.z += math.sin(ang) * 0.15
end

----------------------------------------------------------------
-- Healing (auto eat)
----------------------------------------------------------------
-- heal items by preference: instant ones first, then food (needs hold+release)
local HEAL_PREF = { "golden_head", "aaa_steak", "god_apple", "golden_apple" }
local healState = { lastHeal = 0, eating = false }

local function findHealSlot()
	for _, itemId in ipairs(HEAL_PREF) do
		for slot = 1, 9 do
			local st = Controller.hotbar[slot]
			if st and st.id == itemId and (st.count or 1) > 0 then
				return slot, itemId
			end
		end
	end
	return nil
end

local function eatOnce()
	if healState.eating or not alive() then
		return
	end
	local slot, itemId = findHealSlot()
	if not slot then
		return
	end
	if os.clock() - healState.lastHeal < 2.5 then
		return -- pacing: one heal per 2.5s max
	end
	healState.lastHeal = os.clock()
	healState.eating = true
	local restoreSlot = Controller.selected
	task.spawn(function()
		pcall(function()
			Controller.act("slot", slot)
			task.wait(0.12)
			local p = Controller.phys
			Controller.act("use", slot, p.yaw, p.pitch)
			Controller.act("swing")
			local def = Items.get(itemId)
			if def and def.kind == "food" then
				-- golden/god apple: server wants the 32-tick hold
				task.wait(1.8)
				Controller.act("release", p.yaw, p.pitch)
			end
			task.wait(0.15)
			Controller.act("slot", restoreSlot or 1)
		end)
		healState.eating = false
	end)
end

local function maybeEat()
	if not cfg.autoEat or healState.eating then
		return
	end
	local mine = Views.list[Views.localId]
	local hp = mine and entHealth(mine) or 20
	if hp <= cfg.eatBelow then
		eatOnce()
	end
end

----------------------------------------------------------------
-- Attack core + cooldown pacing
--
-- The server enforces a global 0.625s attack cooldown; anything faster is
-- a silently rejected swing. The loops pace exactly at the cooldown with
-- a small jitter, and a miss stretches only the NEXT gap a little
-- (self-correcting without a slow-moving multiplier).
----------------------------------------------------------------
local nextGapBonus = 0 -- one-shot extension after a miss
local function swingGap()
	local gap = SWING_CD * (0.97 + math.random() * 0.06) + nextGapBonus
	nextGapBonus = 0
	return gap
end

-- one swing: aim, fire the game's own attack packet, measure the result
local function swingAt(e, id)
	if cfg.autoAim then
		faceEntity(e)
	end
	Controller.act("attack", id, Controller.selected, Views.latestSnapTick)
	Controller.act("swing")
	stats.sent += 1
	strafeNudge()
	local h0 = entHealth(e)
	task.delay(0.45, function()
		local h1 = e.folder and e.folder:GetAttribute("Health")
		if type(h1) == "number" and h1 < h0 - 0.01 then
			stats.landed += 1
			stats.lastHit = ("%s -%.1f"):format(entName(e), h0 - h1)
		else
			nextGapBonus = 0.12 -- likely a rejection: give the next one room
		end
	end)
end

-- occasional human micro-pause (checked between swings, never during eat)
local function humanPause()
	if cfg.microPause and math.random() < 0.015 then
		task.wait(0.4 + math.random() * 0.8)
	end
end

-- pick the best target: wounded bots first (banking the kill beats
-- starting a fresh one), then nearest. Only within the hop horizon.
local function nearestTarget()
	local best, bestId, bestScore
	for id, e in pairs(Views.list) do
		if wantTarget(e) then
			local d = math.sqrt(dist2(e))
			local score = d - (20 - entHealth(e)) * 0.55 -- low HP pulls closer
			if best == nil or score < bestScore then
				best, bestId, bestScore = e, id, score
			end
		end
	end
	return best, bestId, best and dist2(best) or nil
end

----------------------------------------------------------------
-- Camera lock (per-frame): Main adds mouse deltas to phys.yaw/pitch every
-- frame, so a swing-time aim write is gone by the next frame — the view
-- drifted off target. This loop re-aims at the engaged target EVERY frame
-- while auto-aim is on, which is what actually holds the lock.
----------------------------------------------------------------
task.spawn(function()
	while Running do
		local id = focus.id
		local e = id and Views.list[id] or nil
		if e and e.alive and cfg.autoAim and (cfg.aura or cfg.autoPlay) and not healState.eating then
			local sx, sy, sz = srv(e)
			facePoint(sx, sy + 0.9 * (e.scale or 1), sz)
		end
		RunService.Heartbeat:Wait()
	end
end)

----------------------------------------------------------------
-- Kill Aura loop (attacks only — you keep control of movement)
----------------------------------------------------------------
local function auraLoop(token)
	local lockedId = nil
	local lockedSince = 0
	while Running and cfg.aura and token == auraToken do
		if not alive() then
			setState("DEAD — waiting (Auto Respawn or click Play)")
			task.wait(0.6)
			continue
		end
		if inSafeNow() then
			setState("SAFE ZONE — step off the island to fight")
			lockedId = nil
			focus.id = nil
			task.wait(0.5)
			continue
		end
		-- re-evaluate nearest every swing: lock-on only while the target
		-- stays alive, in range, and keeps taking damage
		local e, id = nil, nil
		if lockedId then
			local cur = Views.list[lockedId]
			if wantTarget(cur) and dist2(cur) <= (cfg.range + 1.5) ^ 2
				and (not cfg.antiStuck or os.clock() - lockedSince < 12 or stats.landed == 0) then
				e, id = cur, lockedId
			else
				lockedId = nil
			end
		end
		if not e then
			e, id = nearestTarget()
			lockedId = id
			lockedSince = os.clock()
		end
		focus.id = e and id or nil
		if not e then
			setState("NO TARGET — waiting for arena bots")
			lockedId = nil
			focus.id = nil
			task.wait(0.6)
			continue
		end
		local d = math.sqrt(dist2(e))
		if d > cfg.range then
			if cfg.hopAssist and d <= cfg.hopRange then
				setState(("HOPPING to %s"):format(entName(e)))
				hopToEntity(e)
				RunService.Heartbeat:Wait()
				RunService.Heartbeat:Wait() -- Move packet must flush first
			else
				lockedId = nil -- out of reach: re-pick on the next sweep
				focus.id = nil
				task.wait(0.2)
				continue
			end
		end
		if stats.landed == 0 and os.clock() - lockedSince > 12 and cfg.antiStuck then
			if log then
				log:Warn(("no damage on %s after 12s — dropping target"):format(entName(e)))
			end
			lockedId = nil
			focus.id = nil
			task.wait(0.3)
			continue
		end
		setState(("FIGHTING %s (%.0f hp)"):format(entName(e), entHealth(e)))
		swingAt(e, id)
		humanPause()
		task.wait(swingGap())
		maybeEat()
	end
	if token == auraToken then
		setState(cfg.aura and "STOPPED" or "IDLE")
	end
end

----------------------------------------------------------------
-- Auto Play loop (the farm: drop in, hop to bots, kill, re-target)
----------------------------------------------------------------
local lastDropAt = 0
local function playLoop(token)
	while Running and cfg.autoPlay and token == playToken do
		if not alive() then
			setState("DEAD — respawning")
			if os.clock() - lastDropAt > 5 then
				stats.deaths += 1
				lastDropAt = os.clock()
				if log then
					log:Warn("died — respawning in " .. cfg.respawnDelay .. "s")
				end
			end
			task.wait(cfg.respawnDelay)
			Controller.act("play")
			task.wait(2)
			if not alive() then
				Controller.act("return")
				task.wait(1)
			end
			continue
		end
		maybeEat()

		-- still on the spawn island? drop into the arena with the game's
		-- own Play action (this is the button the old loop never pressed)
		if inSafeNow() then
			local _, _, d = nearestTarget()
			if d and d <= cfg.hopRange then
				-- a reachable target exists (edge of the island): fight it
				-- from here instead of dropping
			else
				if os.clock() - lastDropAt > 4 then
					setState("DROPPING IN (Play)")
					if log then
						log:Print("in spawn — pressing Play to drop into the arena", Color3.fromHex("F2A65A"))
					end
					Controller.act("play")
					lastDropAt = os.clock()
				end
				task.wait(1.5)
				continue
			end
		end

		-- pick the nearest acceptable target (safe-zone bots already filtered)
		local e, id, d2 = nearestTarget()
		focus.id = e and id or nil
		if not e then
			setState("NO BOTS — waiting for the next drop")
			task.wait(1.5)
			continue
		end

		local d = math.sqrt(d2)
		if d > cfg.range then
			if d <= cfg.hopRange then
				setState(("HOPPING to %s"):format(entName(e)))
				hopToEntity(e)
				faceEntity(e)
				RunService.Heartbeat:Wait()
				RunService.Heartbeat:Wait() -- Move packet must flush first
			else
				-- too far for one hop: split the trip into hopRange chunks
				local p = Controller.phys
				local sx, sy, sz = srv(e)
				local steps = math.ceil(d / cfg.hopRange)
				hopTo(
					p.x + (sx - p.x) / steps,
					p.y + (sy - p.y) / steps,
					p.z + (sz - p.z) / steps,
					0
				)
				task.wait(0.1)
			end
			continue
		end

		-- in reach: swing like the aura does
		setState(("KILLING %s (%.0f hp)"):format(entName(e), entHealth(e)))
		swingAt(e, id)
		humanPause()
		task.wait(swingGap())
		maybeEat()
		-- when the target dies the next sweep picks a fresh one on its own
	end
	if token == playToken then
		setState(cfg.autoPlay and "STOPPED" or "IDLE")
	end
end

local function startAura()
	auraToken += 1
	task.spawn(auraLoop, auraToken)
end

local function startPlay()
	playToken += 1
	task.spawn(playLoop, playToken)
end

----------------------------------------------------------------
-- Player/entity list (Players tab)
----------------------------------------------------------------
local function entityLines()
	local lines = {}
	for _, e in pairs(Views.list) do
		if not e.isLocal then
			local d = math.sqrt(dist2(e))
			local kind = isBot(e) and "BOT" or "PLAYER"
			local sx, sy, sz = srv(e)
			local safe = inSafe(sx, sy, sz) and " [spawn]" or ""
			local dead = e.alive and "" or " [dead]"
			lines[#lines + 1] = ("%s %s · %.0f hp · %.1f bl%s%s"):format(kind, entName(e), entHealth(e), d, safe, dead)
		end
	end
	table.sort(lines)
	return #lines > 0 and table.concat(lines, "\n") or "nobody around"
end

----------------------------------------------------------------
-- UI
----------------------------------------------------------------
local Window = EZ:CreateWindow({
	Title = "CraterLoop · Kill Aura",
	ToggleKey = Enum.KeyCode.RightShift,
	ToggleIcon = "swords",
})

local AuraTab = Window:AddTab("Aura", "swords")
local CombatTab = Window:AddTab("Combat", "heart-pulse")
local StatsTab = Window:AddTab("Stats", "activity")
local PlayersTab = Window:AddTab("Players", "users")

----------------------------------------------------------------
-- Aura tab
----------------------------------------------------------------
local main = AuraTab:AddLeftGroupbox("Kill Aura", "crosshair")
local move = AuraTab:AddRightGroupbox("Movement & Humanize", "move")

auraToggle = main:AddToggle("KillAura", {
	Text = "Kill Aura",
	Description = "Attacks the nearest acceptable enemy in reach, paced exactly at the server's 0.625s swing cooldown (every swing lands, none are wasted), re-evaluates nearest every swing, aims each hit at the torso, and drops targets that stop taking damage. Never moves you (Hop assist is separate).",
	Default = false,
	Callback = function(v)
		cfg.aura = v
		if v then
			startAura()
		else
			auraToken += 1
		end
	end,
	Tooltip = "The main toggle",
})

playToggle = main:AddToggle("AutoPlay", {
	Text = "Auto Play (farm)",
	Description = "The full farm: drops out of the spawn island with the game's own Play action, hops to the nearest arena bot (random drop-in angle), kills, re-targets, auto-eats when low and respawns when dead. Includes everything the aura does.",
	Default = false,
	Callback = function(v)
		cfg.autoPlay = v
		if v then
			startPlay()
			if not cfg.aura and auraToggle then
				auraToggle:Set(true) -- farming implies the aura
			end
		else
			playToken += 1
		end
	end,
	Tooltip = "Turn this on to farm kills hands-free",
})

main:AddDropdown("Targets", {
	Text = "Targets",
	Values = { "Bots only", "Bots + Players", "Players only" },
	Default = "Bots only",
	Callback = function(v)
		cfg.targets = v
	end,
	Tooltip = "Bots are the fake players (UserId 0). Real players optional.",
})

main:AddToggle("SkipSafe", {
	Text = "Skip spawn-island targets",
	Description = "Bots standing on the spawn island can't be hurt by your swings (attacks fired from or at the island get rejected). Skipping them stops the aura from tunnel-visioning an invulnerable bot.",
	Default = true,
	Callback = function(v)
		cfg.skipSafe = v
	end,
})

main:AddSlider("AuraRange", {
	Text = "Range",
	Min = 1,
	Max = 5,
	Increment = 0.1,
	Suffix = " bl",
	Default = 3.0,
	Callback = function(v)
		cfg.range = v
	end,
	Tooltip = "Attack reach in blocks — the server accepts ~3.1, going higher just wastes swings",
})

main:AddToggle("AutoAim", {
	Text = "Camera lock",
	Description = "Every frame, holds your view on the engaged target (server-truth position, torso aim) — the mouse can't drift you off it. This is what makes swings and knockback always land in the right direction.",
	Default = true,
	Callback = function(v)
		cfg.autoAim = v
	end,
})

main:AddToggle("AntiStuck", {
	Text = "Drop stuck targets",
	Description = "Drops any target that hasn't taken damage for 12s of swings and re-picks — no more tunnel-visioning.",
	Default = true,
	Callback = function(v)
		cfg.antiStuck = v
	end,
})

move:AddSlider("FightDist", {
	Text = "Fight distance",
	Min = 1,
	Max = 3.2,
	Increment = 0.1,
	Suffix = " bl",
	Default = 2.7,
	Callback = function(v)
		cfg.fightDist = v
	end,
	Tooltip = "Where combat hops put you, in blocks from the target. The edge of your reach (~3.1) means bots must walk INTO range to hit back — you swing from outside theirs as much as possible.",
})

move:AddToggle("FightBehind", {
	Text = "Hop in behind targets",
	Description = "Combat hops land opposite the bot's facing instead of a random side — it has to turn around before it can swing at you, and you get the first hit every engagement.",
	Default = true,
	Callback = function(v)
		cfg.behind = v
	end,
})

move:AddToggle("HopAssist", {
	Text = "Hop assist (aura only)",
	Description = "When your target walks out of reach, hop to it at the fight-distance ring (behind its facing by default). Auto Play always hops — this toggle is for pure aura users.",
	Default = false,
	Callback = function(v)
		cfg.hopAssist = v
	end,
})

move:AddSlider("HopRange", {
	Text = "Hop range",
	Min = 4,
	Max = 120,
	Increment = 1,
	Suffix = " bl",
	Default = 60,
	Callback = function(v)
		cfg.hopRange = v
	end,
	Tooltip = "Max single-hop distance (blocks). The arena is ~120 across; 60 means almost every engagement is ONE teleport. Longer trips get split into chunks.",
})

move:AddToggle("Strafe", {
	Text = "Strafe nudges",
	Description = "Tiny random position nudges between swings — reads like 1.8 side-stepping instead of standing still while clicking.",
	Default = true,
	Callback = function(v)
		cfg.strafe = v
	end,
})

move:AddToggle("Jitter", {
	Text = "Timing jitter",
	Description = "Randomizes every swing gap by +/-3% around the server cooldown so the pace is never machine-constant.",
	Default = true,
	Callback = function(v)
		cfg.jitter = v
	end,
})

move:AddToggle("MicroPause", {
	Text = "Micro pauses",
	Description = "Occasionally pauses 0.4-1.2s mid-fight — the human 'I miscounted my cooldown' beat.",
	Default = true,
	Callback = function(v)
		cfg.microPause = v
	end,
})

move:AddToggle("SkipTeammates", {
	Text = "Skip teammates",
	Description = "Never swings at anyone with the same Team attribute as you.",
	Default = true,
	Callback = function(v)
		cfg.skipTeammates = v
	end,
})

-- Activity console (full width, below the groupboxes)
local act = AuraTab:AddSection("Activity")
log = act:AddLog({ Text = "Activity", Height = 140 })

----------------------------------------------------------------
-- Combat tab (heal + death)
----------------------------------------------------------------
local heal = CombatTab:AddLeftGroupbox("Auto Eat", "apple")
local death = CombatTab:AddRightGroupbox("Death", "skull")

heal:AddToggle("AutoEat", {
	Text = "Auto eat",
	Description = "Heals when HP drops below the threshold using YOUR hotbar: golden head / AAA steak (instant use) first, then god apple / golden apple (1.8s hold). Restores your selected slot after.",
	Default = false,
	Callback = function(v)
		cfg.autoEat = v
	end,
})

heal:AddSlider("EatBelow", {
	Text = "Eat below",
	Min = 2,
	Max = 18,
	Increment = 1,
	Suffix = " hp",
	Default = 8,
	Callback = function(v)
		cfg.eatBelow = v
	end,
	Tooltip = "Golden head gives 2 absorption hearts + regen — eating at 8 keeps you out of one-shot range",
})

heal:AddLabel({
	Text = "Heal items: golden_head > aaa_steak > god_apple > golden_apple (from your hotbar)",
	Size = 1.0,
	DoesWrap = true,
})

death:AddToggle("AutoRespawn", {
	Text = "Auto respawn (aura-only users)",
	Description = "Aura users die manually — this counts deaths, waits the delay, then fires the game's own respawn action. Auto Play handles respawn itself.",
	Default = false,
	Callback = function(v)
		cfg.autoRespawn = v
	end,
})

death:AddSlider("RespawnDelay", {
	Text = "Respawn delay",
	Min = 0.5,
	Max = 5,
	Increment = 0.25,
	Suffix = "s",
	Default = 1.5,
	Callback = function(v)
		cfg.respawnDelay = v
	end,
})

----------------------------------------------------------------
-- Stats tab
----------------------------------------------------------------
local meStats = StatsTab:AddLeftGroupbox("You", "user")
local fightStats = StatsTab:AddRightGroupbox("Fight", "swords")

lblStatus = meStats:AddLabel({ Text = "Status: —", Size = 1.1 })
local lblHp = meStats:AddLabel({ Text = "HP: —", Size = 1.1 })
local lblGold = meStats:AddLabel({ Text = "Gold: —", Size = 1.1 })
local lblKills = meStats:AddLabel({ Text = "Kills: —", Size = 1.1 })
local lblGear = meStats:AddLabel({ Text = "Gear: —", Size = 1.1 })
local lblSession = meStats:AddLabel({ Text = "Session: —", Size = 1.1 })

local lblTarget = fightStats:AddLabel({ Text = "Swings: —", Size = 1.1 })
local lblKill = fightStats:AddLabel({ Text = "Last kill: —", Size = 1.1 })
local lblRate = fightStats:AddLabel({ Text = "Rate: —", Size = 1.1 })
local lblNear = fightStats:AddLabel({ Text = "Nearby: —", Size = 1.1 })
local lblPace = fightStats:AddLabel({ Text = "Pace: —", Size = 1.1 })
local barHp = fightStats:AddProgressBar("AuraHp", { Max = 20, Default = 20, Text = "My HP" })

----------------------------------------------------------------
-- Players tab
----------------------------------------------------------------
local pSection = PlayersTab:AddSection("Entities in this lobby")
local lblPlayers = pSection:AddLabel({ Text = "Loading…", Size = 1.0, DoesWrap = true })
pSection:AddButton({
	Text = "Refresh entities",
	Callback = function()
		lblPlayers:Set(entityLines())
	end,
})

----------------------------------------------------------------
-- Kill events: Evt broadcasts ("death", victimId, killerId, ...) for every
-- death in the lobby — when the killer is OUR entity id, that kill is ours
-- (exact credit, no attr-polling guesswork)
----------------------------------------------------------------
track(Net.get("Evt").OnClientEvent:Connect(function(kind, ...)
	if kind ~= "death" then
		return
	end
	local victim, killer = ...
	if killer == Views.localId then
		local e = type(victim) == "number" and Views.list[victim] or nil
		local name = e and entName(e) or ("entity " .. tostring(victim))
		stats.lastKill = name
		if log then
			log:Success(("killed %s — %d this session"):format(name, stats.kills + 1))
		end
	end
end))

----------------------------------------------------------------
-- Stats refresh loop
----------------------------------------------------------------
task.spawn(function()
	local tick = 0
	while Running do
		tick += 1
		local mine = Views.list[Views.localId]
		local hp = mine and entHealth(mine) or 0
		local kills = lp:GetAttribute("Kills") or 0
		local gold = lp:GetAttribute("Gold") or 0
		local gear = lp:GetAttribute("GearStep") or 0
		stats.kills = kills - stats.kills0
		stats.goldEarned = math.max(0, gold - stats.gold0)
		local now = os.clock()
		if now - stats.kpmWindow.t >= 30 then
			stats.rate = (kills - stats.kpmWindow.k0) / ((now - stats.kpmWindow.t) / 60)
			stats.kpmWindow.t = now
			stats.kpmWindow.k0 = kills
		end
		local bots, players = 0, 0
		local nearestD, nearestName
		for _, e in pairs(Views.list) do
			if wantTarget(e) then
				if isBot(e) then
					bots += 1
				else
					players += 1
				end
				local d = math.sqrt(dist2(e))
				if nearestD == nil or d < nearestD then
					nearestD, nearestName = d, entName(e)
				end
			end
		end
		stats.botsAlive = bots
		stats.playersAlive = players

		pcall(function()
			lblStatus:Set("Status: " .. stats.phase)
			lblHp:Set(("HP: %.1f / 20%s"):format(hp, alive() and "" or " (dead)"))
			lblGold:Set(("Gold: %.2f (+%.2f this session)"):format(gold, stats.goldEarned))
			lblKills:Set(("Kills: %d (+%d this session) · Deaths: %d"):format(kills, stats.kills, stats.deaths))
			lblGear:Set(("Gear step: %d / 260"):format(gear))
			lblSession:Set(("Session: %dm%02ds"):format((now - sessionStart) / 60, (now - sessionStart) % 60))
			lblTarget:Set(("Swings: %d sent · %d landed · last: %s"):format(stats.sent, stats.landed, stats.lastHit))
			lblKill:Set(("Last kill: %s"):format(stats.lastKill))
			lblRate:Set(("%.1f kills/min"):format(stats.rate))
			lblNear:Set(("In range: %d bots · %d players · nearest %s at %.1f bl"):format(bots, players, nearestName or "—", nearestD or 0))
			lblPace:Set(("Pace: %.2fs swing gap (server cooldown)"):format(SWING_CD))
			barHp:Set(math.floor(hp + 0.5))
		end)
		if tick % 8 == 0 then
			pcall(function() lblPlayers:Set(entityLines()) end)
		end
		task.wait(0.5)
	end
end)

----------------------------------------------------------------
-- Info hooks
----------------------------------------------------------------
getgenv().CRAURA = function()
	local mine = Views.list[Views.localId]
	local out = {}
	out.phase = stats.phase
	out.aura = cfg.aura
	out.autoPlay = cfg.autoPlay
	out.alive = alive()
	out.inSafe = inSafeNow()
	out.hp = mine and entHealth(mine) or 0
	out.gold = lp:GetAttribute("Gold")
	out.kills = lp:GetAttribute("Kills")
	out.killsThisSession = stats.kills
	out.deaths = stats.deaths
	out.swings = { sent = stats.sent, landed = stats.landed, lastHit = stats.lastHit }
	out.pace = ("%.2fs gap"):format(SWING_CD)
	out.rate = stats.rate
	out.nearby = { bots = stats.botsAlive, players = stats.playersAlive }
	out.eating = healState.eating
	out.sessionSecs = math.floor(os.clock() - sessionStart)
	return out
end

getgenv().CRAURATARGETS = function()
	local out = {}
	for id, e in pairs(Views.list) do
		if not e.isLocal then
			out[#out + 1] = {
				id = id,
				name = entName(e),
				bot = isBot(e),
				hp = entHealth(e),
				alive = e.alive,
				safe = inSafe(e.x, e.y, e.z),
				dist = math.sqrt(dist2(e)),
				pos = { x = e.x, y = e.y, z = e.z },
			}
		end
	end
	table.sort(out, function(a, b)
		return a.dist < b.dist
	end)
	return out
end

getgenv().CRAURASTART = function()
	if auraToggle then
		auraToggle:Set(true)
	end
	if playToggle then
		playToggle:Set(true)
	end
end

getgenv().CRAURASTOP = function()
	if auraToggle then
		auraToggle:Set(false)
	end
	if playToggle then
		playToggle:Set(false)
	end
end

----------------------------------------------------------------
-- Wire-up (order matters)
----------------------------------------------------------------
QuickBar:Bind(EZ, Window)
NotifHistory:Bind(EZ, Window)
QuickBar:Pin("KillAura", { Icon = "crosshair" })
QuickBar:Pin("AutoPlay", { Icon = "bot" })
QuickBar:Pin("AutoEat", { Icon = "apple" })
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
	auraToken += 1
	playToken += 1
	for _, conn in ipairs(Conns) do
		pcall(function()
			conn:Disconnect()
		end)
	end
	pcall(function() QuickBar:Destroy() end)
	pcall(function() NotifHistory:Destroy() end)
	pcall(function() Window:Destroy() end) -- close the UI too, so re-runs are clean
	getgenv().__CRAURA_EZ_LOADED = nil
	getgenv().__CRAURA_EZ_DESTROY = nil
	getgenv().CRAURA = nil
	getgenv().CRAURASTART = nil
	getgenv().CRAURASTOP = nil
	getgenv().CRAURATARGETS = nil
end
getgenv().__CRAURA_EZ_DESTROY = teardown
EZ:OnDestroy(teardown)

getgenv().__CRAURA_EZ_LOADED = true
local botsNow = 0
for _, e in pairs(Views.list) do
	if wantTarget(e) and isBot(e) then
		botsNow += 1
	end
end
log:Info(("loaded — %d fightable bots · you are %s · flip Kill Aura (and Auto Play to farm)"):format(
	botsNow,
	inSafeNow() and "ON THE SPAWN ISLAND (Auto Play will drop in)" or "in the arena"))
EZ:Notify({ Title = "CraterLoop · Kill Aura", Content = "RightShift toggles the menu. Kill Aura attacks, Auto Play farms (drops in from spawn itself).", Type = "info" })
