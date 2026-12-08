-- 1HPK // Rig Suite - hub module for the EZ-UI-Library loader
if game.GameId ~= 10769069172 then return end

--[[
	"+1 Heart Per Kill" (place 82331798712738) - executor: Potassium (sUNC)

	Main     server hop + rejoin (both refuse during the combat log)
	ESP      every tracked player - silhouette glow while the game draws them,
			 box glow otherwise on the Survival client - with wrap-around labels
			 (name, hearts, distance, held item, offhand, armor) and rare
			 ground-drop ESP
	Lock     aimlock that steers the game's own camera state (yaw/pitch) through
			 a CameraController.render hook - never writes Camera.CFrame
	Combat   impale combo: body lock, intercept lead, structure flare, auto stance/jab
	Farm     damage farm, elytra patrol (orbit + swoop state machine), auto trash,
			 auto totem, lobby-shop drop queue
	Misc     Fast Fly governor (sustained glide boost), safe rejoin

	Read top to bottom: helpers, camera hook, target pickers, stance/spear
	control, UI, ESP, inventory + shop automation, per-frame systems, governor,
	teardown. Yaw/pitch follow the game's own convention:
	yaw = atan2(-dx, dz), pitch = -asin(dy), positive pitch = looking down.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer

local repo = "https://raw.githubusercontent.com/Beastaive22/EZ-UI-Library/main/"

-- Clean up a previous run of this script
if getgenv and getgenv().RigESP_Unload then
	pcall(getgenv().RigESP_Unload)
end

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ItemDefs = require(Shared:WaitForChild("ItemDefs"))
-- CRITICAL: state positions are in BLOCK units (Minecraft-style), world studs = pos * BLOCK
local Config = require(Shared:WaitForChild("Config"))
local BLOCK = Config.BLOCK
local EntityInfo = require(Shared:WaitForChild("EntityInfo"))

-- The game has shipped two client engines, both live within one day:
--   arena     everything up to v1536: PlayerScripts.CameraController +
--             PlayerScripts.RigAnimator, one Rig_<uid> model per entity in the
--             workspace
--   survival  the v1533 "[EVENT]" build: the arena is a mode of the new
--             SurvivalClient - its modules live in ReplicatedStorage.ArenaClient
--             and players arrive as a stream in PlayerScripts.RemotePlayers
-- Pick the one this server runs. No unbounded wait: a third layout must fail
-- loudly instead of hanging the loader, which is what 1533 did to the old
-- WaitForChild("CameraController").
local PS = LocalPlayer:WaitForChild("PlayerScripts")
local ArenaClient = ReplicatedStorage:FindFirstChild("ArenaClient")
if ArenaClient and not PS:FindFirstChild("RemotePlayers") and not PS:FindFirstChild("CameraController") then
	PS:WaitForChild("RemotePlayers", 10) -- still replicating
end
local SURVIVAL = ArenaClient ~= nil and PS:FindFirstChild("RemotePlayers") ~= nil
	and ArenaClient:FindFirstChild("CameraController") ~= nil
if not SURVIVAL and not (PS:FindFirstChild("CameraController") and PS:FindFirstChild("RigAnimator")) then
	warn("[1HPK] client layout not recognised (arena: PlayerScripts.CameraController + RigAnimator; survival: ReplicatedStorage.ArenaClient + PlayerScripts.RemotePlayers) - module not loaded")
	return
end
local CameraController, RemotePlayers, RigAnimator
if SURVIVAL then
	CameraController = require(ArenaClient.CameraController)
	RemotePlayers = require(PS.RemotePlayers)
else
	CameraController = require(PS.CameraController)
	RigAnimator = require(PS.RigAnimator)
end
local BlockWorld = require(Shared:WaitForChild("BlockWorld"))
local BlockGrid = require(Shared:WaitForChild("BlockGrid"))
local ShopConfig = require(Shared:WaitForChild("ShopConfig")) -- drop prices/bundles for Auto Open Drops

-- everything the module waits for happens BEFORE the window is built
local Remotes = ReplicatedStorage:WaitForChild("Remotes", 15)
if not Remotes then
	warn("[1HPK] ReplicatedStorage.Remotes never appeared - module not loaded")
	return
end
local DROP_FOLDER = workspace:FindFirstChild("DroppedItems") or workspace:WaitForChild("DroppedItems", 5)

-- Config / State
local State = {
	ShowBots = true, -- most entities in this game are bots; hiding them hides everything
	ShowText = true,
	ShowArmor = true,
	ShowFov = true,
	FovRadius = 150,
	FovOnly = false, -- false = if nothing is inside the FOV ring, lock the nearest visible rig
	HideGameTags = true, -- hide the game's own name+hearts tag (it sat on top of our label)
	LockOnEnabled = true,
	LockActive = false,
	LockKey = Enum.KeyCode.Z, -- Q is the game's DROP key, R is its perspective key
	WaitingForKey = false,
	MaxTextDistance = 3000,
	LockSmoothness = 0.55,
	LockNames = true, -- names under the FOV circle: the locked target / who the lock would take
	Debug = false, -- prints lock decisions to the dev console (F9)
	ComboOn = true, -- impale combo: body lock + intercept lead + flare + auto stance/jab
	ComboLead = 1.0, -- intercept lead multiplier (0 = aim where the target is now)
	ComboStance = true, -- auto hold the impale stance (right-click) while diving
	ComboAutoJab = true, -- auto lunge-jab when the target enters spear reach
	ComboFlare = true, -- structure look-ahead + auto-flare before impact
	FarmOn = false, -- damage farm: auto lock -> swoop -> impale -> climb -> repeat
	FarmSpeed = 1.8, -- governor target while farming (Dive Speed slider)
	FarmClimb = 2.0, -- seconds of climb between kills when no target is available
	FarmDiveAlt = 10, -- blocks above the target required before diving
	PatrolOn = false, -- elytra patrol: orbit the arena perimeter, swoop on targets, never touch the floor
	PatrolAltitude = 14, -- cruise altitude above the ground plane (blocks; the wall tops out ~18)
	PatrolRadius = 47, -- half-side of the square patrol path (blocks; hugs the safe-zone wall at 44)
	PatrolSpeed = 1.4, -- cruise speed while orbiting and flying to targets (b/t)
	StrikeSpeed = 1.7, -- approach speed on a strike run (b/t): spear damage scales with it
	PatrolVision = false, -- debug overlay: ring path, trail, rays, target, thoughts panel
	ComboStormbreaker = false, -- OFF = aim-only with the Stormbreaker (keeps manual charge tech)
	AutoTrashOn = false, -- auto-drop selected trash items from the inventory
	AutoTotem = false, -- auto-equip totem_of_undying into the offhand
	DropInterval = 0.4, -- seconds between auto-trash stack drops (0.05 = near-instant)
	TrashItems = {}, -- selected item ids for auto trash (persisted)
	AutoDropsOn = false, -- auto open the lobby-shop drop queue (roll taps, open each chest)
	DropsOpenAt = "max", -- roll upgrade taps until the chest reaches this tier, then open ("base" = skip taps, "max" = roll every tap)
	DropsBuy = "Off", -- auto-buy this rarity when the queue is empty ("Off" = drain queue only)
	DropsBundle = 10, -- drops per auto-buy (1 / 3 / 10; the 10-pack is 20% off)
	DropsKeep = 0, -- auto-buy refuses purchases that would take the currency below this
	Minimized = false,
}

local function dbg(msg)
	if State.Debug then
		print("[RigESP] " .. msg)
	end
end

local VelGov = nil -- the Fast Fly governor table (built near the bottom; also getgenv().VelGov)
local UI = {} -- every EZ element handle, keyed by element id
local tornDown = false -- the window was destroyed: console APIs go quiet
local uiSyncing = false -- true while the script itself moves a handle: callbacks stay quiet

-- Move a toggle WITHOUT re-entering its callback. Toggle handles have no silent
-- Set (the second argument is ignored and the callback always fires), so every
-- programmatic toggle write goes through here; side-effecting callbacks return
-- early while uiSyncing is set.
local function setToggle(handle, v)
	if not handle then
		return
	end
	uiSyncing = true
	local ok, err = pcall(handle.Set, handle, v)
	uiSyncing = false
	if not ok then
		warn("[1HPK] toggle sync failed: " .. tostring(err))
	end
end

-- every change to the governor's on/off goes through here so the Fast Fly
-- toggle always shows the truth (double-Space, Space-cancel, farm, patrol)
local function govSetOn(v)
	if VelGov then
		VelGov.on = v
	end
	if UI.FastFly and UI.FastFly:Get() ~= v then
		setToggle(UI.FastFly, v)
	end
end

local function openAtLabel(v) -- "base" | tier | "max" -> the Open At dropdown's label
	if v == "base" then return "Base (fastest)" end
	if v == "max" then return "Max (all taps)" end
	return (tostring(v):gsub("^%l", string.upper))
end

local function openAtValue(label) -- Open At dropdown label -> "base" | tier | "max"
	local lv = tostring(label or "max"):lower()
	if lv:find("base", 1, true) then return "base" end
	if lv:find("max", 1, true) then return "max" end
	return lv
end

local function buyLabel(v) -- "common" -> "Common"; "Off"/nil -> "Off"
	if v == "Off" or not v then return "Off" end
	return (v:gsub("^%l", string.upper))
end

local OFFHAND_IDS = {
	shield = true,
	totem_of_undying = true,
}
local SKIP_ITEM_MODELS = {
	Armor = true,
	Crown = true,
}
local DUMMY_UID = -1

local PLAYER_COLOR = Color3.fromRGB(255, 70, 70)
local BOT_COLOR = Color3.fromRGB(80, 185, 255)
local DUMMY_COLOR = Color3.fromRGB(180, 100, 255)
local LOCK_COLOR = Color3.fromRGB(255, 220, 65)
local BOUNTY_COLOR = Color3.fromRGB(255, 200, 80)

local HALF_PI = 1.5707963267948966

local ActiveESP = {}
local Connections = {}
-- Hub-UI calls that originate in the per-frame loop go through here and run on
-- their own thread. On Potassium a frame thread that has written to instances
-- outside the UI (the Survival proxy boxes under the camera) loses its CoreGui
-- capability for the rest of that frame: "The current thread cannot access
-- 'Instance' (lacking capability Plugin)". Direct label/notify/toggle writes
-- from the frame would then throw, intermittently. The flusher only ever
-- touches the hub's own UI, so it keeps the access.
local uiQueue = {}

local function ui(fn, ...)
	local args, n = { ... }, select("#", ...)
	uiQueue[#uiQueue + 1] = function()
		fn(table.unpack(args, 1, n))
	end
end

local uiErrAt = 0

local function flushUI()
	if #uiQueue == 0 then
		return
	end
	local batch = uiQueue
	uiQueue = {}
	for _, call in ipairs(batch) do
		local ok, err = pcall(call)
		if not ok and os.clock() - uiErrAt > 2 then
			uiErrAt = os.clock()
			warn("[1HPK] hub UI call failed: " .. tostring(err))
		end
	end
end

table.insert(Connections, RunService.Heartbeat:Connect(flushUI))
-- one invisible proxy box per tracked player (uid -> Part named Player_<uid>),
-- plus the folder they live in; see "Target tracking"
local Targets = { byUid = {}, folder = nil }
local LockedRig = nil
local deadTicks = 0
local giveUpTicks = 0
local hiddenTags = setmetatable({}, { __mode = "k" }) -- nametags we disabled via Hide Game Tags (restored on unload)

-- Live game state, captured from the CameraController.render hook every frame
local hookState = {
	state = nil, -- MovementController state table (pos / yaw / pitch / dead / ...)
	alpha = 0,
	frames = 0, -- frames the module's own loop has run (getgenv().RigESP.HookState.frames)
	lastError = nil, -- "<subsystem>: <error> [thread <identity>]" from the most recent failed frame step
	loadIdentity = nil, -- thread identity while this module loaded
	frameIdentity = nil, -- thread identity its per-frame loop actually runs at
}
local hookInstalled = false -- this instance's wrapper is the game's current CameraController.render

-- Auto Farm autopilot state. Declared here because the camera hook reads AF.flying.
local AF = {
	flying = false, -- true while the autopilot owns the nose
	simTurn = 0.5, -- share of (nose * speed) blended into the velocity per game tick
	margin = 0.4, -- planning clearance around the body (blocks)
	planTicks = 9, -- soft-avoidance horizon (ticks)
	jabMin = 2.3, jabMax = 4.3, -- fire inside this ray distance; the game's own spear reach is 2..4.5
	jabGap = 0.35, -- seconds between jabs (hurt resistance is ~0.5s)
	laneHeight = 9, -- an attack lane starts this far above its target
	laneSlope = math.rad(35), -- and descends at this angle
	phase = "CRUISE", phaseAt = 0,
	laneYaw = 0, startAt = 0, climbFrom = 0, passAt = nil, -- strike bookkeeping
	target = nil, snapNow = nil, targetDist = 0, -- current target rig + its latest snapshot
	hpBefore = nil, jabs = 0, jabWanted = false, -- jab hit detection
	covered = {}, -- uid -> time until which the target counts as unreachable
	evadeUntil = 0, holdUntil = 0, brakeAt = 0, nextAcquire = 0, nextLane = 0,
	tagged = false, inside = false, -- combat tag / inside the safe zone
	clear = 0, toCorner = 0, arc = 0, arcTotal = 0, aimWorld = nil, -- debug feed
	box = { x0 = 0, y0 = 0, z0 = 0, x1 = 0, y1 = 0, z1 = 0 }, -- scratch for block queries
	recent = {}, -- last strikes, newest first
	stats = { swoops = 0, jabs = 0, hits = 0, misses = 0, aborts = 0, kills = 0, brakes = 0 },
}

-- helpers ------------------------------------------------------------------

local function shortestArcDelta(from, to)
	return (to - from + math.pi) % (2 * math.pi) - math.pi
end

-- on the Survival engine a target is the module's own proxy box (named
-- Player_<uid> like the game's models), so an anchor can be the box itself
local function rigAnchor(rig)
	return rig:FindFirstChild("Torso") or rig:FindFirstChild("Head")
		or (rig:IsA("BasePart") and rig) or rig:FindFirstChildWhichIsA("BasePart")
end

local function getUid(rig)
	return tonumber((rig.Name:match("^Rig_(%-?%d+)$"))) or tonumber((rig.Name:match("^Player_(%-?%d+)$")))
end

-- where to aim on a target: that part of the model in front of us (the arena
-- engine's rig, or the Survival engine's model while the game is drawing it),
-- otherwise the same spot on the proxy box (centre = feet + 0.9). nil = nothing
-- to aim at yet
local function aimPoint(rig, partName)
	local part = rig:FindFirstChild(partName)
	if not part then
		local data = ActiveESP[rig]
		part = data and data.ModelShown and data.Model and data.Model:FindFirstChild(partName) or nil
	end
	if part then
		return part.Position
	end
	if rig:IsA("BasePart") then
		return rig.Position + Vector3.new(0, (partName == "Torso" and 0.15 or 0.74) * BLOCK, 0)
	end
	local anchor = rigAnchor(rig) -- an arena rig that is still being built
	return anchor and anchor.Position or nil
end

local function getSource(uid)
	local p = Players:GetPlayerByUserId(uid)
	if p then
		return p
	end
	local bots = ReplicatedStorage:FindFirstChild("Bots")
	return bots and bots:FindFirstChild(tostring(uid)) or nil
end

local function itemDisplayName(id)
	if type(id) ~= "string" or id == "" then
		return nil
	end
	local d = ItemDefs.items[id]
	if d and type(d.name) == "string" then
		return d.name, d
	end
	return nil
end

local ARMOR_SLOT_PIECES = { "helmet", "chestplate", "leggings", "boots" }

-- csv slot entry: a full item id ("prismatic_elytra") or a bare material ("iron").
-- returns id (for the sprite), display name, material
local function armorSlotResolve(entry, slotIndex)
	if type(entry) ~= "string" or entry == "" then
		return nil
	end
	local def = ItemDefs.items[entry]
	if def and type(def.name) == "string" then
		return entry, def.name, def.material
	end
	local piece = ARMOR_SLOT_PIECES[slotIndex] or "helmet"
	local id = entry .. "_" .. piece -- "iron" -> "iron_helmet"
	def = ItemDefs.items[id]
	if def and type(def.name) == "string" then
		return id, def.name, def.material
	end
	return nil
end

local function escapeRich(s)
	return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

-- csv (helmet,chestplate,leggings,boots) -> array of {id, name} per live slot + a
-- change-key so icons only rebuild when the loadout actually changes
local function armorSlotsOf(csv)
	if type(csv) ~= "string" or csv == "" then
		return nil
	end
	local parts = string.split(csv, ",")
	local slots, key = nil, ""
	for i = 1, 4 do
		local id, name = armorSlotResolve(parts[i], i)
		if id then
			slots = slots or {}
			slots[i] = { id = id, name = name }
			key = key .. id .. ";"
		else
			key = key .. ";"
		end
	end
	if not slots then
		return nil
	end
	return slots, key
end

-- the armor csv of a target, from whichever stream tracks it
local function armorCsv(info)
	if SURVIVAL then
		local rec = RemotePlayers.all()[info.uid]
		return rec and rec.armKey or nil
	end
	local csv = info.src and info.src:GetAttribute("ArmorPieces")
	if not csv and info.uid == DUMMY_UID then
		csv = ReplicatedStorage:GetAttribute("DummyArmorPieces")
	end
	return csv
end

local function prettyId(id)
	local s = id:gsub("_", " ")
	s = s:gsub("^%l", string.upper)
	return s
end

-- arena engine: a rig carries its held item and offhand as item-id models
local function scanRigItems(rig)
	local mainId, offId
	for _, child in ipairs(rig:GetChildren()) do
		if child:IsA("Model") and not SKIP_ITEM_MODELS[child.Name] then
			local n = child.Name
			if OFFHAND_IDS[n] then
				offId = n
			else
				mainId = n
			end
		end
	end
	return mainId, offId
end

-- sprite icon rendering (ItemDefs runs -> Frames inside a container) -------------------

local iconRunsCache = {}

local function iconRuns(itemId)
	local cached = iconRunsCache[itemId]
	if cached then
		return cached
	end
	local d = type(itemId) == "string" and ItemDefs.items[itemId] or nil
	if not d or not d.sprite or not d.sprite.rows or not d.sprite.rows[1] then
		iconRunsCache[itemId] = false
		return false
	end
	local ok, runs = pcall(ItemDefs.runs, d.sprite)
	if not ok or type(runs) ~= "table" or #runs == 0 then
		iconRunsCache[itemId] = false
		return false
	end
	cached = { runs = runs, grid = #d.sprite.rows[1] }
	iconRunsCache[itemId] = cached
	return cached
end

local function buildIcon(container, itemId)
	container:ClearAllChildren()
	if not itemId then
		container.Visible = false
		return
	end
	local cached = iconRuns(itemId)
	if not cached then
		container.Visible = false
		return
	end
	container.Visible = true
	for _, r in ipairs(cached.runs) do
		local f = Instance.new("Frame")
		f.BorderSizePixel = 0
		f.BackgroundColor3 = r.color
		f.Position = UDim2.fromScale(r.x / cached.grid, r.y / cached.grid)
		f.Size = UDim2.fromScale(r.w / cached.grid, r.h / cached.grid)
		f.Parent = container
	end
end

-- sprites are square grids; force their containers square so they never stretch
local function squareify(container)
	local c = Instance.new("UIAspectRatioConstraint")
	c.AspectRatio = 1
	c.AspectType = Enum.AspectType.FitWithinMaxSize
	c.Parent = container
end

-- pixel heart art (same layout as the game's HUD hearts) ------------------------------

local HEART_ROWS = {
	".XXX.XXX.",
	"XRWWXRRRX",
	"XRWRRRRRX",
	"XRRRRRRDX",
	"XRRRRRDDX",
	".XRRRRDX.",
	"..XRRDX..",
	"...XDX...",
	"....X....",
}
local HEART_PAL = {
	X = Color3.fromRGB(42, 20, 22),
	R = Color3.fromRGB(233, 64, 87),
	W = Color3.fromRGB(255, 163, 177),
	D = Color3.fromRGB(139, 26, 26),
}

-- draw a rows/palette pixel grid into a container (greedy same-color runs)
local function buildPattern(container, rows, palette)
	container:ClearAllChildren()
	local grid = #rows[1]
	local lastColor, runX, runW
	for y, row in ipairs(rows) do
		lastColor, runX, runW = nil, 0, 0
		for x = 1, #row do
			local ch = row:sub(x, x)
			local color = palette[ch]
			if color ~= lastColor and lastColor then
				local f = Instance.new("Frame")
				f.BorderSizePixel = 0
				f.BackgroundColor3 = lastColor
				f.Position = UDim2.fromScale((runX - 1) / grid, (y - 1) / #rows)
				f.Size = UDim2.fromScale(runW / grid, 1 / #rows)
				f.Parent = container
				runW = 0
			end
			if color then
				if runW == 0 then
					runX = x
				end
				runW += 1
			end
			lastColor = color
		end
		if lastColor and runW > 0 then
			local f = Instance.new("Frame")
			f.BorderSizePixel = 0
			f.BackgroundColor3 = lastColor
			f.Position = UDim2.fromScale((runX - 1) / grid, (y - 1) / #rows)
			f.Size = UDim2.fromScale(runW / grid, 1 / #rows)
			f.Parent = container
		end
	end
end

-- classification (EntityInfo pattern) ---------------------------------------

local rigInfoCache = {}

local function rigInfo(rig)
	local info = rigInfoCache[rig]
	if info and info.name == rig.Name then
		return info
	end
	local uid = getUid(rig)
	info = { uid = uid }
	if uid then
		info.src = getSource(uid)
		info.isPlayer = Players:GetPlayerByUserId(uid) ~= nil
		info.isLocal = uid == LocalPlayer.UserId
	end
	info.name = rig.Name
	rigInfoCache[rig] = info
	return info
end

local function displayInfo(rig)
	local info = rigInfo(rig)
	local uid, src = info.uid, info.src
	local name, kind, hearts, bounty
	if info.isPlayer then
		kind = "PLAYER"
		name = src.Name
		hearts = src:GetAttribute("Hearts")
		bounty = src:GetAttribute("Bounty") == true
	else
		local botName = src and src:GetAttribute("BotName")
		local botDisplay = src and src:GetAttribute("BotDisplayName")
		kind = uid == DUMMY_UID and "DUMMY" or "BOT"
		name = (type(botDisplay) == "string" and botDisplay ~= "" and botDisplay) or botName
		bounty = src and src:GetAttribute("Bounty") == true or false
		if type(name) ~= "string" or name == "" then
			-- arena engine: the rig's own tag still carries the name
			local head = rig:FindFirstChild("Head")
			local nametag = head and head:FindFirstChild("Nametag")
			local label = nametag and nametag:FindFirstChild("NameLabel")
			name = label and label.Text or nil
		end
		if type(name) ~= "string" or name == "" then
			name = uid and EntityInfo.displayName(uid) or nil
		end
		if type(name) ~= "string" or name == "" then
			name = rig.Name
		end
	end
	return kind, name, hearts, bounty
end

-- latest snapshot of a remote entity (pos / prevPos / vel / dead / health, in
-- blocks); nil once it is gone. One name for both engines: RigAnimator on the
-- arena client, RemotePlayers on the Survival client.
local function snapOf(uid)
	if uid == nil then
		return nil
	end
	if SURVIVAL then
		return RemotePlayers.legacyState(uid)
	end
	local rem = RigAnimator.remotes[uid]
	return rem and rem.s or nil
end

local function isDead(rig)
	local s = snapOf(rigInfo(rig).uid)
	return s ~= nil and s.dead == true
end

-- Spear hit logger (passive, sends nothing): every landed spear / attack / smash
-- is recorded with the speeds that decide impale damage, so the real formula
-- (own speed or CLOSING speed) can be read off real fights.
-- getgenv().RigESP.Hits() returns the entries, newest last.
local hitLog = {}

-- blocks/tick from the server's own position snapshots (nil when there are none)
local function velocityOf(uid)
	if SURVIVAL then
		return nil
	end
	local rem = RigAnimator.remotes[uid]
	local snaps = rem and rem.snaps
	if type(snaps) ~= "table" or #snaps < 2 then
		return nil
	end
	local a, b = snaps[#snaps], snaps[1]
	local dt = a.t - b.t
	if dt <= 0.01 then
		return nil
	end
	return (a.pos - b.pos) / dt / 20
end

local function recordHit(kind, detail)
	local ok, err = pcall(function()
		local s = hookState.state
		if not s or not s.vel or not s.pos then
			return
		end
		-- the victim: the nearest live entity the look ray enters within reach
		-- (the game's own pickTarget shape)
		local eye = s.pos + Vector3.new(0, s.eyeHeight or 1.62, 0)
		local look = BlockWorld.lookVector(s.yaw, s.pitch)
		local pool = SURVIVAL and RemotePlayers.all() or RigAnimator.remotes
		local victim, vdist = nil, 6
		for uid, rec in pairs(pool) do
			local t = rec.s
			if t and t.pos and not t.dead then
				local hit = BlockWorld.rayBox(eye.X, eye.Y, eye.Z, look.X, look.Y, look.Z, BlockWorld.entityBox(t.pos, 0.325, 1.8), 6)
				if hit and hit < vdist then
					victim, vdist = uid, hit
				end
			end
		end
		local vvel = victim and velocityOf(victim) or nil
		local snap = victim and snapOf(victim) or nil
		local entry = {
			kind = kind,
			at = os.clock(),
			uid = victim,
			dist = victim and vdist or nil,
			ownSpeed = s.vel.Magnitude,
			targetSpeed = vvel and vvel.Magnitude or nil,
			closing = vvel and (s.vel - vvel).Magnitude or nil,
			hpBefore = snap and snap.health or nil,
			damage = nil,
			gliding = s.gliding == true,
			onGround = s.onGround == true,
			fall = s.fallDistance,
			detail = detail,
		}
		hitLog[#hitLog + 1] = entry
		if #hitLog > 80 then
			table.remove(hitLog, 1)
		end
		if victim and type(entry.hpBefore) == "number" then
			task.delay(0.3, function()
				local after = snapOf(victim)
				if after and type(after.health) == "number" then
					entry.damage = math.max(entry.hpBefore - after.health, 0)
				end
			end)
		end
	end)
	if not ok then
		warn("[1HPK] hit logger: " .. tostring(err))
	end
end

-- each event is optional: a renamed remote must never stop the module loading
local function listen(name, kind)
	local remote = Remotes:FindFirstChild(name)
	if remote then
		table.insert(Connections, remote.OnClientEvent:Connect(function(charge)
			recordHit(kind, charge)
		end))
	end
end
listen("SpearHit", "spear")
listen("HitConfirm", "attack")
listen("MaceSmash", "smash")

local function eyePosition()
	local s = hookState.state
	if s and s.pos and s.eyeHeight then
		local a = hookState.alpha or 0
		local pos = s.prevPos and s.prevPos:Lerp(s.pos, a) or s.pos
		-- state.pos is in BLOCK units; the game scales it to world studs (Config.BLOCK = 4)
		return (pos + Vector3.new(0, s.eyeHeight, 0)) * BLOCK
	end
	local cam = workspace.CurrentCamera
	return cam and cam.CFrame.Position
end

-- Aimlock: hook the game's camera pipeline ----------------------------------
-- The game rebuilds Camera.CFrame from state.yaw/pitch every frame, so writing
-- the camera directly is stomped. The lock steers those two values right before
-- the game's own render runs; camera, viewmodel arms and body follow along.

local flareUntil = 0 -- combo crash flare (set by the steering below + the patrol's obstacle guard)
local patrolFlareUntil = 0 -- patrol obstacle flare - works even with ComboFlare off

do
	-- restore a stale wrapper left by a killed previous run
	if CameraController.__RigESP_orig then
		CameraController.render = CameraController.__RigESP_orig
		CameraController.__RigESP_orig = nil
	end

	local comboAim = nil -- smoothed intercept point (world studs)
	local comboAimRig = nil -- the rig comboAim was smoothed for
	local lockErrorAt = 0

	-- steer state.yaw / state.pitch onto the locked rig
	local function steerLock(state)
		local comboGlide = State.ComboOn and state.gliding
		-- impale combo: BODY lock while gliding (torso, not head — keeps the dive
		-- shallow and fast; 2-4.5 spear reach makes head precision a speed tax)
		local aimPos = aimPoint(LockedRig, comboGlide and "Torso" or "Head")
		if not aimPos then
			return
		end
		local eye = eyePosition()
		local now = os.clock()
		-- cut people off: aim where the target WILL be (intercept lead)
		if comboGlide and State.ComboLead > 0 then
			local snap = snapOf(rigInfo(LockedRig).uid)
			if snap and snap.pos and snap.prevPos and state.vel and state.pos then
				local tvel = snap.pos - snap.prevPos
				if tvel.Magnitude > 0.001 then
					local mySpeed = math.max(state.vel.Magnitude, 0.05)
					local tPos = snap.pos + Vector3.new(0, 0.9, 0)
					local eyeBlock = state.pos + Vector3.new(0, state.eyeHeight or 1.62, 0)
					local closing = Vector3.new(tPos.X - eyeBlock.X, 0, tPos.Z - eyeBlock.Z).Magnitude
					local t = math.clamp(closing / mySpeed, 0, 40) * State.ComboLead
					local want = (tPos + tvel * t) * BLOCK
					-- ease toward the predicted point (snapshots update at 20Hz;
					-- aiming at them raw twitches the camera)
					comboAim = comboAim and comboAim:Lerp(want, 0.25) or want
					aimPos = comboAim
				end
			end
		end
		local dir = aimPos - eye
		if dir.Magnitude > 0.001 then
			dir = dir.Unit
			local targetYaw = math.atan2(-dir.X, dir.Z)
			local targetPitch = -math.asin(math.clamp(dir.Y, -1, 1))
			-- impale priority: SPEED first. Near the target = full commit (no flare);
			-- far from it = flare only for IMMINENT crashes (hit within ~0.2s of flight),
			-- never for terrain grazes further out. Momentum is the damage.
			-- The patrol's obstacle flare bypasses the ComboFlare toggle.
			if comboGlide and state.vel and state.vel.Magnitude > 0.3 and (State.ComboFlare or now < patrolFlareUntil) then
				local speed = state.vel.Magnitude
				local distToAim = (aimPos - eye).Magnitude / BLOCK
				local noFlare = math.max(8, speed * 6)
				if now < flareUntil or now < patrolFlareUntil then
					targetPitch = math.min(targetPitch, -0.45)
				elseif distToAim > noFlare then
					local eyeBlock = state.pos + Vector3.new(0, state.eyeHeight or 1.62, 0)
					local pathDir = aimPos - eye
					if pathDir.Magnitude > 0.001 then
						pathDir = pathDir.Unit
						local ahead = BlockWorld.raycast(BlockGrid.shared().world, eyeBlock, pathDir, math.min(speed * 20, distToAim - 0.5))
						if ahead and ahead <= speed * 4 then
							flareUntil = now + 0.25
							targetPitch = math.min(targetPitch, -0.35)
						end
					end
				end
			end
			if State.LockSmoothness >= 0.995 then
				state.yaw = targetYaw
				state.pitch = math.clamp(targetPitch, -HALF_PI, HALF_PI)
			else
				state.yaw += shortestArcDelta(state.yaw, targetYaw) * State.LockSmoothness
				state.pitch = math.clamp(state.pitch + (targetPitch - state.pitch) * State.LockSmoothness, -HALF_PI, HALF_PI)
			end
		end
	end

	local origRender = CameraController.render
	local function renderHook(state, alpha)
		hookState.state = state
		hookState.alpha = alpha or 0

		-- this runs INSIDE the game's RenderStep block: a steering error must
		-- never stop the game's own camera render, so it is isolated + rate-limited
		local locked = State.LockOnEnabled and State.LockActive and LockedRig and LockedRig.Parent
		-- while the Auto Farm autopilot flies it owns the nose: the manual lock steps aside
		if locked and not AF.flying and state and type(state.yaw) == "number"
			and not state.dead and not CameraController.menuOpen then
			if comboAimRig ~= LockedRig then
				comboAim, comboAimRig = nil, LockedRig -- new target: never swing in from the old one
			end
			local ok, err = pcall(steerLock, state)
			if not ok and os.clock() - lockErrorAt > 2 then
				lockErrorAt = os.clock()
				warn("[1HPK] aimlock steering error: " .. tostring(err))
			end
		elseif not locked or AF.flying then
			comboAim, comboAimRig = nil, nil
		end

		return origRender(state, alpha)
	end
	CameraController.render = renderHook
	CameraController.__RigESP_orig = origRender
	hookInstalled = true
end

-- FOV circle ----------------------------------------------------------------

local fovCircle = nil
if Drawing and Drawing.new then
	local ok, circle = pcall(function()
		local c = Drawing.new("Circle")
		c.Visible = State.ShowFov
		c.Radius = State.FovRadius
		c.Thickness = 1.5
		c.NumSides = 64
		c.Filled = false
		c.Color = Color3.fromRGB(255, 255, 255)
		c.Transparency = 0.65
		return c
	end)
	if ok then
		fovCircle = circle
	end
end

-- text lines under the FOV circle: the locked target (or who the lock would
-- take) and who else is inside the ring. Created on first use; Drawing may be
-- unavailable on some executors, then the lines simply do not exist.
local fovTexts = {}

local function fovText(i)
	local t = fovTexts[i]
	if t == nil and not fovTexts.none and Drawing and Drawing.new then
		local ok, made = pcall(function()
			local x = Drawing.new("Text")
			x.Center = true
			x.Size = 18
			x.Outline = true
			x.Transparency = 1
			x.Visible = false
			return x
		end)
		if ok then
			t = made
		else
			fovTexts.none = true
		end
		fovTexts[i] = t
	end
	return t
end

-- Target acquisition ---------------------------------------------------------

-- every lockable target that is on screen, nearest to the mouse first; the
-- table is reused each frame and holds the targets' ESP data tables
-- (data.Rig = the target, data.LockDist = pixels from the mouse)
local lockQ = {}

local function lockCandidates()
	local cam = workspace.CurrentCamera
	local n = 0
	if cam then
		local mouse = UserInputService:GetMouseLocation()
		for rig, data in pairs(ActiveESP) do
			local info = rigInfo(rig)
			-- bots off = only real players are lockable (dummy counts as a bot target)
			if rig.Parent and not info.isLocal and not isDead(rig) and (State.ShowBots or info.isPlayer) then
				local point = aimPoint(rig, "Head")
				local sp, onScreen = nil, nil
				if point then
					sp, onScreen = cam:WorldToViewportPoint(point)
				end
				if onScreen and sp.Z > 0 then
					data.LockDist = (Vector2.new(sp.X, sp.Y) - mouse).Magnitude
					n += 1
					lockQ[n] = data
				end
			end
		end
	end
	for i = #lockQ, n + 1, -1 do
		lockQ[i] = nil
	end
	table.sort(lockQ, function(a, b)
		return a.LockDist < b.LockDist
	end)
	return lockQ
end

-- what the lock key would take right now: the nearest target inside the FOV
-- ring, or (FOV Only off) the nearest one on screen
local function acquireTarget()
	local first = lockCandidates()[1]
	if not first then
		return nil
	end
	if first.LockDist > State.FovRadius and State.FovOnly then
		return nil
	end
	return first.Rig
end

-- does the 2D segment cross the closed safe-zone square (while combat-tagged
-- the zone is closed and its wall is solid)? Exact segment-vs-box test by slab
-- clipping; the margin keeps us off the wall itself.
local function slabClip(p, d, half, t0, t1)
	if math.abs(d) < 1e-6 then
		if math.abs(p) > half then
			return nil -- parallel to this pair of walls and outside them
		end
		return t0, t1
	end
	local ta = (-half - p) / d
	local tb = (half - p) / d
	if ta > tb then
		ta, tb = tb, ta
	end
	if ta > t0 then
		t0 = ta
	end
	if tb < t1 then
		t1 = tb
	end
	if t0 > t1 then
		return nil
	end
	return t0, t1
end

local function crossesSafeBox(x1, z1, x2, z2, margin)
	local half = (Config.LOBBY and Config.LOBBY.SAFE_HALF or 44) + (margin or 2)
	local t0, t1 = slabClip(x1, x2 - x1, half, 0, 1)
	if not t0 then
		return false
	end
	t0, t1 = slabClip(z1, z2 - z1, half, t0, t1)
	return t0 ~= nil
end

-- sweep params for the workspace ray (catches non-block obstacles like the
-- combat safe-zone wall, which is a Part and invisible to the block ray)
local sweepParams = RaycastParams.new()
sweepParams.FilterType = Enum.RaycastFilterType.Exclude

-- PATROL VISION lives in games/_1hpk-vision.luau as its own chunk; this file only
-- owns the loader + thin wrappers. The helper is fetched off the render thread
-- and a failed fetch is retried at most every 5s (never once per frame).
local vision = { mod = nil, loading = false, retryAt = 0 }

local function visionDestroy()
	if vision.mod then
		pcall(function()
			vision.mod.destroy()
		end)
	end
end

local function visionEnsure()
	local v = vision
	if v.mod then
		return true
	end
	if v.loading or os.clock() < v.retryAt then
		return false
	end
	v.loading = true
	v.retryAt = os.clock() + 5
	task.spawn(function()
		local ok, mod = pcall(function()
			return loadstring(game:HttpGet(repo .. "games/_1hpk-vision.luau"))()
		end)
		v.loading = false
		if ok and type(mod) == "table" and type(mod.render) == "function" and type(mod.destroy) == "function" then
			v.mod = mod
		else
			warn("[1HPK] vision module failed to load: " .. tostring(mod))
		end
	end)
	return false
end

-- the patrol's live brain-state, fed every frame and rendered by the vision chunk
local patrolDbg = {
	state = "OFF", note = "-", noteAt = 0,
	tgt = nil, tgtBot = false, tdist = 0,
	alt = 0, speed = 0, held = nil, stance = false,
	ringH = 0, arc = 0, arcTotal = 0,
	downHit = nil, fwdHit = nil, fwdDir = nil, aim = nil,
	kills = 0,
}

-- Stance + spear control (impale combo and patrol) -----------------------------
-- RIGHT-CLICK HOLD = impale stance (spear held out; contact at speed impales).
-- LEFT-CLICK = lunge jab (2-4.5 blocks). The combo drives the stance through the
-- game's own remotes; the patrol presses a REAL right-click instead and only
-- falls back to the remote path when VirtualInputManager is unavailable.

local stanceOn = false -- injected impale stance is held (UseStart sent)
local lastAutoJab = 0 -- shared lunge-jab cooldown (combo + patrol)

-- state that outlives a frame. Grouped into tables: the main chunk sits close to
-- Luau's 200-local register limit and every file-scope local costs one.
local farm = {
	climbUntil = 0, -- keep climbing until this os.clock() (between farm runs)
}
local P = {
	pauseUntil = 0, -- keep orbiting this long after a strike before reacquiring
	struckAt = nil, -- os.clock() when the current pass entered strike range
	swoopAt = nil, -- os.clock() when the current swoop started
	stuckAt = nil, -- os.clock() when we last were pressed at zero speed
	brokenWarned = false, -- one-shot notify when the elytra durability dies
	nextHop = 0, -- ground-escape jump throttle
	stanceHeld = false, -- the patrol is holding a REAL right-click
	vimBroken = false, -- VirtualInputManager unusable: fell back to the injected stance
	heldRestore = nil, -- heldSlot to put back after the strike
	swap = nil, -- { held = hotbar slot we swapped into, pack = backpack slot the spear came from }
	swapAt = 0, -- os.clock() of the last backpack swap request
	armAt = nil, -- os.clock() of the last heldSlot switch (UseStart waits for the server to catch up)
}

local function holdStance()
	if stanceOn then
		return
	end
	local s = hookState.state
	if not s or not s.heldSlot then
		return
	end
	s.useSlot = s.heldSlot
	stanceOn = true
	dbg("combo: impale stance ON (slot " .. tostring(s.heldSlot) .. ")")
	pcall(function()
		Remotes.UseStart:FireServer(s.heldSlot)
	end)
end

local function releaseStance(silent)
	if not stanceOn then
		return
	end
	stanceOn = false
	local s = hookState.state
	if s and s.useSlot and s.useSlot ~= 0 then
		local slot = s.useSlot
		s.useSlot = 0
		s.useTicks = 0
		s.charge = 0
		if not silent then
			dbg("combo: impale stance OFF")
		end
		pcall(function()
			Remotes.UseEnd:FireServer(slot, false)
		end)
	end
end

-- patrol stance via REAL right-click: the injected UseStart path can be
-- rejected by the server after a slot switch, so the patrol presses the actual
-- mouse button instead - the game's own use system runs natively (pose,
-- UseStart, charge). Falls back to the injected path if VIM is unavailable.
local function patrolVimStance(down)
	if P.stanceHeld == down then
		return
	end
	P.stanceHeld = down
	if P.vimBroken then
		if down then holdStance() else releaseStance(true) end
		return
	end
	local ok = pcall(function()
		local VIM = game:GetService("VirtualInputManager")
		local cam = workspace.CurrentCamera
		local v = cam and cam.ViewportSize
		local x, y = v and v.X / 2 or 500, v and v.Y / 2 or 500
		VIM:SendMouseButtonEvent(x, y, 1, down, game, false) -- button 1 = right
	end)
	if not ok then
		P.vimBroken = true
		if down then holdStance() else releaseStance(true) end
	end
end

-- patrol spear arming: the impale combo only engages when the HELD item is a
-- spear, so the swoop selects one automatically (hotbar first, else swap it up
-- from the backpack with the inventory's own move op) and restores your slot
-- after the strike. Idempotent - the patrol calls it every locked frame.
local function patrolArmSpear(s)
	if not s or not s.hotbar or not s.heldSlot then
		return
	end
	local heldDef = ItemDefs.items[s.hotbar[s.heldSlot] or ""]
	local heldUse = heldDef and heldDef.use
	if heldUse == "spear" or (heldUse == "stormbreaker" and State.ComboStormbreaker) then
		P.swap = nil
		return
	end
	for i = 1, 9 do
		local def = ItemDefs.items[s.hotbar[i] or ""]
		if def and def.use == "spear" then
			if P.heldRestore == nil then
				P.heldRestore = s.heldSlot
			end
			s.heldSlot = i
			P.armAt = os.clock()
			releaseStance(true) -- the stance re-holds once the server sees the slot
			dbg("patrol: armed spear (slot " .. i .. ")")
			return
		end
	end
	-- not on the hotbar: swap it up from the backpack (whole-stack swap, same op
	-- the auto-totem uses); give the inventory sync ~0.5s before retrying
	for i = 10, 36 do
		local def = ItemDefs.items[s.hotbar[i] or ""]
		if def and def.use == "spear" then
			if not P.swap and os.clock() - P.swapAt > 2 then
				P.swap = { held = s.heldSlot, pack = i }
				P.swapAt = os.clock()
				P.heldRestore = s.heldSlot
				local heldSlot, count = s.heldSlot, math.max(s.counts and s.counts[i] or 0, 1)
				pcall(function()
					Remotes.InventoryEdit:FireServer("move", i, heldSlot, count)
				end)
				dbg("patrol: swapping backpack spear (slot " .. i .. " -> " .. heldSlot .. ")")
			end
			return
		end
	end
end

local function patrolDisarmSpear(s)
	if not s then
		patrolVimStance(false)
		return
	end
	if P.swap and s.heldSlot == P.swap.held then
		-- put the displaced item back: the spear returns to its backpack slot
		pcall(function()
			Remotes.InventoryEdit:FireServer("move", P.swap.held, P.swap.pack, 1)
		end)
	end
	P.swap = nil
	if P.heldRestore and s.heldSlot then
		s.heldSlot = P.heldRestore
	end
	P.heldRestore = nil
	P.armAt = nil
	patrolVimStance(false)
	dbg("patrol: disarmed spear")
end

-- the patrol stopped mid-strike (toggled off, dead, broken elytra, unload):
-- never leave the right button held or the slot auto-armed
local function patrolStandDown(s)
	if s and (P.swap or P.heldRestore) then
		patrolDisarmSpear(s)
	else
		patrolVimStance(false)
	end
end

-- EZ UI ----------------------------------------------------------------------
local EZ = loadstring(game:HttpGet(repo .. "Library.lua"))()
local Icons = loadstring(game:HttpGet(repo .. "addons/Icons.lua"))()
local SaveManager = loadstring(game:HttpGet(repo .. "addons/SaveManager.lua"))()
local ThemeManager = loadstring(game:HttpGet(repo .. "addons/ThemeManager.lua"))()
local QuickBar = loadstring(game:HttpGet(repo .. "addons/QuickBar.lua"))()
local NotifHistory = loadstring(game:HttpGet(repo .. "addons/NotificationHistory.lua"))()

EZ:SetIcons(Icons)
SaveManager:Bind(EZ, "HeartPerKillConfigs")
ThemeManager:Bind(EZ, { File = "HeartPerKill_Theme.txt" })
ThemeManager:LoadSaved()
for name, tbl in EZ.Themes do ThemeManager:AddTheme(name, tbl) end

local Window = EZ:CreateWindow({ Title = "1HPK // Rig Suite", ToggleKey = Enum.KeyCode.RightShift, ToggleIcon = "zap" })
-- registered the moment the window exists, so whatever gets built from here on is
-- torn down when the window closes even if the module dies part-way
local fullTeardown = nil -- assigned at the bottom of the file
EZ:OnDestroy(function()
	if fullTeardown then
		fullTeardown()
	end
end)
QuickBar:Bind(EZ, Window)
NotifHistory:Bind(EZ, Window)

local mainTab = Window:AddTab("Main", "house")
local espTab = Window:AddTab("ESP", "eye")
local combatTab = Window:AddTab("Combat", "crosshair")
local farmTab = Window:AddTab("Farm", "wheat")
local miscTab = Window:AddTab("Misc", "settings")

local serverSec = mainTab:AddSection("Server")
local function leaveRefused(title, r)
	EZ:Notify({
		Title = title,
		Content = r.secondsLeft and ("Combat log - " .. r.secondsLeft .. "s left (leaving wipes loot)") or "No other server found - try again",
		Type = "warning",
	})
end
serverSec:AddButton({ Text = "Server Hop", Tooltip = "Joins one of the quietest other servers. Refused while you are in the combat log - leaving then wipes your loot", Callback = function()
	local r = getgenv().SafeRejoin and getgenv().SafeRejoin(false)
	if r and not r.ok then
		leaveRefused("Server Hop", r)
	end
end })
serverSec:AddButton({ Text = "Rejoin Server", Tooltip = "Rejoins this same server. Refused while you are in the combat log - leaving then wipes your loot", Callback = function()
	local r = getgenv().SafeRejoin and getgenv().SafeRejoin(true)
	if r and not r.ok then
		leaveRefused("Rejoin Server", r)
	end
end })

local espSec = espTab:AddSection("ESP")
UI.ShowBots = espSec:AddToggle("ShowBots", { Text = "Show Bots", Default = State.ShowBots, Callback = function(v) State.ShowBots = v end })
UI.OverheadText = espSec:AddToggle("OverheadText", { Text = "Overhead Text", Default = State.ShowText, Callback = function(v) State.ShowText = v end })
UI.ArmorIcons = espSec:AddToggle("ArmorIcons", { Text = "Armor Icons", Default = State.ShowArmor, Callback = function(v) State.ShowArmor = v end })
UI.FOVCircle = espSec:AddToggle("FOVCircle", { Text = "FOV Circle", Default = State.ShowFov, Callback = function(v) State.ShowFov = v end })
UI.FOVOnly = espSec:AddToggle("FOVOnly", { Text = "FOV Only", Default = State.FovOnly, Tooltip = "OFF = if nothing is in the ring, lock the nearest visible rig", Callback = function(v) State.FovOnly = v end })
UI.HideGameTags = espSec:AddToggle("HideGameTags", { Text = "Hide Game Tags", Default = State.HideGameTags, Callback = function(v)
	if uiSyncing then return end
	State.HideGameTags = v
	if not v then
		for tag in pairs(hiddenTags) do
			pcall(function() tag.Enabled = true end)
		end
		table.clear(hiddenTags)
	end
end })
UI.LabelDistance = espSec:AddSlider("LabelDistance", { Text = "Label Distance", Min = 25, Max = 3000, Increment = 25, Default = State.MaxTextDistance, Suffix = "m", Callback = function(v)
	State.MaxTextDistance = v
	for _, data in pairs(ActiveESP) do
		if data and data.Billboard then
			data.Billboard.MaxDistance = v
		end
	end
end })

local combatSec = combatTab:AddSection("Lock")
UI.LockStatus = combatSec:AddLabel("Lock: READY")
UI.LockOn = combatSec:AddToggle("LockOn", { Text = "Lock-On", Default = State.LockOnEnabled, Callback = function(v)
	if uiSyncing then return end
	State.LockOnEnabled = v
	if not v then
		State.LockActive = false
		LockedRig = nil
	end
end })
-- Toggle-mode keybind. Its own active state must track ours: when a press can't
-- lock (lock disabled, nothing to lock) it is snapped back, otherwise the next
-- press would only "unlock" nothing and locking would take two presses.
UI.LockKey = combatSec:AddKeybind("LockKey", { Text = "Lock Key", Mode = "Toggle", Default = State.LockKey, Callback = function(active)
	if not State.LockOnEnabled then
		if active then
			UI.LockKey:SetActive(false)
		end
		return
	end
	State.LockActive = active
	if active then
		LockedRig = acquireTarget()
		if not LockedRig then
			State.LockActive = false
			UI.LockKey:SetActive(false) -- re-fires this callback with false: nothing to unlock
			EZ:Notify({ Title = "Lock", Content = "No target", Type = "warning", Duration = 1.5 })
		end
	else
		LockedRig = nil
	end
end })
UI.LockFOV = combatSec:AddSlider("LockFOV", { Text = "Lock FOV", Min = 40, Max = 300, Default = State.FovRadius, Callback = function(v) State.FovRadius = v end })
UI.LockSmoothness = combatSec:AddSlider("LockSmoothness", { Text = "Smoothness", Min = 0.05, Max = 1, Increment = 0.01, Default = State.LockSmoothness, Callback = function(v) State.LockSmoothness = v end })
UI.LockNames = combatSec:AddToggle("LockNames", { Text = "Names Under FOV", Default = State.LockNames, Tooltip = "Under the FOV circle: who you are locked on (gold), or who the lock WOULD take, plus everyone else inside the ring", Callback = function(v) State.LockNames = v end })

local comboSec = combatTab:AddSection("Impale Combo")
UI.ComboOn = comboSec:AddToggle("ComboOn", { Text = "Impale Combo", Default = State.ComboOn, Tooltip = "Body lock + intercept lead + flare + auto stance/jab", Callback = function(v)
	if uiSyncing then return end
	State.ComboOn = v
	releaseStance(true)
end })
comboSec:AddToggle("ComboStance", { Text = "Auto Impale Stance", Default = State.ComboStance, Callback = function(v) State.ComboStance = v end })
comboSec:AddToggle("ComboStormbreaker", { Text = "Include Stormbreaker", Default = State.ComboStormbreaker, Tooltip = "OFF = aim-only with the Stormbreaker: body lock + lead + flare still steer the dive, but no auto stance/jab, so your manual charge tech stays intact", Callback = function(v) State.ComboStormbreaker = v end })
comboSec:AddToggle("ComboAutoJab", { Text = "Auto Lunge-Jab", Default = State.ComboAutoJab, Callback = function(v) State.ComboAutoJab = v end })
comboSec:AddToggle("ComboFlare", { Text = "Structure Flare", Default = State.ComboFlare, Callback = function(v) State.ComboFlare = v end })
comboSec:AddSlider("ComboLead", { Text = "Intercept Lead", Min = 0, Max = 1.5, Increment = 0.05, Default = State.ComboLead, Callback = function(v) State.ComboLead = v end })

-- Damage Farm and Elytra Patrol share the lock, so they exclude each other. The
-- other toggle is moved through setToggle (silent): its callback would otherwise
-- re-enter here and flip the governor back off.
local patrolHandle = nil -- forward-declared: the farm toggle below drives it
local farmSec = farmTab:AddSection("Damage Farm")
UI.FarmOn = farmSec:AddToggle("FarmOn", { Text = "Damage Farm", Default = State.FarmOn, Tooltip = "Auto lock -> swoop -> impale -> climb -> repeat", Callback = function(v)
	if uiSyncing then return end
	State.FarmOn = v
	if v then
		State.PatrolOn = false
		setToggle(patrolHandle, false)
	end
	govSetOn(v)
end })
UI.FarmSpeed = farmSec:AddSlider("FarmSpeed", { Text = "Dive Speed", Min = 0.8, Max = 2.2, Increment = 0.01, Default = State.FarmSpeed, Suffix = " b/t", Callback = function(v)
	State.FarmSpeed = v
	if VelGov then VelGov.target = v end
end })
UI.FarmDiveAlt = farmSec:AddSlider("FarmDiveAlt", { Text = "Dive Altitude", Min = 4, Max = 40, Increment = 1, Default = State.FarmDiveAlt, Suffix = " blocks", Callback = function(v) State.FarmDiveAlt = v end })
UI.FarmClimb = farmSec:AddSlider("FarmClimb", { Text = "Climb Time", Min = 0.5, Max = 6, Increment = 0.1, Default = State.FarmClimb, Suffix = "s", Callback = function(v) State.FarmClimb = v end })

local patrolSec = farmTab:AddSection("Auto Farm")
UI.PatrolOn = patrolSec:AddToggle("PatrolOn", { Text = "Auto Farm", Default = State.PatrolOn, Tooltip = "Rides the safe-zone wall, picks a clear attack lane for the nearest target, dives, jabs it in spear reach and climbs back out. Plans around structures, turns off walls and brakes before them instead of flying into them", Callback = function(v)
	if uiSyncing then return end
	State.PatrolOn = v
	if v then
		State.FarmOn = false
		setToggle(UI.FarmOn, false)
	else
		-- hand the nose back level: a frozen up-pitch turns into an uncontrolled
		-- rocket climb the moment the autopilot stops writing it
		local st = hookState.state
		if st and st.gliding and st.pitch then
			st.pitch = st.pitch * 0.25
		end
		patrolStandDown(st)
	end
	govSetOn(v)
end })
patrolHandle = UI.PatrolOn
UI.PatrolAltitude = patrolSec:AddSlider("PatrolAltitude", { Text = "Cruise Altitude", Min = 6, Max = 17, Increment = 1, Default = State.PatrolAltitude, Suffix = " blocks", Tooltip = "Height held while orbiting - the outer wall tops out around 18 blocks", Callback = function(v) State.PatrolAltitude = v end })
UI.PatrolRadius = patrolSec:AddSlider("PatrolRadius", { Text = "Ring Distance", Min = 46, Max = 116, Increment = 1, Default = State.PatrolRadius, Suffix = " blocks", Tooltip = "Half-side of the square flight path - 47 hugs the safe-zone wall (safe zone ends at 44, damage is blocked inside it), higher = wider loops toward the outer ring", Callback = function(v) State.PatrolRadius = v end })
UI.PatrolSpeed = patrolSec:AddSlider("PatrolSpeed", { Text = "Cruise Speed", Min = 0.6, Max = 2, Increment = 0.05, Default = State.PatrolSpeed, Suffix = " b/t", Tooltip = "Speed while orbiting and flying to a target; it slows by itself near walls and at ring corners", Callback = function(v) State.PatrolSpeed = v end })
UI.StrikeSpeed = patrolSec:AddSlider("StrikeSpeed", { Text = "Strike Speed", Min = 0.9, Max = 2.2, Increment = 0.05, Default = State.StrikeSpeed, Suffix = " b/t", Tooltip = "Speed on the final dive - spear damage scales with it, a slower run leaves more room to land the jab", Callback = function(v) State.StrikeSpeed = v end })
UI.PatrolVision = patrolSec:AddToggle("PatrolVision", { Text = "Auto Farm Vision (debug)", Default = State.PatrolVision, Tooltip = "Live overlay: the flight path, your flown trail, the obstacle rays, the target + strike ring, and the autopilot's phase with the result of every strike", Callback = function(v)
	State.PatrolVision = v
	if not v then
		visionDestroy()
	elseif not (Drawing and Drawing.new) then
		EZ:Notify({ Title = "Auto Farm Vision", Content = "Drawing is not available in this executor", Type = "error", Duration = 4 })
	end
end })

local invSec = farmTab:AddSection("Inventory")
UI.AutoTrash = invSec:AddToggle("AutoTrash", { Text = "Auto Trash", Default = State.AutoTrashOn, Tooltip = "Throws out every stack of the selected items as it appears (drops are refused in the lobby)", Callback = function(v) State.AutoTrashOn = v end })
invSec:AddSlider("DropInterval", { Text = "Drop Interval", Min = 0.05, Max = 1, Increment = 0.05, Default = State.DropInterval, Suffix = "s", Tooltip = "Seconds between trash drops - 0.05s empties ~20 stacks per second", Callback = function(v) State.DropInterval = v end })
local trashValues = {}
for id, def in pairs(ItemDefs.items) do
	if type(def.name) == "string" then
		trashValues[id] = def.name
	end
end
UI.TrashItems = invSec:AddDropdown("TrashItems", { Text = "Trash Items", Multi = true, Searchable = true, Values = trashValues, Default = {}, Callback = function(m)
	State.TrashItems = {}
	for id, on in pairs(m) do
		if on then State.TrashItems[id] = true end
	end
end })
UI.AutoTotem = invSec:AddToggle("AutoTotem", { Text = "Auto Totem", Default = State.AutoTotem, Tooltip = "Keeps a totem in the offhand: refills when it pops/empties, and swaps out anything else you put there (the displaced item returns to inventory)", Callback = function(v) State.AutoTotem = v end })

local dropsSec = farmTab:AddSection("Drops (Lobby Shop)")
UI.DropsStatus = dropsSec:AddLabel("Drops: off")
UI.AutoDrops = dropsSec:AddToggle("AutoDrops", { Text = "Auto Open Drops", Default = State.AutoDropsOn, Tooltip = "Drains the drop queue: rolls taps up to the 'Open At' rarity, then opens each chest. One action in flight, paced by the server's own ShopSync confirm", Callback = function(v) State.AutoDropsOn = v end })
UI.DropsOpenAt = dropsSec:AddDropdown("DropsOpenAt", { Text = "Open At", Values = { "Base (fastest)", "Uncommon", "Rare", "Epic", "Legendary", "Max (all taps)" }, Default = openAtLabel(State.DropsOpenAt or "max"), Tooltip = "Tap-roll the chest only while it is BELOW this rarity, then open it instantly. 'Rare' on uncommon drops = most of the upgrade value at ~20% less time; 'Base' = skip all rolls; 'Max' = roll every tap", Callback = function(v)
	State.DropsOpenAt = openAtValue(v)
end })
UI.DropsBuy = dropsSec:AddDropdown("DropsBuy", { Text = "Auto-Buy Rarity", Values = { "Off", "Common", "Uncommon", "Rare", "Epic", "Legendary", "Ultra" }, Default = buyLabel(State.DropsBuy), Tooltip = "Buy drops when the queue runs dry - common/uncommon cost coins, rare and above cost gems", Callback = function(v)
	State.DropsBuy = (v == "Off" or not v) and "Off" or v:lower()
end })
UI.DropsBundle = dropsSec:AddDropdown("DropsBundle", { Text = "Buy Bundle", Values = { "1", "3", "10" }, Default = tostring(State.DropsBundle or 10), Tooltip = "Drops per auto-buy - the 10-pack is 20% off", Callback = function(v) State.DropsBundle = tonumber(v) or 10 end })
UI.DropsKeep = dropsSec:AddSlider("DropsKeep", { Text = "Keep Balance", Min = 0, Max = 50000, Increment = 250, Default = State.DropsKeep or 0, Suffix = " (spent currency)", Tooltip = "Auto-buy refuses a purchase that would take coins/gems below this", Callback = function(v) State.DropsKeep = v end })

local govSec = miscTab:AddSection("Fast Fly (Governor)")
govSec:AddLabel("Boost: double-Space arms it, Space cancels the glide and pauses it")
UI.FastFly = govSec:AddToggle("FastFly", { Text = "Fast Fly", Default = true, Tooltip = "Sustained firework-boost physics while gliding - no fireworks used", Callback = function(v)
	if uiSyncing then return end
	if not VelGov then return end
	VelGov.on = v
	EZ:Notify({ Title = "Fast Fly", Content = v and ("armed - target " .. string.format("%.2f", VelGov.target) .. " b/t") or "paused", Type = v and "success" or "info", Duration = 2 })
end })
UI.GovTarget = govSec:AddSlider("GovTarget", { Text = "Governor Target", Min = 0.8, Max = 2.2, Increment = 0.01, Default = 1.6, Suffix = " b/t", Callback = function(v)
	if VelGov then VelGov.target = v end
end })
UI.GovStats = govSec:AddLabel("Speed: - b/t")

local safetySec = miscTab:AddSection("Safety")
safetySec:AddButton({ Text = "Safe Rejoin (blocks during combat log)", Callback = function()
	local r = getgenv().SafeRejoin and getgenv().SafeRejoin(true)
	if r and not r.ok then
		leaveRefused("SafeRejoin", r)
	end
end })

-- State -> UI. Programmatic only: nothing in here may re-trigger a callback
-- (every toggle goes through setToggle).
local SYNC = { -- element id -> the State field it mirrors
	ShowBots = "ShowBots", OverheadText = "ShowText", ArmorIcons = "ShowArmor", FOVCircle = "ShowFov",
	FOVOnly = "FovOnly", HideGameTags = "HideGameTags", LabelDistance = "MaxTextDistance", LockOn = "LockOnEnabled",
	LockNames = "LockNames",
	FarmOn = "FarmOn", PatrolOn = "PatrolOn", AutoTrash = "AutoTrashOn", AutoTotem = "AutoTotem", AutoDrops = "AutoDropsOn",
}
local function refreshUI()
	for id, key in pairs(SYNC) do
		setToggle(UI[id], State[key])
	end
	UI.DropsOpenAt:Set(openAtLabel(State.DropsOpenAt or "max"), true)
	UI.DropsBuy:Set(buyLabel(State.DropsBuy), true)
	UI.DropsBundle:Set(tostring(State.DropsBundle or 10), true)
	UI.DropsKeep:Set(State.DropsKeep or 0, true)
	local status = (not State.LockOnEnabled and "DISABLED" or (State.LockActive and "LOCKED" or "READY")) .. (State.ComboOn and " [IMP]" or "")
	UI.LockStatus:SetText("Lock: " .. status)
end

QuickBar:Pin("FarmOn", { Icon = "wheat" })
QuickBar:Pin("PatrolOn", { Icon = "radar" })
QuickBar:Pin("ComboOn", { Icon = "crosshair" })

-- Configs/Theme live in AutoSettings' built-in Settings tab (managers are bound
-- before CreateWindow, so it self-attaches)

-- ESP creation ----------------------------------------------------------------

local function stripOldESP(rig)
	local oldGlow = rig:FindFirstChild("RigESP_Glow")
	if oldGlow then
		oldGlow:Destroy()
	end
	local oldInfo = rig:FindFirstChild("RigESP_Info")
	if oldInfo then
		oldInfo:Destroy()
	end
end

local espBuilding = {} -- rigs whose ESP is waiting for their first anchored part
local function createESP(rig)
	if ActiveESP[rig] or espBuilding[rig] then
		return
	end

	stripOldESP(rig)

	local anchor = rigAnchor(rig)
	if not anchor then
		-- reserve the rig: the seed loop and ChildAdded can both land here, and
		-- two builders would leave one set of instances orphaned on the rig
		espBuilding[rig] = true
		task.wait(0.2)
		espBuilding[rig] = nil
		anchor = rigAnchor(rig)
		if not anchor or not rig.Parent or ActiveESP[rig] then
			return
		end
	end

	local highlight = Instance.new("Highlight")
	highlight.Name = "RigESP_Glow"
	highlight.FillColor = BOT_COLOR
	highlight.OutlineColor = Color3.fromRGB(255, 255, 255)
	highlight.FillTransparency = 0.72
	highlight.OutlineTransparency = 0.05
	highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	highlight.Adornee = rig
	highlight.Parent = rig

	local billboard = Instance.new("BillboardGui")
	billboard.Name = "RigESP_Info"
	billboard.Size = UDim2.new(0, 200, 0, 120) -- re-scaled every frame from distance
	-- the Survival proxy's centre is 0.9 blocks above the feet: 3.15 studs puts the
	-- label where the arena rig's torso anchor does (torso centre 1.05 + 2.55)
	billboard.StudsOffset = Vector3.new(0, SURVIVAL and 3.15 or 2.55, 0)
	billboard.AlwaysOnTop = true
	billboard.MaxDistance = State.MaxTextDistance
	billboard.Adornee = anchor
	billboard.Parent = rig

	-- NO card background: elements wrap around the rig (text above head, icons flanking)

	-- name, centered above the head
	local nameLabel = Instance.new("TextLabel")
	nameLabel.Name = "NameLabel"
	nameLabel.Text = ""
	nameLabel.Position = UDim2.fromScale(0.22, 0)
	nameLabel.Size = UDim2.fromScale(0.56, 0.15)
	nameLabel.BackgroundTransparency = 1
	nameLabel.RichText = true
	nameLabel.TextColor3 = Color3.fromRGB(244, 246, 250)
	nameLabel.TextStrokeTransparency = 0.3
	nameLabel.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
	nameLabel.Font = Enum.Font.GothamBold
	nameLabel.TextScaled = true
	nameLabel.TextXAlignment = Enum.TextXAlignment.Center
	nameLabel.Parent = billboard
	local nameCon = Instance.new("UITextSizeConstraint")
	nameCon.MaxTextSize = 14
	nameCon.Parent = nameLabel

	local distLabel = Instance.new("TextLabel")
	distLabel.Name = "DistLabel"
	distLabel.Text = ""
	distLabel.Position = UDim2.fromScale(0.22, 0.15)
	distLabel.Size = UDim2.fromScale(0.56, 0.11)
	distLabel.BackgroundTransparency = 1
	distLabel.TextColor3 = Color3.fromRGB(123, 227, 160)
	distLabel.TextStrokeTransparency = 0.35
	distLabel.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
	distLabel.Font = Enum.Font.GothamBold
	distLabel.TextScaled = true
	distLabel.TextXAlignment = Enum.TextXAlignment.Center
	distLabel.Parent = billboard
	local distCon = Instance.new("UITextSizeConstraint")
	distCon.MaxTextSize = 9
	distCon.Parent = distLabel

	local itemLabel = Instance.new("TextLabel")
	itemLabel.Name = "ItemLabel"
	itemLabel.Text = ""
	itemLabel.Position = UDim2.fromScale(0.22, 0.26)
	itemLabel.Size = UDim2.fromScale(0.56, 0.12)
	itemLabel.BackgroundTransparency = 1
	itemLabel.TextColor3 = Color3.fromRGB(206, 214, 230)
	itemLabel.TextStrokeTransparency = 0.35
	itemLabel.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
	itemLabel.Font = Enum.Font.GothamMedium
	itemLabel.TextScaled = true
	itemLabel.TextXAlignment = Enum.TextXAlignment.Center
	itemLabel.Parent = billboard
	local itemCon = Instance.new("UITextSizeConstraint")
	itemCon.MaxTextSize = 8
	itemCon.Parent = itemLabel

	-- LEFT flank (hugging the rig): heart + count, held item, offhand
	local heartIcon = Instance.new("Frame")
	heartIcon.Name = "HeartIcon"
	heartIcon.Position = UDim2.fromScale(0.045, 0.045)
	heartIcon.Size = UDim2.fromScale(0.075, 0.13)
	heartIcon.BackgroundTransparency = 1
	heartIcon.Parent = billboard
	buildPattern(heartIcon, HEART_ROWS, HEART_PAL)
	squareify(heartIcon)

	local heartsText = Instance.new("TextLabel")
	heartsText.Name = "HeartsText"
	heartsText.Text = ""
	heartsText.Position = UDim2.fromScale(0.13, 0.045)
	heartsText.Size = UDim2.fromScale(0.11, 0.13)
	heartsText.BackgroundTransparency = 1
	heartsText.TextColor3 = Color3.fromRGB(255, 122, 134)
	heartsText.TextStrokeTransparency = 0.35
	heartsText.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
	heartsText.Font = Enum.Font.GothamBold
	heartsText.TextScaled = true
	heartsText.TextXAlignment = Enum.TextXAlignment.Left
	heartsText.Parent = billboard
	local heartsCon = Instance.new("UITextSizeConstraint")
	heartsCon.MaxTextSize = 11
	heartsCon.Parent = heartsText

	-- subtle dark backing panels so the sprites pop on any scene
	local mainSlot = Instance.new("Frame")
	mainSlot.Name = "MainSlot"
	mainSlot.Position = UDim2.fromScale(0.045, 0.27)
	mainSlot.Size = UDim2.fromScale(0.155, 0.3)
	mainSlot.BackgroundColor3 = Color3.fromRGB(8, 10, 14)
	mainSlot.BackgroundTransparency = 0.5
	mainSlot.BorderSizePixel = 0
	mainSlot.Visible = false
	mainSlot.Parent = billboard
	local mainSlotCorner = Instance.new("UICorner")
	mainSlotCorner.CornerRadius = UDim.new(0.18, 0)
	mainSlotCorner.Parent = mainSlot
	squareify(mainSlot)

	local iconMain = Instance.new("Frame")
	iconMain.Name = "IconMain"
	iconMain.Position = UDim2.fromScale(0.03, 0.03)
	iconMain.Size = UDim2.fromScale(0.94, 0.94)
	iconMain.BackgroundTransparency = 1
	iconMain.Parent = mainSlot

	local offSlot = Instance.new("Frame")
	offSlot.Name = "OffSlot"
	offSlot.Position = UDim2.fromScale(0.07, 0.62)
	offSlot.Size = UDim2.fromScale(0.11, 0.22)
	offSlot.BackgroundColor3 = Color3.fromRGB(8, 10, 14)
	offSlot.BackgroundTransparency = 0.5
	offSlot.BorderSizePixel = 0
	offSlot.Visible = false
	offSlot.Parent = billboard
	local offSlotCorner = Instance.new("UICorner")
	offSlotCorner.CornerRadius = UDim.new(0.18, 0)
	offSlotCorner.Parent = offSlot
	squareify(offSlot)

	local iconOff = Instance.new("Frame")
	iconOff.Name = "IconOff"
	iconOff.Position = UDim2.fromScale(0.03, 0.03)
	iconOff.Size = UDim2.fromScale(0.94, 0.94)
	iconOff.BackgroundTransparency = 1
	iconOff.Parent = offSlot

	-- RIGHT flank (hugging the rig): armor stacked vertically, helmet -> boots
	local armorSlots = {}
	for i = 1, 4 do
		local c = Instance.new("Frame")
		c.Name = "Armor" .. i
		c.Position = UDim2.fromScale(0.845, 0.1 + (i - 1) * 0.225)
		c.Size = UDim2.fromScale(0.105, 0.155)
		c.BackgroundTransparency = 1
		c.Visible = false
		c.Parent = billboard
		armorSlots[i] = c
	end
	for i = 1, 4 do
		squareify(armorSlots[i])
	end

	ActiveESP[rig] = {
		Rig = rig,
		Highlight = highlight,
		Billboard = billboard,
		HeartIcon = heartIcon,
		HeartsText = heartsText,
		MainSlot = mainSlot,
		IconMain = iconMain,
		OffSlot = offSlot,
		IconOff = iconOff,
		LastMain = nil,
		LastOff = nil,
		NameLabel = nameLabel,
		DistLabel = distLabel,
		ItemLabel = itemLabel,
		ArmorSlots = armorSlots,
		ArmorKey = nil,
		Model = nil, -- the game's own Player_<uid> model, while it is in the workspace
		ModelShown = false,
	}
end

local function removeESP(rig)
	local data = ActiveESP[rig]
	if data then
		if data.Highlight then
			data.Highlight:Destroy()
		end
		if data.Billboard then
			data.Billboard:Destroy()
		end
		ActiveESP[rig] = nil
	end
	rigInfoCache[rig] = nil
	if LockedRig == rig then
		-- keep the lock active; maintenance will hunt a replacement target
		dbg("locked rig removed from workspace")
		LockedRig = nil
	end
end

-- Rare ground drops (stormbreaker / prismatic items) ----------------------------

local ActiveDrops = {}

local function isRareDropId(id)
	if id == "stormbreaker" or id == "prismatic_elytra" then
		return true
	end
	local d = type(id) == "string" and ItemDefs.items[id] or nil
	return d ~= nil and d.material == "prismatic"
end

local function dropRarity(id)
	return id == "stormbreaker" and "storm" or "prismatic"
end

local function createDropESP(drop)
	if ActiveDrops[drop] or not drop.Parent then
		return
	end
	local id = drop.Name
	local rarity = dropRarity(id)

	local highlight = Instance.new("Highlight")
	highlight.Name = "RigESP_DropGlow"
	highlight.FillColor = rarity == "storm" and Color3.fromRGB(255, 190, 60) or Color3.fromRGB(150, 240, 255)
	highlight.OutlineColor = rarity == "storm" and Color3.fromRGB(255, 240, 180) or Color3.fromRGB(255, 130, 240)
	highlight.FillTransparency = rarity == "storm" and 0.15 or 0.3
	highlight.OutlineTransparency = 0.05
	highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	highlight.Enabled = false
	highlight.Adornee = drop
	highlight.Parent = drop

	local billboard = Instance.new("BillboardGui")
	billboard.Name = "RigESP_DropInfo"
	billboard.Size = UDim2.new(0, 104, 0, 30) -- re-scaled every frame from distance
	billboard.StudsOffset = Vector3.new(0, 1.5, 0)
	billboard.AlwaysOnTop = true
	billboard.MaxDistance = 400
	billboard.Enabled = false
	billboard.Adornee = drop
	billboard.Parent = drop

	local chip = Instance.new("Frame")
	chip.Name = "Chip"
	chip.Size = UDim2.new(1, 0, 1, 0)
	chip.BackgroundColor3 = Color3.fromRGB(8, 10, 14)
	chip.BackgroundTransparency = 0.32
	chip.BorderSizePixel = 0
	chip.Parent = billboard

	local chipCorner = Instance.new("UICorner")
	chipCorner.CornerRadius = UDim.new(0.22, 0)
	chipCorner.Parent = chip

	local chipStroke = Instance.new("UIStroke")
	chipStroke.Color = rarity == "storm" and Color3.fromRGB(255, 214, 110) or Color3.fromRGB(170, 120, 240)
	chipStroke.Transparency = 0.2
	chipStroke.Thickness = 1
	chipStroke.Parent = chip

	local icon = Instance.new("Frame")
	icon.Name = "Icon"
	icon.Position = UDim2.fromScale(0.05, 0.1)
	icon.Size = UDim2.fromScale(0.24, 0.8)
	icon.BackgroundTransparency = 1
	icon.Parent = chip
	buildIcon(icon, id)
	squareify(icon)

	local label = Instance.new("TextLabel")
	label.Name = "Label"
	label.Position = UDim2.fromScale(0.33, 0.08)
	label.Size = UDim2.fromScale(0.63, 0.84)
	label.BackgroundTransparency = 1
	label.Text = itemDisplayName(id) or prettyId(id)
	label.TextColor3 = rarity == "storm" and Color3.fromRGB(255, 214, 110) or Color3.fromRGB(150, 240, 255)
	label.Font = Enum.Font.GothamBold
	label.TextScaled = true
	label.TextXAlignment = Enum.TextXAlignment.Left
	label.Parent = chip
	local labelCon = Instance.new("UITextSizeConstraint")
	labelCon.MaxTextSize = 11
	labelCon.Parent = label

	ActiveDrops[drop] = { Rarity = rarity }
end

local function removeDropESP(drop)
	ActiveDrops[drop] = nil
	if drop then
		local glow = drop:FindFirstChild("RigESP_DropGlow")
		if glow then
			glow:Destroy()
		end
		local info = drop:FindFirstChild("RigESP_DropInfo")
		if info then
			info:Destroy()
		end
	end
end

if DROP_FOLDER then
	for _, d in ipairs(DROP_FOLDER:GetChildren()) do
		if isRareDropId(d.Name) then
			createDropESP(d)
		end
	end
	table.insert(Connections, DROP_FOLDER.ChildAdded:Connect(function(d)
		if isRareDropId(d.Name) then
			task.defer(createDropESP, d)
		end
	end))
	table.insert(Connections, DROP_FOLDER.ChildRemoved:Connect(function(d)
		if ActiveDrops[d] then
			removeDropESP(d)
		end
	end))
end

-- Unload -----------------------------------------------------------------------

local function unloadAll()
	State.LockActive = false
	releaseStance(true)
	patrolStandDown(hookState.state)
	State.FarmOn = false
	State.PatrolOn = false
	visionDestroy()
	LockedRig = nil

	-- restore the game's camera function, only while OUR wrapper is the installed
	-- one. A reload runs this twice: once from the new instance's start, again
	-- when the library's teardown token fires - and that second pass used to
	-- strip the hook the new instance had already installed, leaving every
	-- reload with a working ESP and a dead lock + governor.
	if hookInstalled then
		hookInstalled = false
		if CameraController.__RigESP_orig then
			CameraController.render = CameraController.__RigESP_orig
			CameraController.__RigESP_orig = nil
		end
	end

	for _, conn in ipairs(Connections) do
		conn:Disconnect()
	end
	table.clear(Connections)

	for rig in pairs(ActiveESP) do
		removeESP(rig)
	end
	table.clear(ActiveESP)
	table.clear(rigInfoCache)
	if Targets.folder then
		Targets.folder:Destroy() -- takes every proxy box with it
		Targets.folder = nil
	end
	table.clear(Targets.byUid)

	for drop in pairs(ActiveDrops) do
		removeDropESP(drop)
	end
	table.clear(ActiveDrops)

	for tag in pairs(hiddenTags) do
		pcall(function()
			tag.Enabled = true
		end)
	end
	table.clear(hiddenTags)

	if fovCircle then
		pcall(function()
			fovCircle:Remove()
		end)
		fovCircle = nil
	end
	for _, t in pairs(fovTexts) do
		if type(t) == "table" then
			pcall(function()
				t:Remove()
			end)
		end
	end
	table.clear(fovTexts)

	hookState.state = nil
	getgenv().RigESP_Unload = nil
	getgenv().RigESP = nil
end

getgenv().RigESP_Unload = unloadAll

-- Target tracking (Survival engine) ----------------------------------------------
-- The Survival client streams nearby players through PlayerScripts.RemotePlayers:
-- uid -> { s = movement state, held, armKey, shown, entity.model }. It only
-- parents a model into the workspace while that player is visible (within 72
-- blocks, in view), so every tracked uid gets an invisible proxy box here and
-- the ESP and the lock read the streamed position whether or not the game draws
-- the player. The boxes live under workspace.CurrentCamera (see proxyFolder).
-- (The arena engine needs none of this: its Rig_<uid> models are always there.)

local function proxyFolder()
	local f = Targets.folder
	if f and f.Parent then
		return f
	end
	f = Instance.new("Folder")
	f.Name = "RigESP_Targets"
	-- NOT CoreGui / gethui(): on Potassium the per-frame loop runs on a thread
	-- without the CoreGui capability ("The current thread cannot access 'CoreGui'
	-- (lacking capability Plugin)"), so every box created or moved there would
	-- fail. Under the camera the boxes are still rendered, stay out of
	-- workspace:GetChildren() scans, and are writable from the frame.
	f.Parent = workspace.CurrentCamera or workspace
	Targets.folder = f
	return f
end

-- one box per tracked uid; boxes for uids the game stopped streaming are removed
local function syncTargets()
	if not SURVIVAL then
		return
	end
	local all = RemotePlayers.all()
	local byUid = Targets.byUid
	for uid in pairs(all) do
		if not byUid[uid] then
			local proxy = Instance.new("Part")
			proxy.Name = "Player_" .. uid
			proxy.Size = Vector3.new(0.6, 1.8, 0.6) * BLOCK
			proxy.Transparency = 1
			proxy.Anchored = true
			proxy.CanCollide = false
			proxy.CanQuery = false
			proxy.CanTouch = false
			proxy.CastShadow = false
			proxy.Parent = proxyFolder()
			byUid[uid] = proxy
			createESP(proxy)
		end
	end
	for uid, proxy in pairs(byUid) do
		if not all[uid] then
			byUid[uid] = nil
			removeESP(proxy)
			proxy:Destroy()
		end
	end
end

-- arena engine: the targets are the game's own Rig_<uid> models, tracked by name
if not SURVIVAL then
	local function isRig(obj)
		return obj:IsA("Model") and obj.Name:sub(1, 4) == "Rig_"
	end

	for _, obj in ipairs(workspace:GetChildren()) do
		if isRig(obj) then
			task.spawn(createESP, obj)
		end
	end

	table.insert(Connections, workspace.ChildAdded:Connect(function(obj)
		if isRig(obj) then
			task.spawn(createESP, obj)
		end
	end))

	table.insert(Connections, workspace.ChildRemoved:Connect(function(obj)
		if isRig(obj) and ActiveESP[obj] then
			removeESP(obj)
		end
	end))
end

-- Inventory + shop automation ------------------------------------------------

-- trashCount: number of selected trash ids (auto trash skips empty selections)
local function trashCount()
	local n = 0
	for _ in pairs(State.TrashItems) do
		n += 1
	end
	return n
end

-- tryAutoTrash v2: drops every stack of a selected item using the inventory
-- UI's own op (InventoryEdit "drop" slot, count) - no heldSlot dance, no
-- SwapOffhand-style selection. One stack per cycle (0.4s) to stay gentle; the
-- server refuses drops in the lobby so we skip there instead of spamming it.
local nextTrashAt = 0

local function tryAutoTrash()
	local s = hookState.state
	if not s or s.dead then
		return
	end
	if Config.LOBBY and Config.LOBBY.inLobby and Config.LOBBY.inLobby(s.pos) then
		return
	end
	for i = 1, 36 do
		local id = s.hotbar[i]
		if id and State.TrashItems[id] then
			local c = s.counts[i] or 0
			if c < 0 then
				continue -- infinite stacks can't be dropped (server refuses)
			end
			nextTrashAt = os.clock() + math.max(State.DropInterval or 0.4, 0.05)
			local n = math.max(c, 1) -- counts==0 = single unstacked item
			pcall(function()
				Remotes.InventoryEdit:FireServer("drop", i, n)
			end)
			dbg("auto trash: InventoryEdit drop slot " .. i .. " (" .. id .. ") x" .. tostring(n))
			return -- one stack per cycle; the next one goes on the next tick
		end
	end
end

-- tryEquipTotem v2.1: keep a totem in the offhand at all times. Offhand empty
-- (totem popped / never equipped) -> move a totem in. Offhand occupied by
-- anything else (sword, shield, ...) -> the same move op SWAPS it out: the
-- totem goes to slot 40 and the displaced item lands in the totem's old slot.
-- The swap branch requires the totem's WHOLE stack, which is what we send.
local nextTotemAt = 0

local function tryEquipTotem()
	local s = hookState.state
	if not s or s.dead then
		return
	end
	if (s.offhand or "") == "totem_of_undying" then
		return -- already equipped
	end
	local slot, count
	for i = 1, 36 do
		if (s.hotbar[i] or "") == "totem_of_undying" then
			-- counts[i]==0 means an unstacked single item -> still one totem
			slot, count = i, math.max(s.counts[i] or 0, 1)
			break
		end
	end
	if not slot then
		return
	end
	nextTotemAt = os.clock() + 1.0 -- retry throttle while the server processes
	pcall(function()
		Remotes.InventoryEdit:FireServer("move", slot, 40, count)
	end)
	dbg("auto totem: InventoryEdit move slot " .. slot .. " -> offhand x" .. tostring(count))
end

-- Auto Open Drops: the lobby shop keeps earned/bought drops in a queue
-- (ShopSync.chest = {id, tier, tapsLeft, left, total}). "chest_tap" burns one
-- tap for a chance to roll the tier up (TIER_RULES[tier].upgrade chance),
-- "chest_open" grants the loot and pops the next chest. The server pushes a
-- ShopSync after each action, so the loop keeps one action in flight and only
-- re-fires once the state confirms it (explicit sync request as fallback).
-- Buys reuse the shop's own bundle ids: "drop:<rarity>:<n>", n = 1/3/10.
-- everything the drop-queue loop remembers between frames
local DropsState = {
	chest = nil, -- the pending crate (ShopSync.chest)
	balances = nil, -- ShopSync.balances
	at = 0, -- os.clock() of the last ShopSync
	nextAction = 0, -- no action before this os.clock()
	nextStatusAt = 0, -- status label refresh throttle
	pendingAt = nil, -- os.clock() of the last unconfirmed action
	syncReqAt = nil, -- os.clock() when the fallback sync request was sent
	stalls = 0, -- consecutive actions that changed nothing
	prevKey = nil, -- chest key when the last action fired
	statusCache = nil, -- last text pushed to the status label
}

table.insert(Connections, Remotes.ShopSync.OnClientEvent:Connect(function(payload)
	DropsState.chest = payload.chest
	DropsState.balances = payload.balances
	DropsState.at = os.clock()
end))

local DROP_TIERS = { "common", "uncommon", "rare", "epic", "legendary", "ultra" }

local function nextDropTier(tier)
	for i = 1, #DROP_TIERS do
		if DROP_TIERS[i] == tier then
			return DROP_TIERS[i + 1]
		end
	end
	return nil
end

local function tierIndex(tier)
	for i = 1, #DROP_TIERS do
		if DROP_TIERS[i] == tier then
			return i
		end
	end
	return nil
end

local function chestKey(c)
	return c and string.format("%s:%s:%s:%s", tostring(c.tier), tostring(c.tapsLeft), tostring(c.left), tostring(c.total)) or "none"
end

local function dropsStop(msg)
	State.AutoDropsOn = false
	DropsState.stalls = 0
	ui(setToggle, UI.AutoDrops, false)
	ui(EZ.Notify, EZ, { Title = "Auto Drops", Content = msg, Type = "error", Duration = 4 })
end

local function tryAutoDrops(now)
	local chest = DropsState.chest
	DropsState.prevKey = chestKey(chest)
	if chest then
		-- tap-roll only while the chest is below the 'Open At' target
		local target = State.DropsOpenAt or "max"
		local canTap = false
		if target ~= "base" then
			local want = target == "max" and 99 or tierIndex(target) or 99
			local idx = tierIndex(chest.tier)
			canTap = (chest.tapsLeft or 0) > 0 and idx ~= nil and idx < want and nextDropTier(chest.tier) ~= nil
		end
		if canTap then
			pcall(function()
				Remotes.ShopBuy:FireServer("chest_tap")
			end)
			dbg("auto drops: tap " .. tostring(chest.tier) .. " (" .. chest.tapsLeft .. " left, target " .. target .. ")")
		else
			pcall(function()
				Remotes.ShopBuy:FireServer("chest_open")
			end)
			dbg("auto drops: open " .. tostring(chest.tier))
		end
		DropsState.pendingAt = now
		DropsState.nextAction = now + 0.1
		return
	end
	-- queue empty: keep polling (kills add drops to the queue and balances move;
	-- with the shop UI closed nothing else fires ShopSync for us)
	if now - DropsState.at > 2 then
		pcall(function()
			Remotes.ShopSync:FireServer()
		end)
	end
	local rarity = State.DropsBuy
	if rarity == "Off" or not rarity or rarity == "" then
		DropsState.nextAction = now + 1.0
		return
	end
	local def = ShopConfig.drop(rarity)
	local n = math.clamp(State.DropsBundle or 10, 1, 10)
	local price = def and ShopConfig.dropPrice(rarity, n)
	if not price then
		DropsState.nextAction = now + 1.0
		return
	end
	local bal = (DropsState.balances and DropsState.balances[def.currency]) or 0
	if bal < price + (State.DropsKeep or 0) then
		DropsState.nextAction = now + 1.0
		return -- budget spent; idle (the queue may refill from kills)
	end
	pcall(function()
		Remotes.ShopBuy:FireServer(("drop:%s:%d"):format(rarity, n), 1)
	end)
	dbg("auto drops: buy " .. n .. "x " .. rarity .. " (" .. price .. " " .. def.currency .. ")")
	DropsState.pendingAt = now
	DropsState.nextAction = now + 0.2
end

-- console API: getgenv().DropsAuto.Toggle(nil|true|false),
-- .Buy("Off"|"common"|..., bundle?, keep?), .OpenAt("base"|"rare"|...|"max"), .Info()
getgenv().DropsAuto = {
	Toggle = function(v)
		if tornDown then
			return
		end
		if v == nil then
			v = not State.AutoDropsOn
		end
		UI.AutoDrops:Set(v)
	end,
	Buy = function(rarity, bundle, keep)
		if tornDown then
			return
		end
		State.DropsBuy = (not rarity or rarity == "Off") and "Off" or string.lower(tostring(rarity))
		if bundle then
			State.DropsBundle = math.clamp(tonumber(bundle) or 10, 1, 10)
		end
		if keep then
			State.DropsKeep = tonumber(keep) or 0
		end
		UI.DropsBuy:Set(buyLabel(State.DropsBuy), true)
		UI.DropsBundle:Set(tostring(State.DropsBundle), true)
		UI.DropsKeep:Set(State.DropsKeep, true)
	end,
	OpenAt = function(v)
		if tornDown then
			return
		end
		State.DropsOpenAt = openAtValue(v)
		UI.DropsOpenAt:Set(openAtLabel(State.DropsOpenAt), true)
	end,
	Info = function()
		local c = DropsState.chest
		return {
			on = State.AutoDropsOn,
			buy = State.DropsBuy,
			bundle = State.DropsBundle,
			openAt = State.DropsOpenAt,
			balances = DropsState.balances,
			chest = c and { tier = c.tier, tapsLeft = c.tapsLeft, left = c.left, total = c.total } or nil,
		}
	end,
}

-- console API (getgenv().Patrol, also aliased as getgenv().AutoFarm):
-- Toggle(nil|true|false), Alt(n), Radius(n), Speed(n), Strike(n), Vision(v),
-- Info(), Stats(), Log() (last strikes), Dbg(). The setters move their sliders.
getgenv().Patrol = {
	Toggle = function(v)
		if tornDown then
			return
		end
		if v == nil then
			v = not State.PatrolOn
		end
		patrolHandle:Set(v)
	end,
	Alt = function(n)
		State.PatrolAltitude = math.clamp(tonumber(n) or 14, 6, 17)
		if not tornDown then
			UI.PatrolAltitude:Set(State.PatrolAltitude, true)
		end
	end,
	Radius = function(n)
		State.PatrolRadius = math.clamp(tonumber(n) or 47, 46, 116)
		if not tornDown then
			UI.PatrolRadius:Set(State.PatrolRadius, true)
		end
	end,
	Speed = function(n)
		State.PatrolSpeed = math.clamp(tonumber(n) or 1.4, 0.6, 2)
		if not tornDown then
			UI.PatrolSpeed:Set(State.PatrolSpeed, true)
		end
	end,
	Strike = function(n)
		State.StrikeSpeed = math.clamp(tonumber(n) or 1.7, 0.9, 2.2)
		if not tornDown then
			UI.StrikeSpeed:Set(State.StrikeSpeed, true)
		end
	end,
	Vision = function(v)
		if not tornDown then
			UI.PatrolVision:Set(v ~= false)
		end
	end,
	Info = function()
		local s = hookState.state
		return {
			on = State.PatrolOn,
			phase = AF.phase,
			gliding = s and s.gliding or nil,
			onGround = s and s.onGround or nil,
			tagged = s and s.combatTagged or nil,
			pos = s and s.pos and string.format("%.1f, %.1f, %.1f", s.pos.X, s.pos.Y, s.pos.Z) or nil,
			speed = s and s.vel and string.format("%.2f b/t", s.vel.Magnitude) or nil,
			held = s and s.hotbar and s.hotbar[s.heldSlot] or nil,
			target = AF.target and AF.target.Name or nil,
			stance = stanceOn or P.stanceHeld or false,
			useSlot = s and s.useSlot or nil,
			vision = State.PatrolVision,
			cruise = State.PatrolAltitude,
			radius = State.PatrolRadius,
			strikeSpeed = State.StrikeSpeed,
			clear = AF.clear,
			jabWhy = AF.jabWhy, wanted = AF.jabWanted, rem = AF.targetDist,
			danger = AF.lastDanger, holding = AF.holdUntil > os.clock(),
		}
	end,
	Stats = function()
		local out = {}
		for k, v in pairs(AF.stats) do
			out[k] = v
		end
		return out
	end,
	Log = function()
		return AF.recent
	end,
	Dbg = function()
		return patrolDbg
	end,
}
getgenv().AutoFarm = getgenv().Patrol

local function dropsTick(now)
	if DropsState.stalls >= 10 then
		dropsStop("Shop rejected every action - turned off (open the shop once, then retry)")
		return
	end
	if DropsState.pendingAt then
		if DropsState.at >= DropsState.pendingAt then
			-- confirmed by a ShopSync push; unchanged chest key = the action did nothing
			if chestKey(DropsState.chest) == DropsState.prevKey then
				DropsState.stalls += 1
			else
				DropsState.stalls = 0
			end
			DropsState.pendingAt = nil
			DropsState.syncReqAt = nil
		elseif not DropsState.syncReqAt and now - DropsState.pendingAt > 0.3 then
			DropsState.syncReqAt = now
			pcall(function()
				Remotes.ShopSync:FireServer()
			end)
			return
		elseif now - DropsState.pendingAt > 4 then
			DropsState.stalls += 1
			DropsState.pendingAt = nil
			DropsState.syncReqAt = nil
			DropsState.nextAction = now + 2
			return
		else
			return
		end
	end
	tryAutoDrops(now)
end

-- Per-frame systems ------------------------------------------------------------
-- One function per subsystem, in the order the RenderStepped callback at the end
-- of the section runs them. The section is one block on purpose: nothing after
-- it needs these names, and keeping their ~25 locals out of the main chunk is
-- what holds the file under Luau's 200-local register limit.
do
	-- Lock maintenance runs first: everything below reads State.LockActive/LockedRig.

local WHITE = Color3.fromRGB(255, 255, 255)
local glowQueue = {} -- reused every frame: rig ESP data tables in glow-priority order

local function maintainLock()
	-- lock maintenance: NEVER self-unlock. If the target is gone or confirmed dead,
	-- keep aiming at it while hunting for a live replacement; only give up if
	-- absolutely nothing exists anymore.
	if State.LockOnEnabled and State.LockActive then
		local rig = LockedRig
		if not rig or not rig.Parent then
			local nextTarget = acquireTarget()
			if nextTarget then
				dbg("target destroyed -> switched to " .. nextTarget.Name)
				LockedRig = nextTarget
			else
				giveUpTicks += 1
				if giveUpTicks > 90 then
					State.LockActive = false
					LockedRig = nil
					giveUpTicks = 0
					dbg("nothing to lock anymore, released")
					ui(refreshUI)
				end
			end
		else
			giveUpTicks = 0
			if isDead(rig) then
				deadTicks += 1
				if deadTicks > 8 then -- ~0.13s: ignore snapshot dead-flag flickers
					local nextTarget = acquireTarget()
					if nextTarget and nextTarget ~= rig then
						dbg("target dead -> switched to " .. nextTarget.Name)
						LockedRig = nextTarget
						deadTicks = 0
					end
				end
			else
				deadTicks = 0
			end
		end
	end
end

local function updateCombo()
	-- impale combo: auto impale stance while diving + lunge-jab at contact range
	if State.ComboOn and not AF.flying and hookState.state and not hookState.state.dead then
		local s = hookState.state
		local diving = State.LockActive and LockedRig and LockedRig.Parent and s.gliding
		if diving then
			local heldDef = ItemDefs.items[s.hotbar[s.heldSlot] or ""]
			local heldUse = heldDef and heldDef.use
			local isSpear = heldUse == "spear"
			local isStorm = heldUse == "stormbreaker"
			-- Stormbreaker: aim-only unless opted in - no auto stance/jab, so the
			-- item's own charge mechanic and the user's manual timing stay intact
			local autoCombo = isSpear or (isStorm and State.ComboStormbreaker)
			if not autoCombo then
				releaseStance(true)
			else
				local anchor = LockedRig:FindFirstChild("Torso") or rigAnchor(LockedRig)
				local eye = eyePosition()
				local distBlocks = anchor and eye and ((anchor.Position - eye).Magnitude / BLOCK) or math.huge
				if not isDead(LockedRig) and distBlocks <= 4.3 and (os.clock() - lastAutoJab) > 1.2 then
					lastAutoJab = os.clock()
					releaseStance(true)
					local atkUid = rigInfo(LockedRig).uid or 0
					task.delay(0.06, function()
						pcall(function()
							Remotes.Attack:FireServer(atkUid)
						end)
					end)
					dbg("combo: lunge-jab uid=" .. tostring(atkUid))
				elseif State.ComboStance then
					holdStance()
				else
					releaseStance(true)
				end
			end
		else
			releaseStance(true)
		end
	end
end

local function updateFarm()
	-- damage farm: swoop state machine — lock, dive at the lead-predicted body at
	-- governor speed, auto-jab at reach, release on kill, climb, repeat.
	if State.FarmOn and hookState.state and not hookState.state.dead then
		local s = hookState.state
		if VelGov then
			govSetOn(true)
			VelGov.target = State.FarmSpeed
		end
		local eye2 = eyePosition()
		local locked = State.LockActive and LockedRig and LockedRig.Parent
		if locked then
			local anchor = LockedRig:FindFirstChild("Torso") or rigAnchor(LockedRig)
			local distB = anchor and eye2 and ((anchor.Position - eye2).Magnitude / BLOCK) or math.huge
			local altOk = true
			if anchor and s.pos then
				altOk = s.pos.Y >= anchor.Position.Y / BLOCK + (State.FarmDiveAlt or 10)
			end
			if isDead(LockedRig) then
				-- kill confirmed: release, climb, reacquire after the pause
				State.LockActive = false
				LockedRig = nil
				farm.climbUntil = os.clock() + (State.FarmClimb or 2)
			elseif not altOk and distB > 12 and s.gliding then
				-- not high enough to dive: drop the lock and climb instead
				State.LockActive = false
				LockedRig = nil
				farm.climbUntil = os.clock() + 0.6
			end
		end
		locked = State.LockActive and LockedRig and LockedRig.Parent
		if not locked then
			-- between runs: climb while gliding, reacquire when the pause is over
			if s.gliding then
				s.pitch = s.pitch + (-0.85 - s.pitch) * 0.12
			end
			if os.clock() >= (farm.climbUntil or 0) then
				local t = acquireTarget()
				if t and not isDead(t) then
					LockedRig = t
					State.LockActive = true
				end
			end
		end
	end
end

local function updateElytraWarning()
	-- elytra-broken warning: the patrol flies constantly, so durability drains
	-- 1 per 20 ticks (prismatic 432 = ~7 min) - when it dies the server locks gliding
	local patSt = hookState.state
	if State.PatrolOn and patSt then
		if patSt.elytraBroken and not P.brokenWarned then
			P.brokenWarned = true
			ui(EZ.Notify, EZ, { Title = "Auto Farm", Content = "Elytra broke (durability 0) - Auto Farm keeps flying on it, like Damage Farm does; rejoin to refresh the kit", Type = "error", Duration = 6 })
		elseif not patSt.elytraBroken then
			P.brokenWarned = false
		end
	end
end

-- Auto Farm ------------------------------------------------------------------------
-- Phases: CRUISE (ride the ring) -> TRANSIT (fly to a clear attack lane) -> STRIKE
-- (dive, jab in spear reach, ram on the pass) -> PULL -> ESCAPE -> CRUISE.
-- Safety, in order: plan around obstacles early (AF:steer), turn hard when the
-- next tick would hit a wall (AF:emergency), brake below the crash threshold when
-- boxed in. The aimlock hook and the impale combo step aside while AF.flying.
--
-- Flight model (MovementController + the Fast Fly governor): while boosted, every
-- game tick the velocity moves ~50% toward (nose * 1.7 b/t), so the body follows
-- the nose with about one tick of lag. Crash damage is (speed lost on a horizontal
-- collision) * 10 - 3 PER TICK: a boosted wall touch costs ~14 of 20 HP and the
-- boost re-accelerates into the wall every tick. A touch below 0.3 b/t is free.

local AF_TURNS = { 0, -30, 30, -60, 60, -90, 90 } -- soft-avoidance yaw offsets (degrees); 0 = straight, for the pure climbs
local AF_PITCH = { 0, -0.6, -1.1 } -- 0 = the goal's own pitch, then two climb angles
local AF_ESC = { 35, -35, 70, -70, 110, -110, 150, -150, 180 } -- hard-escape yaw offsets
local AF_LANES = { 0, 45, -45, 90, -90, 135, -135, 180 } -- attack lanes around a target

-- latest server snapshot of a rig: { pos, prevPos, dead, health, ... }
local function afSnap(rig)
	local uid = rigInfo(rig).uid
	return uid, snapOf(uid)
end

-- point the nose along a unit vector; slew-limited unless instant
local function afNose(s, dir, instant)
	local yaw = math.atan2(-dir.X, dir.Z)
	local pitch = -math.asin(math.clamp(dir.Y, -1, 1))
	if instant then
		s.yaw, s.pitch = yaw, pitch
		return
	end
	s.yaw += math.clamp(shortestArcDelta(s.yaw, yaw), -0.14, 0.14)
	s.pitch = math.clamp(s.pitch + math.clamp(pitch - s.pitch, -0.12, 0.12), -HALF_PI, HALF_PI)
end

-- the combat safe wall is a Part (invisible to block queries) and solid while tagged
function AF:keepOut3(x, y, z)
	local half = Config.LOBBY.SAFE_HALF
	if not self.tagged then
		return false
	end
	if self.inside then
		return math.abs(x) > half - 1.2 or math.abs(z) > half - 1.2 -- trapped: never leave
	end
	return math.abs(x) < half + 1.2 and math.abs(z) < half + 1.2 and y < 18 -- outside: never enter
end

-- body box at (x, y, z) grown by margin; lift raises its floor so that low
-- obstacles (a landing) can be ignored when looking for walls only
function AF:blocked(x, y, z, margin, lift)
	local b, h = self.box, 0.3 + margin
	b.x0, b.y0, b.z0, b.x1, b.y1, b.z1 = x - h, y + (lift or 0), z - h, x + h, y + 1.8 + margin, z + h
	return BlockGrid.shared().world:collidesAny(b) or (not self.inKeep and self:keepOut3(x, y, z))
end

-- how far the body travels before it hits something if the nose points along dir
function AF:simClear(pos, vel, dir, speed, ticks, margin, lift)
	local world = BlockGrid.shared().world
	local vx, vy, vz = vel.X, vel.Y, vel.Z
	local px, py, pz = pos.X, pos.Y, pos.Z
	local travelled = 0
	for _ = 1, ticks do
		vx += (dir.X * speed - vx) * self.simTurn
		vy += (dir.Y * speed - vy) * self.simTurn
		vz += (dir.Z * speed - vz) * self.simTurn
		local nx, ny, nz = px + vx, py + vy, pz + vz
		local step = math.sqrt(vx * vx + vy * vy + vz * vz)
		travelled += step
		if self:blocked(nx, ny, nz, margin, lift) then
			return travelled - step, true
		end
		if step > 0.7 then
			-- thin walls between two samples
			local hit = BlockWorld.raycast(world, Vector3.new(px, py + 0.9, pz), Vector3.new(vx, vy, vz).Unit, step + 0.3)
			if hit then
				return travelled - step + hit, true
			end
		end
		px, py, pz = nx, ny, nz
	end
	return travelled, false
end

function AF:lineClear(a, b, margin)
	local dx, dy, dz = b.X - a.X, b.Y - a.Y, b.Z - a.Z
	local steps = math.max(1, math.ceil(math.sqrt(dx * dx + dy * dy + dz * dz) / 0.6))
	for i = 0, steps do
		local t = i / steps
		if self:blocked(a.X + dx * t, a.Y + dy * t, a.Z + dz * t, margin) then
			return false
		end
	end
	return true
end

-- same direction with the pitch (positive = down) clamped
function AF:limited(dir, lo, hi)
	return BlockWorld.lookVector(math.atan2(-dir.X, dir.Z), math.clamp(-math.asin(math.clamp(dir.Y, -1, 1)), lo, hi))
end

-- soft avoidance: if the goal direction is blocked inside the planning horizon,
-- score a fan of turns/climbs around it and take the clearest one
function AF:steer(s, want, speed, now)
	local pos, vel = s.pos, s.vel
	local need = speed * self.planTicks
	local clear = self:simClear(pos, vel, want, speed, self.planTicks, self.margin)
	local free = self.free
	if free and (free == math.huge or clear >= free + 0.5) then
		return want, math.huge -- and no speed cap: nothing is in the way before it
	end
	local best, bestClear = want, clear
	local bestScore = math.min(clear, need) + 0.8 -- the goal keeps a bonus so we don't wiggle
	if clear < need or now < self.evadeUntil then
		local goalYaw = math.atan2(-want.X, want.Z)
		local flat = math.clamp(-math.asin(math.clamp(want.Y, -1, 1)), -0.5, 0.45)
		for _, turn in ipairs(AF_TURNS) do
			for pi, pitch in ipairs(AF_PITCH) do
				local dir = BlockWorld.lookVector(goalYaw + math.rad(turn), pi == 1 and flat or pitch)
				local c = self:simClear(pos, vel, dir, speed, self.planTicks, self.margin)
				local score = math.min(c, need) - math.abs(turn) * 0.04 - pi * 1.5
				if score > bestScore then
					best, bestClear, bestScore = dir, c, score
				end
			end
		end
		if best ~= want then
			self.evadeUntil = now + 0.3
		end
	end
	return best, bestClear
end

-- last line of defense: about to hit a wall next tick (or already scraped one)?
-- turn hard toward the first clear escape, or brake below the crash threshold
function AF:emergency(s, now)
	local vel = s.vel
	local speed = vel.Magnitude
	local world = BlockGrid.shared().world
	local danger = s.gliding and s.collidedH == true -- already scraped a wall last tick
	if speed < 0.12 and not danger then
		return nil
	end
	if not danger then
		local nose = BlockWorld.lookVector(s.yaw, s.pitch)
		local v1 = vel:Lerp(nose * speed, self.simTurn)
		local x, y, z = s.pos.X + v1.X, s.pos.Y + v1.Y, s.pos.Z + v1.Z
		-- walls only: anything we would merely step onto (<= 0.3 above the feet) is a landing
		local b = self.box
		b.x0, b.y0, b.z0, b.x1, b.y1, b.z1 = x - 0.3, y + 0.3, z - 0.3, x + 0.3, y + 1.6, z + 0.3
		danger = world:collidesAny(b) or (not self.inKeep and self:keepOut3(x, y, z))
		if danger then self.lastDanger = "next-tick box / keep-out" end
		if not danger and v1.Magnitude > 0.3 then
			-- thin walls between here and there: centre, both sides, and low centre
			local d = v1.Unit
			local reach = v1.Magnitude + 0.35
			local rx, rz = -d.Z, d.X
			local rl = math.sqrt(rx * rx + rz * rz)
			if rl > 0.01 then
				rx, rz = rx / rl * 0.28, rz / rl * 0.28
			else
				rx, rz = 0, 0
			end
			local mid = s.pos + Vector3.new(0, 0.9, 0)
			local function wallRay(origin)
				local hit = BlockWorld.raycast(world, origin, d, reach)
				return hit ~= nil and (origin + d * hit).Y > y + 0.3 -- at/below the feet is a landing, not a wall
			end
			danger = wallRay(mid) or wallRay(mid + Vector3.new(rx, 0.3, rz)) or wallRay(mid - Vector3.new(rx, 0, rz))
				or wallRay(mid - Vector3.new(0, 0.6, 0))
			if danger then self.lastDanger = "thin wall" end
		end
		if not danger and speed >= 0.12 then
			-- two ticks out along the current nose (walls only - the floor is just a
			-- landing): react before it becomes the next tick
			local sp = math.max(speed, 0.4)
			local _, wallSoon = self:simClear(s.pos, vel, BlockWorld.lookVector(s.yaw, s.pitch), sp, 2, 0.05, 0.35)
			danger = wallSoon -- Blocked, not short: at hop speed a clear look-ahead is legitimately short
			if danger then self.lastDanger = "two ticks ahead" end
		end
	end
	if not danger then
		self.lastDanger = nil
		return nil
	end
	self.lastDanger = self.lastDanger or "scraped"
	local headYaw = speed >= 0.12 and math.atan2(-vel.X, vel.Z) or s.yaw
	local best, bestScore = nil, -1e9
	for _, turn in ipairs(AF_ESC) do
		local dir = BlockWorld.lookVector(headYaw + math.rad(turn), -0.2)
		local sim = math.clamp(speed, 0.4, 1.2)
		local c, blocked = self:simClear(s.pos, vel, dir, sim, 4, 0.05, 0.35) -- walls only: the floor is a landing, not a crash
		local score = c - math.abs(turn) * 0.02
		if not blocked and score > bestScore then -- clear for the whole 4-tick look-ahead, however short
			best, bestScore = dir, score
		end
	end
	if best then
		self.evadeUntil = now + 0.4
		self.lastDanger = (self.lastDanger or "?") .. " -> hard turn"
		return best
	end
	-- boxed in: brake below the crash threshold (a wall touch under 0.3 b/t is free)
	if speed > 0.2 then
		s.vel = vel * (0.2 / speed)
	end
	s.rocketTicks = 0
	self.holdUntil = now + 0.3
	if now - self.brakeAt > 0.5 then
		self.brakeAt = now
		self.stats.brakes += 1
		self.lastDanger = (self.lastDanger or "?") .. " -> brake"
		patrolDbg.note, patrolDbg.noteAt = "boxed in - braking", now
	end
	return nil
end

-- speed control: the boost holds ~1.7 b/t on its own, so slower flight means no
-- boost plus a hand trim; faster targets just set the governor's pre-tick speed
function AF:speedTo(s, target, now)
	local speed = s.vel.Magnitude
	if target < 1.0 then
		self.holdUntil = now + 0.15
		if speed > target + 0.08 then
			s.vel = s.vel * math.max(0.8, target / speed)
		end
	elseif speed > target + 0.2 then
		s.vel = s.vel * math.max(0.85, target / speed) -- bleed dive overspeed
	end
	if VelGov then
		VelGov.holdUntil = self.holdUntil
		VelGov.target = target < 1.0 and 0.4 or math.clamp(2 * (target - 0.95), 0.6, 2.2)
	end
end

function AF:ringPoint(a, R)
	local L = 2 * R
	if a < L then
		return -R + a, -R
	elseif a < 2 * L then
		return R, -R + (a - L)
	elseif a < 3 * L then
		return R - (a - 2 * L), R
	end
	return -R, R - (a - 3 * L)
end

-- next waypoint on the square ring (S -> E -> N -> W). Aims at a corner until it
-- is one turn away, then rounds onto the next side. The old 16-block look-ahead
-- cut every corner inward to ~42 blocks - through the solid safe wall.
function AF:ringGoal(s, R, speed)
	local cx = math.clamp(s.pos.X, -R, R)
	local cz = math.clamp(s.pos.Z, -R, R)
	local L = 2 * R
	local arc
	if R - cx <= math.min(cx + R, cz + R, R - cz) then
		arc = L + (cz + R)
	elseif cx + R <= math.min(cz + R, R - cz) then
		arc = 3 * L + (R - cz)
	elseif cz + R <= R - cz then
		arc = cx + R
	else
		arc = 2 * L + (R - cx)
	end
	local arcNext = (math.floor(arc / L) + 1) * L
	self.toCorner = arcNext - arc
	self.arc, self.arcTotal = arc, 4 * L
	local lookAhead = math.clamp(speed * 11, 7, 15)
	local turnDist = 2.2 + speed
	local goalArc
	if self.toCorner > lookAhead then
		goalArc = arc + lookAhead
	elseif self.toCorner > turnDist then
		goalArc = arcNext
	else
		goalArc = arcNext + (turnDist - self.toCorner) * 0.6 + 1.5
	end
	return self:ringPoint(goalArc % (4 * L), R)
end

-- nearest reachable target. Slow targets score best; a fast one (elytra flier) is
-- avoided because the lead error at that speed empties the hit box.
function AF:acquire(s, now)
	local best, bestScore, bestSnap = nil, math.huge, nil
	local px, py, pz = s.pos.X, s.pos.Y, s.pos.Z
	local tagged = s.combatTagged == true
	for rig in pairs(ActiveESP) do
		local uid, snap = afSnap(rig)
		local tp = snap and snap.pos
		if uid and tp and rig.Parent and not isDead(rig) then
			local dx, dy, dz = tp.X - px, tp.Y - py, tp.Z - pz
			local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
			local tv = (snap.prevPos and tp - snap.prevPos) or Vector3.zero
			local tvs = tv.Magnitude
			-- unreachable while tagged: behind the closed safe wall
			if dist < 140 and uid ~= DUMMY_UID and not rigInfo(rig).isLocal
				and not Config.LOBBY.inSafe(tp)
				and not (tagged and crossesSafeBox(px, pz, tp.X, tp.Z, 2)) then
				local score = dist + (tvs > 0.5 and 80 or (tvs > 0.25 and 20 or 0))
				local untilT = self.covered[uid]
				if untilT and untilT > now then
					score += 60
				end
				if score < bestScore then
					best, bestScore, bestSnap = rig, score, snap
				end
			end
		end
	end
	return best, bestSnap
end

-- an attack lane is a straight 35-degree descent into the target; the direct one
-- (from our side) is tried first, then around the target. nil = under cover.
function AF:pickLane(s, tp)
	local run = self.laneHeight / math.tan(self.laneSlope)
	local flyYaw = math.atan2(-(tp.X - s.pos.X), (tp.Z - s.pos.Z))
	local best, bestScore = nil, math.huge
	for _, off in ipairs(AF_LANES) do
		local lane = BlockWorld.lookVector(flyYaw + math.rad(off), 0)
		local clear = self:lineClear(
			Vector3.new(tp.X - lane.X * run, tp.Y + self.laneHeight, tp.Z - lane.Z * run),
			Vector3.new(tp.X - lane.X * 0.5, tp.Y + 1.2, tp.Z - lane.Z * 0.5),
			0.3)
		if clear then
			local score = math.abs(off) * 1.5
			if off ~= 0 then
				-- cost of flying around to the far side of the target
				score += Vector3.new(tp.X - lane.X * run - s.pos.X, 0, tp.Z - lane.Z * run - s.pos.Z).Magnitude * 0.25
			end
			if score < bestScore then
				best, bestScore = lane, score
			end
			if off == 0 then
				break -- the direct lane is clear: take it
			end
		end
	end
	return best
end

-- the game's own hit test (Client.pickTarget): the eye ray must enter the target's
-- box (margin + aim forgiveness) between spear reach 2 and 4.5 with no block in front
function AF:jabReady(s, snap)
	local eye = s.pos + Vector3.new(0, s.eyeHeight or 1.62, 0)
	local look = BlockWorld.lookVector(s.yaw, s.pitch)
	local box = BlockWorld.entityBox(snap.pos, Config.SPEAR.HITBOX_MARGIN + Config.AIM_FORGIVENESS, 1.8)
	local t = BlockWorld.rayBox(eye.X, eye.Y, eye.Z, look.X, look.Y, look.Z, box, Config.SPEAR.MAX_REACH)
	if not t then
		self.jabWhy = "ray misses the box"
		return false
	end
	if t < self.jabMin or t > self.jabMax then
		self.jabWhy = string.format("range: ray %.2f (fire inside %.1f-%.1f)", t, self.jabMin, self.jabMax)
		return false
	end
	local hit = BlockWorld.raycast(BlockGrid.shared().world, eye, look, t)
	if hit and hit < t - 0.01 then
		self.jabWhy = string.format("occluded at %.2f", hit)
		return false
	end
	self.jabWhy = "ok"
	return true
end

function AF:log(rig, result, why, damage)
	local text = rig.Name .. " " .. result .. " (" .. why .. ")"
	if damage > 0 then
		text = text .. " -" .. string.format("%.1f", damage) .. " hp"
	end
	table.insert(self.recent, 1, text)
	if #self.recent > 12 then
		table.remove(self.recent)
	end
	self.note = text
	patrolDbg.note, patrolDbg.noteAt = text, os.clock()
end

function AF:setPhase(name, now)
	self.phase, self.phaseAt = name, now
end

-- drop the target, judge the strike, pull up
function AF:endStrike(s, why)
	local rig = self.target
	self.target = nil
	self.stats.swoops += 1
	if rig then
		if why == "kill" then
			self.stats.kills += 1
		end
		local hp0, jabs = self.hpBefore, self.jabs
		if jabs > 0 then
			-- the hit registers a few ticks after the jab: judge the target's health then
			task.delay(0.4, function()
				local _, snap = afSnap(rig)
				local hp = snap and snap.health
				if (hp0 and hp and hp < hp0) or why == "kill" then
					self.stats.hits += 1
					self:log(rig, "hit", why, hp0 and hp and hp0 - hp or 0)
				else
					self.stats.misses += 1
					self:log(rig, "miss", why, 0)
				end
			end)
		else
			self.stats.aborts += 1
			self:log(rig, "abort", why, 0)
		end
	end
	self.jabs, self.hpBefore = 0, nil
	LockedRig = nil
	State.LockActive = false
	patrolVimStance(false)
	self.climbFrom, self.passAt = s.pos.Y, s.pos
	self:setPhase("CLIMB", os.clock())
end

function AF:label(s)
	if not State.PatrolOn or not s then
		return "OFF"
	end
	if s.dead then
		return "DEAD"
	elseif not Config.isElytra(s.armor and s.armor[2]) then
		return "NO ELYTRA"
	elseif s.elytraBroken and not s.gliding then
		return "BROKEN"
	elseif not s.gliding then
		return "HOP"
	elseif self.phase == "CRUISE" and s.pos.Y < math.max(4, (State.PatrolAltitude or 14) * 0.45) then
		return "CLIMB"
	elseif self.tagged and self.inside then
		return "TRAPPED"
	end
	return self.phase
end

function AF:frame(s, now)
	local pos, vel = s.pos, s.vel
	local speed = vel.Magnitude
	self.simTurn = (now < self.holdUntil) and 0.15 or 0.5 -- unboosted glide turns far slower
	local spd = State.PatrolSpeed or 1.4
	self.inKeep = self:keepOut3(pos.X, pos.Y, pos.Z) -- already inside the safe-wall margin
	local want
	local instant = false
	self.jabWanted = false
	self.free = nil -- distance to the point where the path turns anyway
	local rig = self.target

	if rig then
		local uid, snap = afSnap(rig)
		local tp = snap and snap.pos
		self.snapNow = snap
		if not (uid and tp and rig.Parent) or isDead(rig) or snap.dead then
			self:endStrike(s, (snap.dead or isDead(rig)) and "kill" or "target gone")
		elseif Config.LOBBY.inSafe(tp) then
			self:endStrike(s, "target reached the safe zone")
		else
			self.targetDist = (tp - pos).Magnitude
			local passPt = Vector3.new(tp.X, tp.Y + 1.2, tp.Z)
			if self.phase == "TRANSIT" then
				local dxh, dzh = tp.X - pos.X, tp.Z - pos.Z
				local horiz = math.sqrt(dxh * dxh + dzh * dzh)
				local slope = (pos.Y - passPt.Y) / math.max(horiz, 0.01)
				-- begin the dive as soon as the body's line to the pass point is clear
				if horiz < 50 and slope < 1.1 and slope > -0.5 and self:lineClear(pos, passPt, 0.3) then
					self.laneYaw = math.atan2(-dxh, dzh)
					self.jabs, self.hpBefore, self.startAt = 0, nil, now
					self:setPhase("STRIKE", now)
				elseif now - self.phaseAt > 9 then
					self:endStrike(s, "could not reach the attack lane")
				else
					if now >= self.nextLane then
						self.nextLane = now + 0.5
						local lane = self:pickLane(s, tp)
						if lane then
							self.laneYaw = math.atan2(-lane.X, lane.Z)
						else
							self.covered[uid] = now + 3
							self:endStrike(s, "no clear attack lane")
						end
					end
					if self.phase == "TRANSIT" then
						local run = self.laneHeight / math.tan(self.laneSlope)
						local lx, lz = -math.sin(self.laneYaw), math.cos(self.laneYaw)
						local gx, gy, gz = passPt.X - lx * run, tp.Y + self.laneHeight, passPt.Z - lz * run
						want = self:limited(Vector3.new(gx - pos.X, gy - pos.Y, gz - pos.Z).Unit, -0.6, 0.5)
						self.free = Vector3.new(gx - pos.X, gy - pos.Y, gz - pos.Z).Magnitude
						spd = State.StrikeSpeed or 1.7
						self.aimWorld = Vector3.new(gx, gy, gz) * BLOCK
					end
				end
			end
			if self.phase == "STRIKE" then
				local tv = (snap.prevPos and tp - snap.prevPos) or Vector3.zero
				local horiz = math.sqrt((tp.X - pos.X) ^ 2 + (tp.Z - pos.Z) ^ 2)
				-- no lead: snapshot velocity is noisy (rigs jitter by whole blocks between ticks) and the
				-- game hit-tests where the target IS; a walker moves 0.1-0.2 blocks before the jab lands
				local pred = tp
				local eye = pos + Vector3.new(0, s.eyeHeight or 1.62, 0)
				local toAim = Vector3.new(pred.X, pred.Y + 0.9, pred.Z) - eye
				local remaining = toAim.Magnitude
				local horizRem = math.sqrt(toAim.X * toAim.X + toAim.Z * toAim.Z)
				local toNow = Vector3.new(tp.X, tp.Y + 0.9, tp.Z) - eye -- the lead is only for aiming
				local distNow = toNow.Magnitude
				self.targetDist = remaining
				patrolArmSpear(s)
				spd = State.StrikeSpeed or 1.7
				local lx, lz = -math.sin(self.laneYaw), math.cos(self.laneYaw)
				if (pred.X - pos.X) * lx + (pred.Z - pos.Z) * lz < -1.2 then
					self:endStrike(s, "flew past")
				elseif now - self.startAt > 2.6 then
					self:endStrike(s, "strike timed out")
				elseif distNow > 3 and BlockWorld.raycast(BlockGrid.shared().world, eye, toNow.Unit, distNow - 0.6) then
					-- a thin ray to where the target IS: the spear only needs that line. A fat box to the
					-- predicted point aborted every live strike (the lead lands the point in nearby blocks)
					self:endStrike(s, "line to the target blocked")
				elseif remaining > 8.5 then
					-- straight run to the pass point (the line was verified clear at hand-off), spear held out
					want = self:limited((Vector3.new(pred.X, pred.Y + 1.2, pred.Z) - pos).Unit, -0.6, 0.9)
					self.free = (Vector3.new(pred.X, pred.Y + 1.2, pred.Z) - pos).Magnitude
					if P.armAt == nil or now - P.armAt > 0.25 then
						patrolVimStance(true)
					end
				else
					-- final: nose exactly on the target (that is the jab ray), the body curves into it
					want = toAim.Unit
					-- the final dive is its own plan: with the nose on the target the body line hits the ground just
					-- short of it, so the soft planner must not "correct" the dive; the hard wall layer and the pull guard it
					self.free = math.huge
					instant = true
					local pull = 1.0 + speed * 0.15 -- late enough to ram the target box on the way past
					if horizRem <= pull then
						self:endStrike(s, "pass")
					elseif self.jabs > 0 then
						patrolVimStance(true) -- back out for the ram on the pass
					elseif remaining < 8.5 and now - lastAutoJab > self.jabGap then
						self.jabWanted = true
					end
				end
				if self.phase == "STRIKE" then
					self.aimWorld = eye + want * BLOCK * math.min(remaining, 12)
				end
			end
		end
	end

	-- climb-out: straight up at one fixed speed, pick the next target on the way and
	-- dive again the moment its line is clear - a continuous up/down cycle. Far enough
	-- from the last pass that the server accepts a spear again; no flying off in between.
	if self.phase == "CLIMB" then
		want = BlockWorld.lookVector(self.laneYaw, -0.75)
		spd = State.StrikeSpeed or 1.7
		local risen = pos.Y - (self.climbFrom or pos.Y)
		local clearOfLast = risen >= 5 or (self.passAt and (pos - self.passAt).Magnitude >= 9)
		if clearOfLast and now >= self.nextAcquire then
			self.nextAcquire = now + 0.12
			local target, snap = self:acquire(s, now)
			if target then
				local ntp = snap.pos
				local dxh, dzh = ntp.X - pos.X, ntp.Z - pos.Z
				local horiz = math.sqrt(dxh * dxh + dzh * dzh)
				local slope = (pos.Y - (ntp.Y + 1.2)) / math.max(horiz, 0.01)
				if slope < 1.3 and slope > -0.35 and self:lineClear(pos, Vector3.new(ntp.X, ntp.Y + 1.2, ntp.Z), 0.3) then
					self.target, self.snapNow = target, snap
					self.laneYaw = math.atan2(-dxh, dzh)
					self.jabs, self.hpBefore, self.startAt = 0, nil, now
					LockedRig = target
					State.LockActive = true
					self:setPhase("STRIKE", now)
				end
			end
		end
		if self.phase == "CLIMB" and (now - self.phaseAt > 1.6 or risen > 14) then
			self:setPhase("CRUISE", now) -- nothing to dive on: back to the ring
		end
	end

	if self.phase == "CRUISE" then
		local R = (self.tagged and self.inside and 30) or math.clamp(State.PatrolRadius or 47, 46, 116)
		local gx, gz = self:ringGoal(s, R, speed)
		local altErr = (State.PatrolAltitude or 14) - pos.Y
		local pitch
		if altErr > 0 then
			-- ease the nose flat as we near cruise height: a max-pitch climb coasts past it
			pitch = -math.min(0.85, math.max(0.12, altErr * 0.09)) -- steep: this is the climb-out
		else
			pitch = math.clamp(-altErr * 0.13, 0, 0.45)
		end
		want = BlockWorld.lookVector(math.atan2(-(gx - pos.X), gz - pos.Z), pitch)
		self.aimWorld = Vector3.new(gx, State.PatrolAltitude or 14, gz) * BLOCK
		-- tight ring corners want less speed (the safe wall is solid while tagged)
		if self.toCorner < 4.2 + speed then
			spd = math.min(spd, (self.tagged and not self.inside) and 1.0 or 1.3)
		end
		local climbAlt = math.max(4, (State.PatrolAltitude or 14) * 0.45) -- no strikes from ankle height
		if pos.Y >= climbAlt and now >= P.pauseUntil and now >= self.nextAcquire then
			self.nextAcquire = now + 0.25
			local target, snap = self:acquire(s, now)
			if target then
				local lane = self:pickLane(s, snap.pos)
				local tuid = afSnap(target)
				if lane then
					self.target, self.snapNow = target, snap
					self.laneYaw = math.atan2(-lane.X, lane.Z)
					self.nextLane = now + 0.5
					LockedRig = target
					State.LockActive = true
					self:setPhase("TRANSIT", now)
				else
					self.covered[tuid] = now + 3
				end
			end
		end
	end

	if self.inKeep then
		-- took off beside the solid safe wall: go up and straight away from it
		local edge = Config.LOBBY.SAFE_HALF - (self.inside and 1.2 or 0)
		local ax = math.abs(pos.X) >= edge and (self.inside and -math.sign(pos.X) or math.sign(pos.X)) or 0
		local az = math.abs(pos.Z) >= edge and (self.inside and -math.sign(pos.Z) or math.sign(pos.Z)) or 0
		if ax ~= 0 or az ~= 0 then
			want = BlockWorld.lookVector(math.atan2(-ax, az), -0.7)
			instant = true
		end
		self.free = math.huge
	end
	if pos.Y < 3 then
		self.free = math.huge -- nothing to plan around yet; the hard wall layer still guards
	end
	self:finish(s, now, want, spd, instant)
end

function AF:finish(s, now, want, spd, instant)
	if not want then
		want = BlockWorld.lookVector(s.yaw, s.pitch) -- hold the heading
	end
	local esc = self:emergency(s, now)
	if esc then
		want, instant, spd = esc, true, math.min(spd, 1.2)
	end
	local dir, clear = self:steer(s, want, math.max(s.vel.Magnitude, 0.6), now)
	self.clear = clear
	afNose(s, dir, instant)
	if self.jabWanted and self.snapNow and self:jabReady(s, self.snapNow) then
		local atkUid = afSnap(self.target)
		if atkUid then
			lastAutoJab = now
			self.jabs += 1
			self.stats.jabs += 1
			self.hpBefore = self.snapNow.health
			patrolVimStance(false) -- can't jab while the spear is out
			task.delay(0.04, function()
				pcall(function()
					Remotes.Attack:FireServer(atkUid)
				end)
			end)
		end
	end
	-- slow down when a WALL is close ahead: (clear - 2) / 6 blocks per tick. The floor
	-- does not count (lift 0.35): near the ground it is always "ahead", and holding
	-- the boost there is what kept the first live runs from ever taking off.
	local cap = 3
	if clear < 1e8 then
		cap = math.clamp((self:simClear(s.pos, s.vel, dir, math.max(s.vel.Magnitude, 0.6), self.planTicks, self.margin, 0.35) - 2) / 6, 0.5, 3)
	end
	self:speedTo(s, math.min(spd, cap), now)
end

local function feedPatrolDbg()
	local s = hookState.state
	patrolDbg.ringH = State.PatrolRadius or 47
	patrolDbg.held = s and s.hotbar and s.hotbar[s.heldSlot or 0] or nil
	patrolDbg.stance = stanceOn or P.stanceHeld or false
	patrolDbg.tgt = AF.target
	patrolDbg.tdist = AF.targetDist or 0
	patrolDbg.arc, patrolDbg.arcTotal = AF.arc or 0, AF.arcTotal or 0
	patrolDbg.aim = AF.aimWorld
	patrolDbg.kills = AF.stats.kills
	patrolDbg.downHit, patrolDbg.fwdHit, patrolDbg.fwdDir = nil, nil, nil
	if s and s.pos then
		patrolDbg.alt = s.pos.Y
		patrolDbg.speed = s.vel and s.vel.Magnitude or 0
		patrolDbg.downHit = BlockWorld.raycast(BlockGrid.shared().world, s.pos, Vector3.new(0, -1, 0), 40)
		if AF.clear and AF.clear < 40 and s.vel and s.vel.Magnitude > 0.1 then
			patrolDbg.fwdHit = AF.clear
			patrolDbg.fwdDir = s.vel.Unit
		end
	end
	patrolDbg.state = AF:label(s)
end

local function updateAutoFarm()
	local s = hookState.state
	-- not flying (toggled off, dead, no elytra): put everything down - a
	-- held right-click or an auto-armed slot must never outlive the autopilot
	if not (State.PatrolOn and s and not s.dead
		and Config.isElytra(s.armor and s.armor[2])) then
		AF.flying = false
		patrolStandDown(s)
		return
	end
	local now = os.clock()
	if VelGov then
		govSetOn(true)
	end
	AF.flying = true
	AF.tagged = s.combatTagged == true
	AF.inside = Config.LOBBY.inSafe(s.pos)

	if s.onGround or not s.gliding then -- a stale gliding flag means nothing while grounded
		-- force-refly: airborne + not gliding = re-engage. Works through the combat
		-- lock (the game only gates the jump edge, never resets the flag mid-air). On
		-- the ground the game force-clears gliding every tick, so hop instead and
		-- this picks it up the frame we leave the floor.
		if not s.onGround then
			s.gliding = true
		elseif now >= P.nextHop then
			P.nextHop = now + 0.6
			pcall(function()
				local VIM = game:GetService("VirtualInputManager")
				VIM:SendKeyEvent(true, Enum.KeyCode.Space, false, game)
				task.delay(0.08, function()
					VIM:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
				end)
			end)
		end
		if s.onGround or not s.gliding then
			-- waiting for the glide to catch: nose up toward the ring
			AF:setPhase("CRUISE", now)
			local R = (AF.tagged and AF.inside and 30) or math.clamp(State.PatrolRadius or 47, 46, 116)
			local gx, gz = AF:ringGoal(s, R, 0)
			afNose(s, BlockWorld.lookVector(math.atan2(-(gx - s.pos.X), gz - s.pos.Z), -0.9), false)
			AF.holdUntil = 0 -- full boost the moment we leave the ground
			if VelGov then VelGov.holdUntil = 0 end
			return
		end
	end
	-- a brain error must never leave the autopilot half-driving: stand down and switch off
	local ok, err = pcall(AF.frame, AF, s, now)
	if not ok then
		AF.flying = false
		patrolStandDown(s)
		State.PatrolOn = false
		ui(setToggle, patrolHandle, false)
		warn("[1HPK] Auto Farm stopped - brain error: " .. tostring(err))
	end
end

local function updateInventoryAutomation()
	-- inventory automation (throttled)
	if hookState.state and not hookState.state.dead then
		if State.AutoTrashOn and trashCount() > 0 and os.clock() >= nextTrashAt then
			tryAutoTrash()
		end
		if State.AutoTotem and os.clock() >= nextTotemAt then
			tryEquipTotem()
		end
	end
end

local function updateDropsAutomation()
	-- drops automation (lobby shop queue) - independent of movement state
	local dropNow = os.clock()
	if State.AutoDropsOn and dropNow >= DropsState.nextAction then
		dropsTick(dropNow)
	end
	if dropNow >= DropsState.nextStatusAt then
		DropsState.nextStatusAt = dropNow + 0.5
		local chest = DropsState.chest
		local text
		if not State.AutoDropsOn then
			text = chest and ("Drops: off • " .. tostring(chest.left or 0) .. " in queue") or "Drops: off"
		elseif chest then
			local taps = chest.tapsLeft or 0
			text = string.format("Drops: %s • %d tap%s%s • %d in queue", string.upper(tostring(chest.tier)), taps, taps == 1 and "" or "s", nextDropTier(chest.tier) == nil and " (MAX)" or "", chest.left or 0)
		else
			text = "Drops: queue empty" .. (State.DropsBuy ~= "Off" and (" • buying " .. tostring(State.DropsBuy)) or "")
		end
		if text ~= DropsState.statusCache then
			DropsState.statusCache = text
			ui(UI.DropsStatus.SetText, UI.DropsStatus, text)
		end
	end
end

local function updateVision()
	if State.PatrolVision and visionEnsure() then
		vision.mod.render(patrolDbg, hookState.state, BLOCK, State.PatrolRadius or 47, State.PatrolAltitude or 14, true)
	else
		visionDestroy()
	end
end

local GREY = Color3.fromRGB(186, 192, 202)

local function updateFovCircle()
	local mousePos = UserInputService:GetMouseLocation()
	local locked = State.LockActive and LockedRig or nil

	if fovCircle then
		-- gold while locked, so the locked name under it has its anchor
		fovCircle.Visible = State.ShowFov and State.LockOnEnabled
		fovCircle.Position = mousePos
		fovCircle.Radius = State.FovRadius
		fovCircle.Color = locked and LOCK_COLOR or WHITE
	end

	-- line 1: who is locked / who the lock would take; line 2: the rest of the ring
	local text1, text2, color1 = nil, nil, WHITE
	if State.LockOnEnabled and State.LockNames then
		local first = lockCandidates()[1]
		local head = nil
		if locked then
			local _, name = displayInfo(locked)
			text1, color1, head = "LOCKED: " .. name, LOCK_COLOR, locked
		elseif first then
			local _, name = displayInfo(first.Rig)
			local outside = first.LockDist > State.FovRadius
			text1, head = "WOULD LOCK: " .. name .. (outside and "  (nearest on screen)" or ""), first.Rig
		else
			text1, color1 = "WOULD LOCK: no one", GREY
		end
		local extra, count = nil, 0
		for i = 1, #lockQ do
			local data = lockQ[i]
			if count < 3 and data.LockDist <= State.FovRadius and data.Rig ~= head then
				local _, name = displayInfo(data.Rig)
				extra = extra and (extra .. "  ·  " .. name) or name
				count += 1
			end
		end
		if extra then
			text2 = "ALSO IN RING: " .. extra
		end
	end

	local top = mousePos.Y + State.FovRadius + 12
	local one = fovText(1)
	if one then
		one.Visible = text1 ~= nil
		if text1 then
			one.Text = text1
			one.Color = color1
			one.Position = Vector2.new(mousePos.X, top)
		end
	end
	local two = fovText(2)
	if two then
		two.Visible = text2 ~= nil
		if text2 then
			two.Text = text2
			two.Color = GREY
			two.Position = Vector2.new(mousePos.X, top + 21)
		end
	end
end

local function renderEsp()
	local eye = eyePosition()
	local camRef = workspace.CurrentCamera
	local halfVPY = camRef and camRef.ViewportSize.Y * 0.5
	local tanHalfFov = camRef and math.tan(math.rad(camRef.FieldOfView) * 0.5) or nil
	local frameNow = os.clock()
	local glowN = 0

	local all = SURVIVAL and RemotePlayers.all() or nil
	local alpha = hookState.alpha or 0

	for rig, data in pairs(ActiveESP) do
		local info = rigInfo(rig)
		if not rig.Parent then
			Targets.byUid[info.uid] = nil -- a proxy that lost its folder is rebuilt while its player is streamed
			removeESP(rig)
			continue
		end
		local rec = all and all[info.uid] or nil
		local s = rec and rec.s or nil
		if all then
			if not s or not s.pos then
				continue
			end
			-- the box rides the streamed position exactly like the game's own model
			local feet = (s.prevPos or s.pos):Lerp(s.pos, alpha)
			rig.CFrame = CFrame.new(feet * BLOCK + Vector3.new(0, 0.9 * BLOCK, 0))
		end
		if not info.src and frameNow >= (info.SrcAt or 0) then
			-- the Player / bot instance was not there yet when the box was built
			info.SrcAt = frameNow + 1
			info.src = getSource(info.uid)
		end

		local kind, name, hearts, bounty = displayInfo(rig)
		local isLocked = (LockedRig == rig and State.LockActive)
		local isBotLike = kind == "BOT" or kind == "DUMMY"
		local shouldShow = isLocked or (not info.isLocal and (not isBotLike or State.ShowBots))

		if not shouldShow then
			data.Highlight.Enabled = false
			data.Billboard.Enabled = false
			continue
		end

		-- the game's own name tag on this target
		local gameTag = nil
		if SURVIVAL then
			-- silhouette glow while the game is drawing the player, box glow otherwise
			local model = rec.entity and rec.entity.model or nil
			local shown = rec.shown == true and model ~= nil and model.Parent ~= nil and s.invisible ~= true
			data.Model, data.ModelShown = model, shown
			local glowTarget = shown and model or rig
			if data.Highlight.Adornee ~= glowTarget then
				data.Highlight.Adornee = glowTarget
			end
			if shown then
				gameTag = model:FindFirstChild("Nametag")
			end
		else
			local head = rig:FindFirstChild("Head")
			gameTag = head and head:FindFirstChild("Nametag") or nil
		end

		-- optionally hide the game's own nametag on targets we label (avoids duplicate name+hearts)
		if State.HideGameTags and gameTag and gameTag.Enabled then
			gameTag.Enabled = false
			hiddenTags[gameTag] = true
		end

		local anchor = rigAnchor(rig)
		if not anchor then
			continue
		end

		local dist = eye and math.floor((anchor.Position - eye).Magnitude) or nil

		if State.ShowText then
			if dist and dist > State.MaxTextDistance then
				data.Billboard.Enabled = false
			else
				data.Billboard.Enabled = true
				data.Billboard.Adornee = anchor

				-- world-proportional scaling (nameplate feel): clamped near + far
				if halfVPY and tanHalfFov and dist then
					-- wrap layout is designed 260x120 px ~= 3.6 studs tall at reference range
					local k = math.clamp(3.6 * halfVPY / (dist * tanHalfFov * 120), 0.3, 1.7)
					data.Billboard.Size = UDim2.fromOffset(math.floor(260 * k + 0.5), math.floor(120 * k + 0.5))
				end

				-- hearts (left flank, highest element)
				if type(hearts) == "number" and hearts > 0 then
					data.HeartIcon.Visible = true
					data.HeartsText.Text = tostring(hearts)
				else
					data.HeartIcon.Visible = false
					data.HeartsText.Text = ""
				end

				-- name (locked = gold; bounty = gold star prefix)
				local nameHex = isLocked and "#FFDC41" or "#F4F6FA"
				local nameLine = bounty and '<font color="#FFC850">✦</font> ' or ""
				data.NameLabel.Text = nameLine .. string.format('<font color="%s">%s</font>', nameHex, escapeRich(name))

				-- distance (green)
				data.DistLabel.Text = (isLocked and "» " or "") .. (dist and (tostring(dist) .. "m") or "?m")

				-- held item + armor: these rescans allocate (GetChildren, string.split),
				-- so they refresh at 10Hz per rig instead of every frame
				if frameNow >= (data.ScanAt or 0) then
					data.ScanAt = frameNow + 0.1
					local mainId, offId
					if SURVIVAL then
						-- "netherite_sword~g": the suffix marks an enchanted (glinting) item
						local held = rec.held
						mainId = type(held) == "string" and held:match("^[^~]+") or nil
						offId = (s.offName ~= nil and s.offName ~= "") and s.offName or nil
					else
						mainId, offId = scanRigItems(rig)
					end
					data.ItemLabel.Text = mainId and escapeRich(itemDisplayName(mainId) or prettyId(mainId)) or ""
					if data.LastMain ~= mainId then
						data.LastMain = mainId
						buildIcon(data.IconMain, mainId)
					end
					if data.LastOff ~= offId then
						data.LastOff = offId
						buildIcon(data.IconOff, offId)
					end
					data.MainSlot.Visible = data.IconMain.Visible
					data.OffSlot.Visible = data.IconOff.Visible

					-- armor icons, vertical right column (rebuilt only when the loadout changes)
					local slots, akey
					if State.ShowArmor then
						slots, akey = armorSlotsOf(armorCsv(info))
					end
					if slots then
						if data.ArmorKey ~= akey then
							data.ArmorKey = akey
							for i = 1, 4 do
								buildIcon(data.ArmorSlots[i], slots[i] and slots[i].id or nil)
							end
						end
					else
						data.ArmorKey = nil
						for i = 1, 4 do
							data.ArmorSlots[i].Visible = false
						end
					end
				end
			end
		else
			data.Billboard.Enabled = false
		end

		-- visibility priority: locked > bounty > players > bots; Roblox renders max ~31
		-- Highlights at once, so the cap keeps the most important ones glowing.
		-- The per-frame values ride on the rig's own ESP table (no per-frame entries).
		data.GlowTier = isLocked and 0 or (bounty and 1 or (kind == "PLAYER" and 2 or 3))
		data.GlowDist = dist or math.huge
		data.Kind, data.IsLocked, data.HasBounty = kind, isLocked, bounty
		glowN += 1
		glowQueue[glowN] = data
	end

	for i = #glowQueue, glowN + 1, -1 do
		glowQueue[i] = nil
	end
	table.sort(glowQueue, function(a, b)
		if a.GlowTier ~= b.GlowTier then
			return a.GlowTier < b.GlowTier
		end
		return a.GlowDist < b.GlowDist
	end)
	for i, data in ipairs(glowQueue) do
		data.Highlight.Enabled = i <= 30
		if i <= 30 then
			local baseColor = data.Kind == "PLAYER" and PLAYER_COLOR or (data.Kind == "DUMMY" and DUMMY_COLOR or BOT_COLOR)
			data.Highlight.FillColor = data.IsLocked and LOCK_COLOR or baseColor
			-- light fill so the rig itself always shows through; locked target pops
			data.Highlight.FillTransparency = data.IsLocked and 0.35 or 0.72
			data.Highlight.OutlineColor = data.HasBounty and BOUNTY_COLOR or WHITE
			data.Highlight.OutlineTransparency = data.HasBounty and 0 or 0.05
		end
	end

	-- rare drop ESP: pool-parked items (CFrame far below the map) are skipped
	for drop, data in pairs(ActiveDrops) do
		if not drop.Parent then
			removeDropESP(drop)
			continue
		end
		local pivot = drop:GetPivot()
		local glow = drop:FindFirstChild("RigESP_DropGlow")
		local info = drop:FindFirstChild("RigESP_DropInfo")
		if not camRef or pivot.Position.Y < -500 then
			if glow then
				glow.Enabled = false
			end
			if info then
				info.Enabled = false
			end
			continue
		end
		local d = (pivot.Position - eye).Magnitude
		local show = d <= 320
		if glow then
			glow.Enabled = show
		end
		if info then
			info.Enabled = show
			if show and halfVPY and tanHalfFov then
				local k = math.clamp(0.95 * halfVPY / (d * tanHalfFov * 30), 0.4, 1.4)
				info.Size = UDim2.fromOffset(math.floor(104 * k + 0.5), math.floor(30 * k + 0.5))
			end
		end
	end
end

-- the frame: every subsystem above, in order. Each one runs isolated: a single
-- error in one of them must not silently kill the ESP, the lock and the farm on
-- every following frame (that is exactly how a script "just stops working").
-- The failure is reported in the console (rate-limited) and kept on
-- getgenv().RigESP.HookState.lastError; HookState.frames counts live frames.
local frameErrAt = 0
local function guard(name, fn)
	local ok, err = pcall(fn)
	if not ok then
		-- the thread identity goes in the message: on executors with per-thread
		-- capabilities it says whether the frame ran with less access than load
		hookState.lastError = name .. ": " .. tostring(err) .. " [thread " .. tostring(getthreadidentity and getthreadidentity() or "?") .. "]"
		if os.clock() - frameErrAt > 2 then
			frameErrAt = os.clock()
			warn("[1HPK] " .. name .. " failed: " .. tostring(err))
		end
	end
end

hookState.loadIdentity = getthreadidentity and getthreadidentity() or nil
table.insert(Connections, RunService.RenderStepped:Connect(function()
	hookState.frames = (hookState.frames or 0) + 1
	if hookState.frames == 1 then
		hookState.frameIdentity = getthreadidentity and getthreadidentity() or nil
	end
	guard("targets", syncTargets)
	guard("lock", maintainLock)
	guard("combo", updateCombo)
	guard("farm", updateFarm)
	guard("elytra warning", updateElytraWarning)
	guard("patrol feed", feedPatrolDbg)
	guard("auto farm", updateAutoFarm)
	guard("inventory", updateInventoryAutomation)
	guard("drops", updateDropsAutomation)
	guard("vision", updateVision)
	guard("fov", updateFovCircle)
	guard("esp", renderEsp)
end))
end

refreshUI()

-- console API. RigESP.Toggle(id, v) / RigESP.Get(id) drive ANY element by its
-- id (toggle: v = true|false|nil = flip); ForceLock/Unlock/Acquire for the lock;
-- SetDebug(true) prints lock decisions to the console (F9).
getgenv().RigESP = {
	State = State,
	Handles = UI,
	Toggle = function(id, v)
		local h = UI[id]
		if tornDown or not h or type(h.Set) ~= "function" then
			return false, "no such element: " .. tostring(id)
		end
		if v == nil and type(h.Get) == "function" then
			v = not h:Get()
		end
		h:Set(v)
		return true
	end,
	Get = function(id)
		local h = UI[id]
		if h and type(h.Get) == "function" then
			return h:Get()
		end
		return nil
	end,
	ForceLock = function(rig)
		LockedRig = rig
		State.LockActive = rig ~= nil
		State.LockOnEnabled = true
		refreshUI()
	end,
	CurrentTarget = function()
		return LockedRig
	end,
	Unlock = function()
		LockedRig = nil
		State.LockActive = false
		refreshUI()
	end,
	Acquire = acquireTarget,
	HookState = hookState,
	Hits = function()
		return hitLog
	end, -- logged spear / attack / smash hits, newest last (see "Spear hit logger")
	Targets = Targets.byUid,
	EyePosition = eyePosition,
	SetDebug = function(v)
		State.Debug = v == true
	end,
}

-- Fast Fly governor ------------------------------------------------------------
-- Sustained glide boost. state.rocketTicks is CLIENT-ONLY (not in the State
-- remote packet), so topping it up gives firework-boost physics (a pull toward
-- lookVector * POWER) without using fireworks; below the target speed the
-- velocity is also blended toward the look direction. Double-Space arms it,
-- Space cancels the glide and pauses it, farm/patrol force it on while they fly.

local G = {
	on = true, -- armed on load; the Fast Fly toggle in the Misc tab controls it
	target = 1.6,
	blend = 0.25,
	rocketKeep = 20,
	cancelCount = 0,
	cancelTicks = 0, -- frames left to hold gliding off after a Space-cancel
	holdUntil = 0, -- os.clock() until which the autopilot forbids boosting (brake / slow flight)
	stats = { maxSpeed = 0, ticks = 0 },
	state = nil, -- the MovementController state table being boosted
	lastAge = -1,
	lastAgeAt = 0,
	prevReq = false,
	lastPressAt = 0,
	jumpConn = nil,
	conn = nil,
}
VelGov = G
getgenv().VelGov = G

-- Fallback state lookup for when the ESP half is unloaded (its camera hook is
-- what hands over the live state table every frame). Full-heap scan: only ever
-- reached from the staleness-gated path in the heartbeat, never per frame.
local function findState()
	local best, bestAge = nil, -1
	for _, v in getgc(true) do
		if type(v) == "table" and rawget(v, "hotbar") and rawget(v, "heldSlot") ~= nil
			and rawget(v, "gliding") ~= nil and rawget(v, "pos") then
			local a = rawget(v, "age") or -1
			if a > bestAge then best, bestAge = v, a end
		end
	end
	return best
end

local function stopGovernor()
	if G.jumpConn then
		G.jumpConn:Disconnect()
	end
	if G.conn then
		G.conn:Disconnect()
	end
	G.conn, G.jumpConn = nil, nil
	G.on = false
end
getgenv().VelGovStop = stopGovernor

G.jumpConn = UserInputService.JumpRequest:Connect(function()
	local now = os.clock()
	local isEdge = not G.prevReq
	G.prevReq = true
	if G.state and G.state.gliding then
		if G.state.glideTicks >= 15 then
			G.state.gliding = false
			govSetOn(false)
			G.cancelTicks = 12
			G.cancelCount += 1
		end
		return -- takeoff taps (glideTicks < 15) are part of the jump-jump
	end
	if isEdge then
		if now - G.lastPressAt < 0.4 then
			govSetOn(true) -- double-tap: arm the governor
		end
		G.lastPressAt = now
	end
end)

G.conn = RunService.Heartbeat:Connect(function()
	G.prevReq = false
	local live = hookState.state
	if live then
		G.state = live -- the ESP's camera hook hands over the live table every frame
	end
	if G.cancelTicks > 0 then
		G.cancelTicks -= 1
		if G.state then
			G.state.gliding = false
		end
	end
	if not G.on then
		return
	end
	if G.holdUntil and os.clock() < G.holdUntil then
		return -- the autopilot is braking or flying slow: no boost, no rocket top-up
	end
	local state = G.state
	if not live then
		-- no camera hook (ESP half unloaded): re-locate the table by heap scan
		-- only once it goes stale (age frozen for 2s = respawn/new table)
		if (not state or state.age == G.lastAge) and os.clock() - G.lastAgeAt > 2 then
			G.state = findState()
			G.lastAgeAt = os.clock()
			return
		end
	end
	if not state then
		return
	end
	G.lastAge, G.lastAgeAt = state.age, os.clock()
	if not state.gliding or state.dead or not state.vel then
		return
	end

	local speed = state.vel.Magnitude
	if speed > G.stats.maxSpeed then
		G.stats.maxSpeed = speed
	end
	G.stats.ticks += 1

	if G.stats.ticks % 10 == 0 then
		UI.GovStats:SetText("Speed: " .. string.format("%.2f", speed) .. " b/t")
	end

	if state.rocketTicks and state.rocketTicks < G.rocketKeep then
		state.rocketTicks = G.rocketKeep
	end
	if speed < G.target then
		local look = BlockWorld.lookVector(state.yaw, state.pitch) * G.target
		state.vel = state.vel:Lerp(look, G.blend)
	end
end)

-- Safe rejoin -------------------------------------------------------------------
-- Leaving while combat-tagged wipes the loot (Config.COMBAT_TAG.SECONDS = 15), so
-- every rejoin checks the tag first. getgenv().CombatTagged() = seconds left (0 = clear).

local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local PLACE_ID = game.PlaceId

local function secondsTagged()
	local untilT = LocalPlayer:GetAttribute("CombatTagUntil")
	if not untilT then
		return 0
	end
	local left = untilT - workspace:GetServerTimeNow()
	if left <= 0 then
		return 0
	end
	return math.ceil(left)
end
getgenv().CombatTagged = secondsTagged

-- Server hop: Roblox's plain Teleport() is free to drop you back in the instance
-- you just left, so the hop picks a different server from the public list and
-- joins it by id (the list endpoint Infinite Yield uses). Ascending order puts
-- the quietest servers first; the pick is random among the 10 quietest.
local HOP_POOL = 10
local function findOtherServer()
	local ok, body = pcall(function()
		return game:HttpGet(("https://games.roblox.com/v1/games/%d/servers/Public?sortOrder=Asc&limit=100&excludeFullGames=true"):format(PLACE_ID))
	end)
	if not ok or type(body) ~= "string" then
		return nil
	end
	local okDecode, data = pcall(function()
		return HttpService:JSONDecode(body)
	end)
	if not okDecode or type(data) ~= "table" or type(data.data) ~= "table" then
		return nil
	end
	local list = {}
	for _, server in ipairs(data.data) do
		if type(server) == "table" and type(server.id) == "string" and server.id ~= game.JobId and tonumber(server.playing) and tonumber(server.maxPlayers) and server.playing < server.maxPlayers then
			list[#list + 1] = { id = server.id, playing = server.playing }
		end
	end
	if #list == 0 then
		return nil
	end
	table.sort(list, function(a, b)
		if a.playing ~= b.playing then
			return a.playing < b.playing
		end
		return a.id < b.id
	end)
	return list[math.random(1, math.min(#list, HOP_POOL))].id
end

getgenv().SafeRejoin = function(sameServer)
	local left = secondsTagged()
	if left > 0 then
		warn("[SafeRejoin] REFUSED - combat log, " .. left .. "s left (leaving wipes loot)")
		return { ok = false, secondsLeft = left }
	end
	local target
	if sameServer == true then
		target = game.JobId ~= "" and game.JobId or nil
	else
		target = findOtherServer()
	end
	if not target then
		return { ok = false, reason = sameServer == true and "no server id" or "no other server" }
	end
	task.spawn(function()
		TeleportService:TeleportToPlaceInstance(PLACE_ID, target, LocalPlayer)
	end)
	return { ok = true }
end

-- teardown + boot -------------------------------------------------------------

-- everything this module put into getgenv(): cleared together, so no console
-- API is left pointing at a destroyed window or a stopped loop
local CONSOLE_KEYS = { "RigESP", "RigESP_Unload", "DropsAuto", "Patrol", "VelGov", "VelGovStop", "CombatTagged", "SafeRejoin", "AutoFarm" }

fullTeardown = function()
	tornDown = true
	stopGovernor()
	unloadAll()
	for _, key in ipairs(CONSOLE_KEYS) do
		getgenv()[key] = nil
	end
	-- an external probe (spear calibration) stops through this if it is running
	if getgenv().SpearCalibStop then
		pcall(getgenv().SpearCalibStop)
	end
end

pcall(function() SaveManager:LoadAutoloadConfig() end)
EZ:Notify({ Title = "1HPK", Content = "Rig suite loaded - RightShift to toggle", Type = "success", Duration = 4 })
