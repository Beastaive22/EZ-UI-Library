-- Game guard: this module only runs in its own game.
-- game.GameId is the universe id (10771047820), so every place in that
-- game matches. Anywhere else (autoexec, a shared hub, a wrong map
-- entry) it exits before touching anything.
if game.GameId ~= 10771047820 then return end

--[[
	StarLoop — chapter-aware farm for "Stolen Stars?" (EZ Hub)
	Built on EZ-UI-Library (https://github.com/Beastaive22/EZ-UI-Library)
	Executor: Potassium / sUNC

	The game runs every chapter on the SAME engine with per-chapter settings
	(Shared.Config.ChapterSettings.current): bench verb + words, shadow hands,
	flares, gravity… The script reads that table and adapts — labels follow
	the chapter's verbs (CHARGE / CLEAN / FORGE…), and chapter features
	switch on automatically (the Shadow Hand guard only exists where hands do).

	Auto Farm loop (RightShift opens the menu):
	  1. scan the RENDERED pile (Workspace.PileStars — the only view that
	     drops grabbed stars) and grab the densest cluster: one fresh batch
	     per fire — 13 ids with the Star Scoop equipped (the game's own
	     packet shape, paid in full by the server), paced around the
	     server's ~1.5s grab cooldown
	  2. deposit at the Place Basket once the bag can't fit another full
	     fire (SmartUnload) — fireproximityprompt empties it in one go
	  3. sit the bench (raw sit — the server's sit RemoteFunction must
	     return true) and stream the rub channel: the server polishes while
	     the rub window is open, so the dedicated rub engine keeps it open
	     ~100% of the time
	  4. leave through BenchController.leave(), then launch — bare remote
	     first (the game's own unseated path), beside-the-cannon prompt as
	     fallback — launching pays the worth of every star charged
	  5. repeat until the pile is at its last tenth, then teleport to the
	     buried special star and grab it (no exposure check) — chapter done

	Chapter extras (each its own toggle): Auto Dynamite (sticks fly
	remote-only while the scoop grabs — 40 stars/blast into the bag),
	Shadow Hand guard (aims + clicks to shine hands off before they steal
	the rare stars), Always Clean (bench never stops), Auto Crank (washer
	drum), HoldClick sim, Auto-buy upgrades (run + bench tabs).
	Every feature defaults OFF.

	Info hooks (callable any time, e.g. from an MCP probe):
	  getgenv().NSINFO()               bag / money / pile / phase / clean / dyn
	  getgenv().NSBUY("GrabAmount")    buy the next level of an upgrade
	  getgenv().NSSTART()              flip Auto Farm on programmatically
	  getgenv().NSFIRES()              per-grab-packet yield log
	  getgenv().NSDYN()                per-dynamite-blast yield log
	  getgenv().__NS_EZ_DESTROY()      stop everything and close the window
]]

print("[NS-EZ] starting")
if getgenv().__NS_EZ_LOADED then
	pcall(function() getgenv().__NS_EZ_DESTROY() end)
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
SaveManager:Bind(EZ, "CleanTheStarsConfigs")
ThemeManager:Bind(EZ, { File = "CleanTheStars_Theme.txt" })
ThemeManager:LoadSaved() -- apply saved theme before the window builds: no colour flash
for name, tbl in EZ.Themes do
	ThemeManager:AddTheme(name, tbl)
end

----------------------------------------------------------------
-- Game access
----------------------------------------------------------------
local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local VirtualUser = game:GetService("VirtualUser")
local lp = Players.LocalPlayer

local PLC = require(game.ReplicatedStorage.ChapterClient.Controllers.PileController)
local BenchCtrl = require(game.ReplicatedStorage.ChapterClient.Controllers.BenchController)
local GC = require(game.ReplicatedStorage.ChapterClient.Controllers.GrabController)
local RU = require(game.ReplicatedStorage.Shared.Config.RunUpgrades)

-- Chapter awareness: every chapter runs on the same engine with its own
-- settings (bench verb + words, shadow hands, flares). Labels and features
-- adapt from this one table.
local CS = require(game.ReplicatedStorage.Shared.Config.ChapterSettings).current
local WORDS = CS.Words or {}
local CHAPTER = CS.Number or 1

-- bench verb -> -ING phase label ("charge" -> CHARGING, "forge" -> FORGING)
local function verbIng()
	local v = ((WORDS.verb or "clean") .. ""):lower()
	if v:sub(-1) == "e" then
		v = v:sub(1, -2)
	end
	return v:upper() .. "ING"
end

local netRoot = game.ReplicatedStorage.Packages._Index["leifstout_networker@0.3.1"].networker._remotes
local GatherEvent = netRoot.GatherService.RemoteEvent
local PileFunction = netRoot.PileService.RemoteFunction
local ShopFunction = netRoot.ShopService.RemoteFunction
local BenchRemote = netRoot.BenchService.RemoteEvent
local BenchFunction = netRoot.BenchService.RemoteFunction
local MachineRemote = netRoot.MachineService.RemoteEvent
local MachineFunction = netRoot.MachineService.RemoteFunction

-- Pile size and the North Star bury point come from the game's own config
local PILE_START = 10000
local BURY_AT = 1000
pcall(function()
	local S = require(game.ReplicatedStorage.Shared.Config.Stars)
	if type(S.Pile) == "table" and type(S.Pile.Count) == "number" then
		PILE_START = S.Pile.Count
	end
	if type(S.NorthStar) == "table" and type(S.NorthStar.Last) == "number" then
		BURY_AT = math.floor(PILE_START * S.NorthStar.Last)
	end
end)

local basket = Workspace:FindFirstChild("Map") and Workspace.Map:FindFirstChild("Workshop") and Workspace.Map.Workshop:FindFirstChild("PlaceBasket")
local unloadBin = basket and basket:FindFirstChild("Bin")
local unloadPrompt = unloadBin and unloadBin:FindFirstChild("StarLoopPrompt")

----------------------------------------------------------------
-- State
----------------------------------------------------------------
local Running = true
local Conns = {}
local log -- the Activity log on the Farm tab
local farmToggle -- the Auto Farm toggle handle (assigned when the UI builds)
local lblStatus -- the farm status label on the Stats tab (assigned when the UI builds)

local function track(conn)
	Conns[#Conns + 1] = conn
	return conn
end

local cfg = {
	autoGrab = false,
	smartUnload = true,
	holdClick = false,
	grabDelay = 1.6, -- base fire spacing; the server's ~1.5s grab cooldown is the floor
	autoBuy = true, -- smart priority ladder (items + upgrades, not cheapest-first)
	buyTarget = "GrabAmount",
	cleanWithFarm = true, -- after each deposit, clean + launch until the money target
	cleanSeconds = 5, -- smart clean: rub for up to this long or until the queue empties
	alwaysClean = false, -- separate feature: rub + launch nonstop, no target
	autoCrank = false, -- washer drum: teleport to it, load the bag, crank nonstop
	autoDynamite = false, -- throw dynamite at the grab target on cooldown while scooping
	shadowGuard = CS.ShadowHands == true, -- shine hands off before they steal rare stars
}

-- forward declarations (assigned when the UI builds, used by loops above)
local upgDropdown
local buildUpgDict
local cleanStateLabel
local worthBox
local worthLabel
local worthLabel2
local payoutLabel
local cleanQueue -- defined in the bench section; used by the farm loop
local benchState -- defined in the bench section; used by the ladder's owned checks

-- bench prompts
local cannonBin = Workspace:FindFirstChild("Map")
	and Workspace.Map:FindFirstChild("Workshop")
	and Workspace.Map.Workshop:FindFirstChild("Cannon")
	and Workspace.Map.Workshop.Cannon:FindFirstChild("Bin")

-- computed stats the Stats tab reads every refresh
local stats = {
	phase = "—",
	lastGrab = "—",
	rate = 0,
	etaMin = 0,
	fired = 0,
	accepted = 0,
}

local grabToken = 0 -- invalidates the running farm loop when toggled off

-- Per-fire yield log: every grab packet records what the server actually paid
-- out (sent vs picked up), the bag room it had, and where the grab happened.
-- Kept in a ring buffer for analysis; each fire also prints to the Activity log.
local fireLog = {}
local FIRE_LOG_MAX = 120
local fireAvg = { n = 0, stars = 0 }

-- Dynamite throw log: blasts are remote-only (the server checks ownership, not
-- the held tool), so they fly while the scoop keeps grabbing. The stars rain
-- into the bag staggered over ~3s, so each throw's yield is measured async.
local dynLast = 0
local dynStats = { thrown = 0, lastBlast = 0, bought = false }
local dynLog = {}

-- Shadow hand guard stats (chapters with hands)
local guardStats = { hits = 0, lastSeen = "—" }

----------------------------------------------------------------
-- Helpers
----------------------------------------------------------------
-- Farm phase shown on the Stats tab (SCOOPING / DEPOSITING / CLEANING / …)
local function setState(text)
	stats.phase = text
	if lblStatus then
		pcall(function() lblStatus:Set("Status: " .. text) end)
	end
end

local function rootPart()
	local char = lp.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not (char and hum and hum.Health > 0) then
		return nil
	end
	return char:FindFirstChild("HumanoidRootPart")
end

local function bagCount()
	local n = 0
	for _ in pairs(GC.bag) do
		n += 1
	end
	return n
end

local function bagSize()
	local s = GC.stats
	if type(s) == "table" and type(s.BagSize) == "number" then
		return s.BagSize
	end
	return lp:GetAttribute("BagSize") or 10
end

-- Batch size per grab fire, tool-aware (controlled tests, 2026-12-02): the
-- tool NAME in the 4th arg selects the server's rules — with "StarScoop" the
-- server pays the full 13-id packet the game client itself sends (20- and
-- 40-id arrays still cap at 13), while a nil arg caps at the hand's
-- GC.stats.Amount. Pacing also respects the server's ~1.5s per-player grab
-- cooldown (the client's GC.stats.Cooldown value is fiction).
local function perFire()
	if lp:GetAttribute("Holding") == "StarScoop" then
		return 13
	end
	local s = GC.stats
	if type(s) == "table" and type(s.Amount) == "number" and s.Amount >= 1 then
		return math.floor(s.Amount)
	end
	return 1
end

-- Server-truth pile total + north id from a fresh snapshot
local function pileSnapshot(limit)
	local ok, snap = pcall(function()
		return PileFunction:InvokeServer("snapshot")
	end)
	if not ok or type(snap) ~= "table" or typeof(snap.stacks) ~= "buffer" then
		return {}, -1, nil
	end
	local stacks = snap.stacks
	local len = buffer.len(stacks)
	local off = 0
	local ids = {}
	local total = 0
	local cap = limit or 500
	while off < len do
		local cnt = buffer.readu8(stacks, off)
		off += 1
		for _ = 1, cnt do
			local id = buffer.readu16(stacks, off)
			off += 2
			total += 1
			if #ids < cap then
				ids[#ids + 1] = id
			end
		end
	end
	local north = type(snap.north) == "number" and snap.north or nil
	return ids, total, north
end

local function pileTotal()
	local _, total = pileSnapshot(0)
	return total
end

local function teleport(pos)
	local root = rootPart()
	if root then
		root.CFrame = CFrame.new(pos + Vector3.new(0, 2.5, 0))
	end
end

-- Aim the camera at a world position (the game's grab raycasts from the
-- camera through the mouse position)
local function aimCamera(pos)
	local cam = Workspace.CurrentCamera
	if cam and rootPart() then
		local from = pos + Vector3.new(0, 4, 8)
		cam.CFrame = CFrame.new(from, pos)
	end
end

local function unloadBag()
	if not (unloadBin and unloadPrompt) then
		if log then log:Warn("Place Basket prompt not found — cannot unload") end
		task.wait(2)
		return false
	end
	local root = rootPart()
	if root then
		root.CFrame = CFrame.new(unloadBin:GetPivot().Position + Vector3.new(0, 3, 0))
	end
	task.wait(0.15)
	fireproximityprompt(unloadPrompt :: ProximityPrompt)
	task.wait(0.35)
	return true
end

-- LIVE star targeting: the rendered pile at Workspace.PileStars is the only
-- view that drops grabbed stars (the client's PileController keeps poses for
-- long-dead ids, which is why PLC-based batches processed only 0-4 stars).
-- One Model per live star with Star=<id> and Kind attributes and its real
-- position. Buried stars have no model — those need the snapshot ids.
local function liveStars()
	local folder = Workspace:FindFirstChild("PileStars")
	if not folder then
		return nil
	end
	local stars = {}
	for _, m in ipairs(folder:GetChildren()) do
		local id = m:GetAttribute("Star")
		if type(id) == "number" then
			stars[#stars + 1] = { id = id, pos = m:GetPivot().Position }
		end
	end
	return stars
end

-- Nearest live pile star's position (fresh view; PLC positions go stale)
local function livePilePos()
	local stars = liveStars()
	if not stars or #stars == 0 then
		return nil
	end
	local root = rootPart()
	local best, bestD
	for _, s in ipairs(stars) do
		local d = root and (s.pos - root.Position).Magnitude or 0
		if best == nil or d < bestD then
			best, bestD = s.pos, d
		end
	end
	return best
end

-- Grab batch around the densest live cluster:
--   coarse pass: the densest 10-stud cell widened to its 3x3x3 neighbourhood
--   (a spread-out late pile still yields candidates instead of stalling)
--   fine pass: anchor = the star with the most neighbours within 9 studs
--   (server reach is 14; 9 + teleport jitter stays inside it), batch = its
--   closest stars.
local function modelBatch(pf)
	local stars = liveStars()
	if not stars or #stars < pf then
		return nil
	end
	local cells, bestCell, bestN = {}, nil, 0
	for _, s in ipairs(stars) do
		local x, y, z = math.floor(s.pos.X / 10), math.floor(s.pos.Y / 10), math.floor(s.pos.Z / 10)
		local key = x .. "_" .. y .. "_" .. z
		local c = cells[key]
		if not c then
			c = { n = 0, x = x, y = y, z = z }
			cells[key] = c
		end
		c.n += 1
		if c.n > bestN then
			bestCell, bestN = c, c.n
		end
	end
	local pool = {}
	if bestCell then
		for _, s in ipairs(stars) do
			if math.abs(math.floor(s.pos.X / 10) - bestCell.x) <= 1
				and math.abs(math.floor(s.pos.Y / 10) - bestCell.y) <= 1
				and math.abs(math.floor(s.pos.Z / 10) - bestCell.z) <= 1 then
				pool[#pool + 1] = s
			end
		end
	end
	if #pool < pf then
		pool = stars -- too spread for one cell: search the whole pile
	end
	-- evaluate up to 60 candidate anchors so a truly dense pocket wins over
	-- the first star that happens to have pf neighbours
	local best, bestNear = nil, nil
	local checked = 0
	for _, a in ipairs(pool) do
		local near = {}
		for _, s in ipairs(pool) do
			if (s.pos - a.pos).Magnitude < 9 then
				near[#near + 1] = s
			end
		end
		if bestNear == nil or #near > #bestNear then
			best, bestNear = a, near
		end
		checked += 1
		if #bestNear >= pf + 6 or checked >= 60 then
			break
		end
	end
	if not bestNear or #bestNear < pf then
		return nil
	end
	table.sort(bestNear, function(a, b)
		return (a.pos - best.pos).Magnitude < (b.pos - best.pos).Magnitude
	end)
	local ids = {}
	for i = 1, pf do
		ids[i] = bestNear[i].id
	end
	return {
		pos = best.pos,
		ids = ids,
	}
end

----------------------------------------------------------------
-- Farm loop (Auto Farm)
----------------------------------------------------------------
local function farmLoop(token)
	local window = { t = os.clock(), n = 0 }
	local delay = cfg.grabDelay
	local seq = 400000

	while Running and cfg.autoGrab and token == grabToken do
		if Workspace:GetAttribute("RunState") ~= "Playing" then
			if log then log:Warn("RunState is no longer Playing — auto farm stopping") end
			break
		end
		local root = rootPart()
		if not root then
			task.wait(0.5)
			continue
		end

		local _, total, north = pileSnapshot(0)
		if total < 0 then
			task.wait(1)
			continue
		end

		-- North Star buried -> win
		if total <= BURY_AT or north ~= nil then
			setState("SPECIAL STAR PHASE")
			if log then log:Success(("pile at %d — %s phase!"):format(total, WORDS.Special or "North Star")) end
			EZ:Notify({ Title = (WORDS.Special or "North Star") .. "!", Content = "Pile at " .. total .. " — going for it", Type = "success" })
			local announced = false
			local waited = 0
			while Running and cfg.autoGrab and token == grabToken and waited < 90 do
				if Workspace:GetAttribute("RunState") ~= "Playing" then
					break
				end
				local _, _, n2 = pileSnapshot(0)
				if type(n2) == "number" then
					local cf = PLC.cframe(n2)
					if cf then
						teleport(cf.Position)
						task.wait(0.15)
						seq += 1
						GatherEvent:FireServer("grab", seq, { n2 }, nil)
						stats.lastGrab = "North Star!"
						if not announced then
							if log then log:Success("grabbed the " .. (WORDS.Special or "North Star") .. " — ending should play") end
							EZ:Notify({ Title = (WORDS.Special or "NORTH STAR") .. " FOUND", Content = ("Chapter %d complete!"):format(CHAPTER), Type = "success" })
							announced = true
						end
						task.wait(1)
					else
						task.wait(0.5)
					end
				else
					task.wait(0.5)
				end
				waited += 0.5
				if lp:GetAttribute("Cutscene") ~= nil then
					break
				end
			end
			break -- run is over
		end

		-- STEPS 2-5: deposit + clean + launch once the bag can't fit another
		-- full fire plus its spread extras (SmartUnload off = deposit after
		-- every fire). The old "bag >= size - 2" trigger alone could stall
		-- forever when one fire needed more slots than the headroom had left.
		local pf = perFire()
		local bag = bagCount()
		local size = bagSize()
		local wantDeposit = bag > 0 and (not cfg.smartUnload or size - bag - 2 < pf + 5)
		if wantDeposit then
			setState("DEPOSITING STARS")
			stats.lastGrab = "depositing…"
			local okDep, errDep = pcall(function()
				-- STEP 2: deposit — verify it actually empties the bag,
				-- retry up to 3 times
				local bagBefore = bagCount()
				for attempt = 1, 3 do
					unloadBag()
					task.wait(0.4)
					if bagCount() < bagBefore - 2 then
						break
					end
					if log and attempt < 3 then
						log:Warn(("deposit attempt %d did not empty the bag — retrying"):format(attempt))
					end
				end
				if bagCount() > 3 and log then
					log:Error("deposit failed after 3 attempts — bag still has " .. bagCount() .. " stars")
				end
				stats.lastGrab = "deposited"
				if cfg.cleanWithFarm then
					-- STEP 3+4: sit the bench (raw sit), rub <= cleanSeconds
					-- or until the queue empties
					cleanQueue(cfg.cleanSeconds)
					-- STEP 5: leave the bench properly, then "LAUNCH"
					pcall(function()
						BenchCtrl.leave()
					end)
					task.wait(0.2)
					launchCannon()
				end
			end)
			if not okDep and log then
				log:Error("deposit/clean error: " .. tostring(errDep))
			end
			continue
		end

		-- STEP 1: one fresh batch per fire — the rendered pile is the only
		-- view that drops grabbed stars, so every fire rescans it
		setState("SCOOPING STARS")
		local mb = modelBatch(pf)
		if mb == nil then
			task.wait(0.4)
			continue
		end
		-- guaranteed >=1.5-stud move per fire (the server rejects grabs from
		-- an unchanged position); the batch is already within 9 studs of the
		-- anchor, so this stays inside the 14-stud reach
		local ang = math.random() * math.pi * 2
		local r = 1.5 + math.random() * 1.5
		teleport(mb.pos + Vector3.new(math.cos(ang) * r, math.random(), math.sin(ang) * r))
		task.wait(0.2)
		seq += 1
		local p0 = pileTotal()
		-- the tool arg selects the server rules: "StarScoop" pays the full
		-- 13-id packet, nil caps at the hand's amount
		local held = lp:GetAttribute("Holding")
		GatherEvent:FireServer("grab", seq, mb.ids, (type(held) == "string" and held ~= "Hand") and held or nil)
		stats.fired += 1
		task.wait(math.max(0.02, delay - 0.14))
		local gained = math.max(0, p0 - pileTotal())
		if gained > 0 then
			stats.accepted += 1
		end
		window.n += gained
		stats.lastGrab = ("%d/%d landed"):format(gained, pf)
		-- per-fire yield log
		fireLog[#fireLog + 1] = {
			sent = pf,
			got = gained,
			room = size - bagCount(),
			x = math.floor(mb.pos.X),
			z = math.floor(mb.pos.Z),
		}
		if #fireLog > FIRE_LOG_MAX then
			table.remove(fireLog, 1)
		end
		fireAvg.n += 1
		fireAvg.stars += gained
		stats.avgFire = fireAvg.stars / fireAvg.n
		if log then
			log:Print(("grab %d/%d · bag %d/%d · @%d,%d"):format(gained, pf, bagCount(), size, math.floor(mb.pos.X), math.floor(mb.pos.Z)), Color3.fromHex("7FD1A0"))
		end
		-- adaptive pace inside the server's ~1.5s grab cooldown: full batches
		-- landing -> ease toward the floor; starved batches -> back off
		if gained >= pf - 1 then
			delay = math.max(math.max(1.55, cfg.grabDelay - 0.1), delay - 0.04)
		else
			delay = math.min(cfg.grabDelay + 0.6, delay + 0.15)
		end

		-- Auto Dynamite: one stick = up to 40 stars straight into the bag, 4s
		-- per throw, no equip change and no teleport (the server checks
		-- ownership, not the held tool — the scoop keeps grabbing throughout).
		if cfg.autoDynamite and os.clock() - dynLast >= 4.6 and size - bagCount() >= 45 then
			local owned = false
			pcall(function()
				owned = GC.hasTool("Dynamite") == true
			end)
			if not owned then
				if (lp:GetAttribute("Stardust") or 0) >= 2000 then
					local ok = pcall(function()
						return ShopFunction:InvokeServer("buyItem", "Dynamite")
					end)
					dynStats.bought = ok
					if ok and log then
						log:Success("bought Dynamite (2000 sd) — blasting from now on")
					end
				end
			else
				dynLast = os.clock()
				seq += 1
				local pBlast = pileTotal()
				GatherEvent:FireServer("throw", seq, mb.pos)
				dynStats.thrown += 1
				if log then
					log:Print(("dynamite thrown · bag room %d"):format(size - bagCount()), Color3.fromHex("F2A65A"))
				end
				-- the rain lands staggered over ~3s; measure it async (the
				-- window's delta also counts concurrent grab fires)
				task.spawn(function()
					task.wait(2.8)
					local got = math.max(0, pBlast - pileTotal())
					dynStats.lastBlast = got
					dynLog[#dynLog + 1] = got
					if #dynLog > 60 then
						table.remove(dynLog, 1)
					end
				end)
			end
		end

		-- rate bookkeeping
		local now = os.clock()
		if now - window.t >= 10 then
			stats.rate = window.n / (now - window.t)
			stats.etaMin = math.max(0, (pileTotal() - BURY_AT) / math.max(stats.rate, 0.1) / 60)
			window.t = now
			window.n = 0
		end
	end

	if token == grabToken and farmToggle then
		cfg.autoGrab = false
		setState("IDLE")
		farmToggle:Set(false, true) -- silent: the loop stopped on its own
	end
	if log then
		log:Print(("auto farm stopped — %d fires, %d landed"):format(stats.fired, stats.accepted), Color3.fromHex("9ECBFF"))
	end
end

local function startFarm()
	grabToken += 1
	task.spawn(farmLoop, grabToken)
end

----------------------------------------------------------------
-- Upgrades (buy next level)
----------------------------------------------------------------
local function upgradeRows()
	local rows = {}
	for _, tile in ipairs(RU.Tiles) do
		for _, up in ipairs(tile.Upgrades) do
			local lvl = lp:GetAttribute(RU.attribute(up.Id)) or 0
			rows[#rows + 1] = {
				id = up.Id,
				name = up.Name or up.Id,
				level = lvl,
				value = RU.value(up, lvl),
				nextCost = RU.price(up, lvl),
				max = RU.maxLevel(up),
			}
		end
	end
	-- bench-side upgrades from the chapter settings share ids with
	-- RunUpgrades tiles (CleanAmount etc.) — only add the ones RU doesn't
	-- already cover
	local seen = {}
	for _, r in ipairs(rows) do
		seen[r.id] = true
	end
	for id, info in pairs(CS.Upgrades or {}) do
		if not seen[id] then
			local lvl = lp:GetAttribute("Upgrade" .. id) or 0
			rows[#rows + 1] = {
				id = id,
				name = info.Name or id,
				level = lvl,
				value = "?",
				nextCost = nil,
				max = "?",
				bench = true,
			}
		end
	end
	return rows
end

local function buyUpgrade(id)
	local ok, res = pcall(function()
		return ShopFunction:InvokeServer("buyUpgrade", id)
	end)
	if ok then
		if log then log:Success("bought " .. tostring(id)) end
		EZ:Notify({ Title = "Upgrade bought", Content = tostring(id), Type = "success" })
		task.delay(0.5, function()
			pcall(function() upgDropdown:Refresh(buildUpgDict()) end)
		end)
	else
		if log then log:Error("buy failed: " .. tostring(res)) end
	end
	return ok, res
end

getgenv().NSBUY = buyUpgrade

----------------------------------------------------------------
-- Smart auto-upgrades: a priority LADDER, not cheapest-first. Walk
-- top-down and buy the first entry that is affordable and not owned —
-- the first polisher multiplies the money rate, grab upgrades multiply
-- intake, bags cut deposit trips, pickup tools multiply the pile drain.
-- The first unaffordable step blocks everything below it on purpose.
----------------------------------------------------------------
local MARKET_BY_ID = {}
local MARKET_RANK = {}
-- self-healing: if the fill failed at load (transient), the next lookup
-- retries it — an empty table must never mean "everything is owned"
local function marketItem(id)
	if next(MARKET_BY_ID) == nil then
		pcall(function()
			for _, it in ipairs(require(game.ReplicatedStorage.Shared.Config.Market).List) do
				MARKET_BY_ID[it.Id] = it
				if type(it.Order) == "number" then
					MARKET_RANK[it.Id] = it.Order
				end
			end
		end)
	end
	return MARKET_BY_ID[id]
end

local BUY_ORDER = {
	{ item = "SoftCloth" },     -- 1 sd — first polisher: bench rate IS the money rate
	{ item = "StarJar" },       -- 35 — bag 10 deposits after nearly every fire
	{ upgrade = "GrabAmount" }, -- stars per fire
	{ upgrade = "GrabSpeed" },
	{ item = "MoonbeamBrush" }, -- 100 — polisher tier 2
	{ upgrade = "GrabAmount" },
	{ item = "CometSponge" },   -- 300 — polisher tier 3
	{ item = "StarScoop" },     -- 300 — 13 per fire instead of 3
	{ upgrade = "GrabSpeed" },
	{ item = "CometSatchel" },  -- 250 — bag 125
	{ item = "StarBuffer" },    -- 800 — 3 stars at once
	{ upgrade = "GrabAmount" },
	{ item = "MoonCrate" },     -- 1600 — bag 250
	{ item = "Dynamite" },      -- 2000 — 40 stars per blast
	{ upgrade = "GrabSpeed" },
	{ item = "GalaxyPolisher" }, -- 3500 — 8 stars at once
	{ item = "NebulaPack" },    -- 4000 — bag 500
	{ item = "StarVacuum" },    -- 2500
}

-- do we already have this market item (or better)?
local function ownedItem(id)
	local it = marketItem(id)
	if not it then
		return true -- unknown id: never buy blind
	end
	if it.Kind == "Bag" then
		return (bagSize() or 0) >= (it.Holds or math.huge)
	end
	if it.Kind == "Polisher" then
		-- the equipped bench tool's ladder rank tells us how far we are
		local st = benchState()
		local curRank = (st and st.tool and MARKET_RANK[st.tool]) or 0
		return curRank >= (MARKET_RANK[id] or 0)
	end
	if it.Kind == "Tool" then
		local ok, has = pcall(function()
			return GC.hasTool(id)
		end)
		return ok and has == true
	end
	return true
end

-- one purchase per sweep: the first affordable, not-owned ladder step
local ladderState = { last = "—", blocked = "—" }
local function buyStep()
	local money = lp:GetAttribute("Stardust") or 0
	for _, step in ipairs(BUY_ORDER) do
		if step.item then
			if not ownedItem(step.item) then
				local it = marketItem(step.item)
				local price = it and it.Price
				ladderState.last = "item " .. step.item
				if price and money >= price then
					local ok, res = pcall(function()
						return ShopFunction:InvokeServer("buyItem", step.item)
					end)
					if ok and res == true then
						if log then
							log:Success(("bought %s (%d sd) — priority ladder"):format(step.item, price))
						end
						EZ:Notify({ Title = "Auto-upgrades", Content = "Bought " .. step.item, Type = "success" })
						task.delay(0.5, function()
							pcall(function() upgDropdown:Refresh(buildUpgDict()) end)
						end)
					else
						ladderState.blocked = step.item .. " rejected: " .. tostring(res)
						if log then
							log:Warn(("buy %s rejected (%s) — will retry"):format(step.item, tostring(res)))
						end
					end
				else
					ladderState.blocked = ("%s costs %s (have %d)"):format(step.item, tostring(price), money)
				end
				return -- the ladder waits here until this step clears
			end
		else
			for _, r in ipairs(upgradeRows()) do
				if r.id == step.upgrade and r.nextCost ~= nil and r.level < r.max then
					ladderState.last = "upgrade " .. step.upgrade
					if money >= r.nextCost then
						local ok, res = pcall(function()
							return ShopFunction:InvokeServer("buyUpgrade", step.upgrade)
						end)
						if ok and res == true then
							if log then
								log:Success(("upgraded %s to lvl %d (%d sd) — priority ladder"):format(step.upgrade, r.level + 1, r.nextCost))
							end
							EZ:Notify({ Title = "Auto-upgrades", Content = step.upgrade .. " lvl " .. (r.level + 1), Type = "success" })
							task.delay(0.5, function()
								pcall(function() upgDropdown:Refresh(buildUpgDict()) end)
							end)
						else
							ladderState.blocked = step.upgrade .. " rejected: " .. tostring(res)
							if log then
								log:Warn(("upgrade %s rejected (%s) — will retry"):format(step.upgrade, tostring(res)))
							end
						end
					else
						ladderState.blocked = ("%s lvl %d costs %d (have %d)"):format(step.upgrade, r.level + 1, r.nextCost, money)
					end
					return -- blocked at this rung until it is affordable
				end
			end
		end
	end
	ladderState.blocked = "—"
end

----------------------------------------------------------------
-- Bench cleaning (the money step)
-- sit -> place (bag -> bench queue) -> rub stream (server-side polish)
-- -> launch (cannon pays the worth of every cleaned star)
--
-- TWO features:
--   * cleanWithFarm — part of the auto farm loop: after every deposit the
--     farm rubs + launches until it earned the money target (or the queue
--     is empty). This is where the money comes from.
--   * alwaysClean — separate toggle: cleaning NEVER stops. Rubs whenever
--     there are pending stars, keeps the queue fed from the bag, launches
--     as stars accumulate. No money target.
----------------------------------------------------------------
local KIND_WORTH = { Clean = 1, Gold = 3, Diamond = 7, Rainbow = 15 }
pcall(function()
	local w = require(game.ReplicatedStorage.Shared.Config.Stars).worth
	if type(w) == "table" then
		for k, v in pairs(w) do
			if type(v) == "number" then
				KIND_WORTH[k] = v
			end
		end
	end
end)
local cleanStats = {
	pending = 0,
	cleaned = 0,
	lastLaunch = "—",
	lastPerStar = "—",
	polishing = "—",
	totalEarned = 0,
	totalLaunched = 0,
	cleanEarned = "—", -- earned by the farm's clean phase last cycle
}

benchState = function()
	local ok, s = pcall(function()
		return BenchFunction:InvokeServer("getState")
	end)
	return ok and type(s) == "table" and s or nil
end

local function mapCount(m)
	local n = 0
	for _ in pairs(m) do
		n += 1
	end
	return n
end

local function firePromptIn(parent)
	local prompt = parent and parent:FindFirstChild("StarLoopPrompt")
	if prompt then
		fireproximityprompt(prompt)
		return true
	end
	return false
end

-- fire the cannon and record the payout
local function launchCannon()
	setState("LAUNCHING STARS")
	local st = benchState()
	-- `cleaned` holds the stars cleaned since the last launch — exactly what
	-- the launch pays out (and it resets once the cannon fires)
	local cleanedBefore = st and mapCount(st.cleaned or {}) or 0
	local moneyBefore = lp:GetAttribute("Stardust") or 0
	-- attempt 1: the bare remote — the game's own client fires "launch"
	-- directly when unseated, no reach involved
	BenchRemote:FireServer("launch")
	task.wait(1.2)
	local st2 = benchState()
	local cleanedAfter = st2 and mapCount(st2.cleaned or {}) or cleanedBefore
	local gained = math.max(0, (lp:GetAttribute("Stardust") or 0) - moneyBefore)
	-- attempt 2: the machine prompt, fired from BESIDE the cannon — the
	-- cannon prompt is reach-gated like the washer drum (MaxActivation
	-- Distance 9), so the fallback walks up to it first
	local launchedN = math.max(0, cleanedBefore - cleanedAfter)
	if launchedN == 0 and cleanedBefore > 0 then
		local root = rootPart()
		if root and cannonBin then
			root.CFrame = CFrame.new(cannonBin:GetPivot().Position + Vector3.new(0, 2.5, 0))
			task.wait(0.25)
		end
		pcall(function()
			BenchCtrl.leave()
		end)
		task.wait(0.2)
		firePromptIn(cannonBin)
		task.wait(1)
		local st3 = benchState()
		cleanedAfter = st3 and mapCount(st3.cleaned or {}) or cleanedBefore
		launchedN = math.max(0, cleanedBefore - cleanedAfter)
		gained = math.max(0, (lp:GetAttribute("Stardust") or 0) - moneyBefore)
		if launchedN > 0 and log then
			log:Warn("cannon needed the prompt fallback")
		end
	end
	-- the launch DRAINS `cleaned` (before - after); both attempts are
	-- measured above
	if launchedN > 0 then
		cleanStats.cleaned += launchedN
		cleanStats.lastLaunch = ("+%d sd / %d stars"):format(gained, launchedN)
		cleanStats.lastPerStar = ("%.2f sd/star"):format(gained / launchedN)
		cleanStats.totalEarned += gained
		cleanStats.totalLaunched += launchedN
		if log then
			log:Success(("launched %d stars -> +%d stardust (%s)"):format(launchedN, gained, cleanStats.lastPerStar))
		end
	end
	return launchedN, gained
end

-- Start a bench session through the RAW remote. The server's "sit" is a
-- RemoteFunction that must RETURN true — only then does it hand out the
-- session that makes "rub" fires polish. Firing the cradle prompt runs the
-- same fetch but silently early-outs on client seat state / busy flags,
-- which is why the clean phase used to sit stuck on the prompt doing
-- nothing. Teleport to each cradle (nearest first) and sit until one
-- accepts. The session survives teleports, so the farm keeps grabbing while
-- it polishes.
local function sitBench()
	local workshop = Workspace:FindFirstChild("Map") and Workspace.Map:FindFirstChild("Workshop")
	local root = rootPart()
	if not (workshop and root) then
		return false
	end
	local order = {}
	for i = 1, 4 do
		local cradle = workshop:FindFirstChild("Bench" .. i)
		cradle = cradle and cradle:FindFirstChild("Cradle")
		if cradle then
			order[#order + 1] = { i = i, dist = (cradle:GetPivot().Position - root.Position).Magnitude }
		end
	end
	table.sort(order, function(a, b)
		return a.dist < b.dist
	end)
	for _, entry in ipairs(order) do
		local bench = workshop:FindFirstChild("Bench" .. entry.i)
		local cradle = bench and bench:FindFirstChild("Cradle")
		if cradle then
			root.CFrame = CFrame.new(cradle:GetPivot().Position + Vector3.new(0, 2.5, 0))
			task.wait(0.25) -- the server sees the new position within ~120ms
			local ok, res = pcall(function()
				return BenchFunction:InvokeServer("sit", entry.i)
			end)
			if ok and res == true then
				return true
			end
		end
	end
	return false
end

-- THE RUB ENGINE — the only component that fires "rub". It never fetches
-- state, never waits on anything, and keeps the server's rub window open
-- ~100% of the time (polish advances with TIME while the window is open —
-- the same model the game's own client uses). Manual cleaning is just this
-- loop done with a mouse; any pause closes the window and polish stalls.
local cleanShared = { pending = 0, wanted = 0 } -- wanted = farm clean phase active
task.spawn(function()
	while Running do
		if cleanShared.pending > 0 and (cfg.alwaysClean or cleanShared.wanted > 0) then
			BenchRemote:FireServer("rub", true)
		end
		task.wait(0.1) -- same pace as the game's own client (max 10/s)
	end
end)

-- clean phase (farm): watch state, feed the queue from the bag, stop when
-- the queue is empty or the money target is hit — the rub engine keeps
-- polishing through all of it
-- SMART CLEAN = steps 3+4: start the bench session with a raw sit, then rub
-- for up to `seconds` or until the bench queue is empty.
-- Step 5 (leave + LAUNCH) belongs to the caller. `seconds` nil = no limit
-- (the "clean the queue once" button runs it to the end).
cleanQueue = function(seconds)
	cleanShared.wanted += 1
	local deadline = seconds and (os.clock() + math.max(1, seconds)) or math.huge
	-- STEP 3: start the session. Without one, rubs polish nothing, so bail
	-- out at once instead of stalling the whole phase.
	if not sitBench() then
		if log then
			log:Warn("no bench session — skipping the clean phase (launch still pays what's cleaned)")
		end
		cleanShared.wanted -= 1
		return
	end
	setState(verbIng() .. " STARS")
	local frozen, lastPending, lastProgress = 0, nil, nil
	while Running and os.clock() < deadline do
		local st = benchState()
		if not st then
			task.wait(0.5)
			continue
		end
		local pending = mapCount(st.placed or {}) -- stars left in the capacity
		local progress = st.progress and st.progress[1]
		cleanShared.pending = pending
		cleanStats.pending = pending
		if pending <= 0 then
			cleanStats.polishing = "queue empty"
			break
		end
		-- VERIFY: the queue must shrink or the polish must move; otherwise
		-- force-refresh (proper leave + re-sit + re-feed)
		if pending == lastPending and progress == lastProgress then
			frozen += 1
		else
			frozen = 0
		end
		lastPending, lastProgress = pending, progress
		if frozen >= 4 then -- ~1.2s without any movement
			if log then
				log:Warn("clean frozen — refreshing (leave + re-sit + re-feed)")
			end
			pcall(function()
				BenchCtrl.leave()
			end)
			task.wait(0.2)
			if not sitBench() then
				break -- no session to be had; stop rubbing
			end
			if bagCount() > 0 then
				firePromptIn(unloadBin)
			end
			frozen = 0
		end
		if bagCount() > 0 then
			firePromptIn(unloadBin) -- keep the queue fed
		end
		cleanStats.polishing = progress and ("@ " .. math.floor(progress * 100) .. "%") or "—"
		task.wait(0.3) -- state check pace; the rub engine never stops
	end
	cleanShared.wanted -= 1
end

-- AlwaysClean driver: the full clean cycle, always active — feed the queue,
-- sit ("CLEAN" prompt), rub until the queue empties, leave, "LAUNCH", repeat.
local alwaysToken = 0
local function startAlwaysClean()
	alwaysToken += 1
	local myToken = alwaysToken
	task.spawn(function()
		local lastLaunched = 0
		while Running and cfg.alwaysClean and myToken == alwaysToken do
			local st = benchState()
			local pending = st and mapCount(st.placed or {}) or 0
			cleanShared.pending = pending
			cleanStats.pending = pending
			if pending > 0 or bagCount() > 0 then
				if bagCount() > 0 then
					firePromptIn(unloadBin) -- feed the queue
				end
				sitBench() -- raw sit; the cradle prompt path is flaky
				cleanShared.wanted += 1
				local deadline = os.clock() + 8
				while Running and cfg.alwaysClean and myToken == alwaysToken and os.clock() < deadline do
					st = benchState()
					pending = st and mapCount(st.placed or {}) or 0
					cleanShared.pending = pending
					cleanStats.pending = pending
					if pending <= 0 then
						cleanStats.polishing = "queue empty"
						break
					end
					if bagCount() > 0 then
						firePromptIn(unloadBin)
					end
					local p = st.progress and st.progress[1]
					cleanStats.polishing = p and ("@ " .. math.floor(p * 100) .. "%") or "—"
					task.wait(0.3)
				end
				cleanShared.wanted -= 1
				-- leave properly (clears the client seat state so the next
				-- "CLEAN" prompt re-sits), then launch
				pcall(function()
					BenchCtrl.leave()
				end)
				task.wait(0.2)
				local launchedN = launchCannon()
				if launchedN > 0 then
					lastLaunched = 0
				end
				task.wait(0.5)
			else
				cleanStats.polishing = "waiting for stars"
				task.wait(1)
			end
		end
	end)
end

-- Washer drum (Crank Dynamo): the drum charges the stars inside it while you
-- crank. The server only accepts cranks + loadBag within reach of the machine
-- (verified: zero effect from 25 studs), so the script teleports to it — the
-- player never has to stand there. LoadedWasherDrum = the credit count of what
-- YOU loaded (each finished star pays whoever loaded it).
local drumModel = Workspace.Map.Workshop.LockedMachines.WasherDrum
local drumPos = workspace.Terrain.MachineWasherDrum.WorldPosition
task.spawn(function()
	while Running do
		if cfg.autoCrank then
			local root = rootPart()
			if root then
				local inDrum = drumModel and drumModel:GetAttribute("Loaded") or 0
				local bag = bagCount()
				if inDrum > 0 then
					-- crank at the machine's own limit (8/s) — teleport there first
					if (drumPos - root.Position).Magnitude > 11 then
						root.CFrame = CFrame.new(drumPos + Vector3.new(0, 3, 0))
						task.wait(0.2)
					end
					MachineRemote:FireServer("crank")
				elseif bag > 0 then
					-- load the whole bag in one call (reach-checked)
					root.CFrame = CFrame.new(drumPos + Vector3.new(0, 3, 0))
					task.wait(0.2)
					pcall(function()
						MachineFunction:InvokeServer("loadBag", "WasherDrum")
					end)
				end
			end
		end
		task.wait(0.13) -- 8 cranks/s is the machine's own CrankLimit
	end
end)
----------------------------------------------------------------
-- Players (other players' replicated attributes)
----------------------------------------------------------------
local function playerLines()
	local lines = {}
	local myRoot = rootPart()
	for _, p in ipairs(Players:GetPlayers()) do
		local tag = (p == lp) and " (you)" or ""
		local dist = ""
		local theirChar = p.Character
		if theirChar and myRoot then
			local theirRoot = theirChar:FindFirstChild("HumanoidRootPart")
			if theirRoot then
				dist = (" · %.0fm"):format((theirRoot.Position - myRoot.Position).Magnitude)
			end
		end
		local parts = {}
		for _, attr in { "Stardust", "BagSize", "RunPolished", "RunLaunched" } do
			local ok, v = pcall(function() return p:GetAttribute(attr) end)
			if ok and type(v) == "number" then
				parts[#parts + 1] = attr .. " " .. math.floor(v)
			end
		end
		for _, attr in { "GrabAmount", "GrabSpeed" } do
			local ok, v = pcall(function() return p:GetAttribute("Upgrade" .. attr) end)
			if ok and type(v) == "number" then
				parts[#parts + 1] = attr .. " lvl" .. v
			end
		end
		local cls = p:GetAttribute("TagClass")
		if cls then
			parts[#parts + 1] = tostring(cls)
		end
		lines[#lines + 1] = ("%s%s · %s%s"):format(p.Name, tag, #parts > 0 and table.concat(parts, " · ") or "no stats", dist)
	end
	return table.concat(lines, "\n")
end

----------------------------------------------------------------
-- Upgrade UI data
----------------------------------------------------------------
buildUpgDict = function()
	local dict = {}
	for _, r in ipairs(upgradeRows()) do
		dict[r.id] = ("%s (lvl %s/%s)"):format(r.name, tostring(r.level), tostring(r.max))
	end
	return dict
end

local function buildUpgText()
	local money = lp:GetAttribute("Stardust") or 0
	local lines = {}
	for _, r in ipairs(upgradeRows()) do
		local afford
		if r.bench then
			afford = "  (bench tab)"
		elseif r.nextCost ~= nil and r.nextCost <= money then
			afford = "  ✓ affordable"
		elseif r.nextCost ~= nil then
			afford = "  (" .. r.nextCost .. " sd)"
		else
			afford = "  MAX"
		end
		lines[#lines + 1] = ("%s: lvl %s/%s = %s%s"):format(r.name, tostring(r.level), tostring(r.max), tostring(r.value), afford)
	end
	return table.concat(lines, "\n")
end

----------------------------------------------------------------
-- UI
----------------------------------------------------------------
local Window = EZ:CreateWindow({
	Title = ("StarLoop · %s"):format(CS.Name or ("Chapter " .. CHAPTER)),
	ToggleKey = Enum.KeyCode.RightShift,
	ToggleIcon = "sparkles",
})

local FarmTab = Window:AddTab("Farm", "zap")
local StatsTab = Window:AddTab("Stats", "activity")
local PlayersTab = Window:AddTab("Players", "users")

----------------------------------------------------------------
-- Farm tab
----------------------------------------------------------------
local auto = FarmTab:AddLeftGroupbox("Auto Farm", "bot")
local extra = FarmTab:AddRightGroupbox("Movement & Tools", "move")

farmToggle = auto:AddToggle("AutoGrab", {
	Text = "Auto Farm",
	Description = "The full loop: grab stars (uses whatever tool the hotbar holds - Star Scoop included), deposit when the bag is full, clean the queue and fire the cannon for stardust, then grab the North Star when it is buried.",
	Default = false,
	Callback = function(v)
		cfg.autoGrab = v
		if v then
			startFarm()
		end
	end,
	Tooltip = "The main loop",
})

auto:AddToggle("SmartUnload", {
	Text = "Deposit only when bag is full",
	Description = "OFF = deposit after every fire. ON = keep grabbing until the bag can't fit another full fire, then deposit.",
	Default = true,
	Callback = function(v)
		cfg.smartUnload = v
	end,
})

auto:AddToggle("AutoBuy", {
	Text = "Smart auto-buy (priority ladder)",
	Description = "Walks a priority ladder and buys the first affordable, not-owned step: first polisher → bag → grab amount/speed → better polishers → Star Scoop → bigger bags → Dynamite → Galaxy tier. The first unaffordable step blocks everything below it, so money always goes to the fastest progression first.",
	Default = false,
	Callback = function(v)
		cfg.autoBuy = v
	end,
})

local upgSel = auto:AddDropdown("BuyTarget", {
	Text = "Manual buy target",
	Values = buildUpgDict(),
	Default = "GrabAmount",
	Callback = function(v)
		cfg.buyTarget = v
	end,
})
upgDropdown = upgSel

auto:AddButton({
	Text = "Buy next level",
	Tooltip = "Buys the next level of the selected upgrade right now",
	Callback = function()
		buyUpgrade(EZ.Flags.BuyTarget or cfg.buyTarget)
	end,
})

extra:AddToggle("HoldClick", {
	Text = "Hold left click sim",
	Description = "Points the camera at the nearest live pile star and fires real left clicks through the game's own input path (VirtualUser) — the hold-LMB boost, hands free.",
	Default = false,
	Callback = function(v)
		cfg.holdClick = v
	end,
})
extra:AddToggle("AutoDynamite", {
	Text = "Auto dynamite",
	Description = "Buys Dynamite (2000 sd) when affordable, then throws a stick at the grab target on its 4s cooldown — up to 40 stars rain straight into your bag per blast. The throw is remote-only (server checks ownership, not the held tool), so the Star Scoop keeps grabbing the whole time.",
	Default = cfg.autoDynamite,
	Callback = function(v)
		cfg.autoDynamite = v
	end,
	Tooltip = "Stacks with the grab loop — no equip juggling",
})
if CS.ShadowHands then
	extra:AddToggle("ShadowGuard", {
		Text = "Shadow hand guard",
		Description = "A hand rises from a puddle every few minutes and goes for the pile's RAREST stars (20 per hit). The guard aims at it and clicks — the game's own shine mechanic — until it recoils (4 shines per player), so your Gold/Diamond/Rainbow stars stay in the pile for you to grab.",
		Default = cfg.shadowGuard,
		Callback = function(v)
			cfg.shadowGuard = v
		end,
		Tooltip = "Chapter " .. CHAPTER .. " feature — hands steal rare stars",
	})
end
extra:AddSlider("GrabDelay", {
	Text = "Grab pacing",
	Min = 1.4,
	Max = 2.5,
	Increment = 0.05,
	Suffix = "s",
	Default = 1.6,
	Callback = function(v)
		cfg.grabDelay = v
	end,
	Tooltip = "Fire spacing — the server enforces a ~1.5s grab cooldown, so faster packets get rejected outright (auto-pacing backs off on rejects)",
})
extra:AddButton({
	Text = "Unload at basket",
	Tooltip = "Teleports to the Place Basket and empties the bag",
	Callback = function()
		unloadBag()
	end,
})
extra:AddButton({
	Text = "Teleport to pile",
	Callback = function()
		local pos = livePilePos()
		if not pos then
			local ids = pileSnapshot(10)
			local cf = ids[1] and PLC.cframe(ids[1])
			pos = cf and cf.Position or nil
		end
		if pos then
			teleport(pos)
		end
	end,
})

-- Activity console (full width, below the groupboxes)
local act = FarmTab:AddSection("Activity")
log = act:AddLog({ Text = "Activity", Height = 140 })

----------------------------------------------------------------
-- Bench tab (the money step — verbs follow the chapter's words)
----------------------------------------------------------------
local CleanTab = Window:AddTab("Bench", "sparkles")
local cleanBox = CleanTab:AddLeftGroupbox((WORDS.Bench or "Bench") .. " with farm", "droplets")
local alwaysBox = CleanTab:AddRightGroupbox("Always " .. (WORDS.verb or "clean"), "infinity")

cleanBox:AddToggle("CleanWithFarm", {
	Text = ((WORDS.verb or "clean"):upper()) .. " after each deposit",
	Description = "Part of the auto farm loop: after every deposit, rub the queue and launch until this cycle earned the money target (or the queue is empty). This is where the money comes from.",
	Default = cfg.cleanWithFarm,
	Callback = function(v)
		cfg.cleanWithFarm = v
	end,
	Tooltip = "Farm cycle: grab -> deposit -> clean -> launch -> repeat",
})
cleanBox:AddSlider("CleanSeconds", {
	Text = "Smart clean length",
	Min = 2,
	Max = 20,
	Increment = 1,
	Suffix = "s",
	Default = cfg.cleanSeconds,
	Callback = function(v)
		cfg.cleanSeconds = v
	end,
	Tooltip = "The clean phase rubs for up to this long (or until the queue empties), then fires the cannon",
})
cleanBox:AddButton({
	Text = "Empty the bench queue once",
	Tooltip = "Run the bench phase right now: rub until the queue is empty (no money target), then leave the bench and fire the cannon",
	Callback = function()
		task.spawn(function()
			cleanQueue(nil)
			pcall(function()
				BenchCtrl.leave()
			end)
			task.wait(0.2)
			launchCannon()
		end)
	end,
})

alwaysBox:AddToggle("AlwaysClean", {
	Text = "Always active",
	Description = "Separate from the farm: cleaning NEVER stops. Rubs whenever the bench queue has pending stars, keeps feeding it from the bag, launches every 10 cleaned stars. No money target.",
	Default = cfg.alwaysClean,
	Callback = function(v)
		cfg.alwaysClean = v
		if v then
			startAlwaysClean()
		else
			alwaysToken += 1 -- stops the loop
		end
	end,
	Tooltip = "Continuous cleaning + launching",
})
alwaysBox:AddButton({
	Text = "Launch cannon now",
	Callback = function()
		task.spawn(launchCannon)
	end,
})
alwaysBox:AddToggle("AutoCrank", {
	Text = "Auto crank washer drum",
	Description = "The drum charges stars while cranked. The server only accepts cranks and loads within reach of the machine, so the script teleports there itself, loads your whole bag in one call, and cranks at the machine's own 8/s limit. You never have to stand there.",
	Default = cfg.autoCrank,
	Callback = function(v)
		cfg.autoCrank = v
	end,
})
cleanStateLabel = alwaysBox:AddLabel({ Text = "Bench: —", Size = 1.0 })

local worthLines = {}
for k, v in pairs(KIND_WORTH) do
	worthLines[#worthLines + 1] = k .. " " .. v
end
worthBox = CleanTab:AddRightGroupbox("Money per star", "coins")
worthBox:AddLabel({ Text = "Base worth: " .. table.concat(worthLines, " · "), Size = 1.0, DoesWrap = true })
payoutLabel = worthBox:AddLabel({ Text = "Last launch: —", Size = 1.1 })
worthLabel = worthBox:AddLabel({ Text = "Worth per star: measuring…", Size = 1.0, DoesWrap = true })
worthLabel2 = worthBox:AddLabel({ Text = "Farm clean last cycle: —", Size = 1.0 })

----------------------------------------------------------------
-- Stats tab
----------------------------------------------------------------
local meStats = StatsTab:AddLeftGroupbox("You", "coins")
local upgBox = StatsTab:AddRightGroupbox("Upgrades", "arrow-up-circle")

lblStatus = meStats:AddLabel({ Text = "Status: —", Size = 1.1 })
local lblMoney = meStats:AddLabel({ Text = "Stardust: —", Size = 1.1 })
local lblBag = meStats:AddLabel({ Text = "Bag: —", Size = 1.1 })
local lblPile = meStats:AddLabel({ Text = "Pile: —", Size = 1.1 })
local lblNorth = meStats:AddLabel({ Text = "North Star: —", Size = 1.1 })
local lblGrab = meStats:AddLabel({ Text = "Grab stats: —", Size = 1.1 })
local barBurial = meStats:AddProgressBar("Burial", { Max = 100, Default = 0, Text = "To North Star" })
local lblRate = meStats:AddLabel({ Text = "Rate: —", Size = 1.1 })

local lblUpg = upgBox:AddLabel({ Text = "Refreshing…", Size = 1.0, DoesWrap = true })
upgBox:AddButton({
	Text = "Refresh upgrades",
	Callback = function()
		lblUpg:Set(buildUpgText())
	end,
})
upgBox:AddButton({
	Text = "Buy selected upgrade",
	Callback = function()
		buyUpgrade(EZ.Flags.BuyTarget or cfg.buyTarget)
	end,
})

----------------------------------------------------------------
-- Players tab
----------------------------------------------------------------
local pSection = PlayersTab:AddSection("Who is here")
local lblPlayers = pSection:AddLabel({ Text = "Loading players…", Size = 1.0, DoesWrap = true })
pSection:AddButton({
	Text = "Refresh players",
	Callback = function()
		lblPlayers:Set(playerLines())
	end,
})

----------------------------------------------------------------
-- Refresh loop
----------------------------------------------------------------
task.spawn(function()
	local tick = 0
	while Running do
		tick += 1
		stats.money = lp:GetAttribute("Stardust") or 0
		stats.bagCount = bagCount()
		stats.bagSize = bagSize()
		local ids, total, north = pileSnapshot(0)
		stats.pileLeft = total
		stats.north = north
		local s = GC.stats
		stats.grabAmount = (type(s) == "table" and type(s.Amount) == "number") and s.Amount or "?"
		stats.grabSpeed = (type(s) == "table" and type(s.Cooldown) == "number") and s.Cooldown or "?"
		if tick % 2 == 0 then
			-- keep the bench numbers honest even outside a clean phase
			local st = benchState()
			if st then
				cleanStats.pending = mapCount(st.placed or {})
				cleanShared.pending = cleanStats.pending
			end
		end

		pcall(function()
			lblMoney:Set(("Stardust: %d"):format(stats.money))
			lblBag:Set(("Bag: %d / %d"):format(stats.bagCount, stats.bagSize))
			lblPile:Set(("Pile left: %d (buries at %d)"):format(stats.pileLeft, BURY_AT))
			lblNorth:Set(("North Star: %s"):format(stats.north ~= nil and ("BURIED (id " .. stats.north .. ")") or "not yet"))
			lblGrab:Set(("Per fire: %s · Cooldown: %ss · Fires: %d (%d landed) · Last: %s"):format(
				tostring(stats.grabAmount), tostring(stats.grabSpeed), stats.fired, stats.accepted, stats.lastGrab))
			lblRate:Set(("Rate: %.1f stars/s · ETA ~%.0f min · Avg %.1f/pull"):format(stats.rate, stats.etaMin, stats.avgFire or 0))
			local done = math.clamp((PILE_START - stats.pileLeft) / (PILE_START - BURY_AT), 0, 1)
			barBurial:Set(math.floor(done * 100))
			cleanStateLabel:Set((
				"Bench: %s | queue pending %d | cleaned %d | total %d sd / %d stars"
			):format(
				cleanStats.polishing,
				cleanStats.pending,
				cleanStats.cleaned,
				cleanStats.totalEarned,
				cleanStats.totalLaunched
			))
			payoutLabel:Set("Last launch: " .. cleanStats.lastLaunch)
			worthLabel:Set("Worth per star: " .. cleanStats.lastPerStar)
			worthLabel2:Set("Farm clean last cycle: " .. cleanStats.cleanEarned)
			if tick % 4 == 0 then
				lblUpg:Set(buildUpgText())
			end
			if tick % 8 == 0 then
				lblPlayers:Set(playerLines())
			end
		end)

		if cfg.autoBuy then
			local okB, errB = pcall(buyStep)
			if not okB then
				ladderState.blocked = "ladder error: " .. tostring(errB)
				if log then
					log:Warn("auto-buy ladder error: " .. tostring(errB))
				end
			end
		end

		task.wait(0.5)
	end
end)

----------------------------------------------------------------
-- HoldClick sim (VirtualUser through the game's own input path)
----------------------------------------------------------------
task.spawn(function()
	while Running do
		if cfg.holdClick then
			local root = rootPart()
			local cam = Workspace.CurrentCamera
			if root and cam then
				-- aim at a LIVE star: PLC positions go stale and clicks hit
				-- long-dead stars
				local pos = livePilePos()
				if not pos then
					local ids = pileSnapshot(10)
					local cf = ids[1] and PLC.cframe(ids[1])
					pos = cf and cf.Position or nil
				end
				if pos then
					aimCamera(pos)
					VirtualUser:ClickButton1(Vector2.new(cam.ViewportSize.X / 2, cam.ViewportSize.Y / 2))
				end
			end
		end
		task.wait(0.3)
	end
end)

----------------------------------------------------------------
-- Shadow Hand guard (chapters with hands): a hand rises from a puddle
-- every few minutes and steals the pile's RAREST stars (20 per hit). The
-- game's defense is aiming at the hand and clicking to shine on it — the
-- same input path as the HoldClick sim — so the guard aims and clicks
-- until the hand recoils (the game counts 4 shines per player).
----------------------------------------------------------------
task.spawn(function()
	while Running do
		local folder = Workspace:FindFirstChild("ShadowHands")
		local hand = folder and folder:GetChildren()[1] or nil
		if hand then
			guardStats.lastSeen = os.date("%H:%M:%S")
		end
		if cfg.shadowGuard and hand then
			local root = rootPart()
			local cam = Workspace.CurrentCamera
			if root and cam then
				aimCamera(hand:GetPivot().Position)
				VirtualUser:ClickButton1(Vector2.new(cam.ViewportSize.X / 2, cam.ViewportSize.Y / 2))
				guardStats.hits += 1
			end
		end
		task.wait(0.2) -- the game's shine gap is 0.15s
	end
end)

----------------------------------------------------------------
-- Info hooks
----------------------------------------------------------------
getgenv().NSINFO = function()
	local info = {}
	info.phase = stats.phase
	info.chapter = { number = CHAPTER, name = CS.Name, bench = WORDS.Bench or WORDS.Title }
	info.bagSize = bagSize()
	info.bagCount = bagCount()
	info.money = lp:GetAttribute("Stardust") or 0
	info.upgrades = {}
	for _, r in ipairs(upgradeRows()) do
		info.upgrades[r.id] = { level = r.level, value = r.value, nextCost = r.nextCost, maxLevel = r.max }
	end
	info.pileLeft = stats.pileLeft
	info.northBuried = stats.north
	info.runState = Workspace:GetAttribute("RunState")
	info.rate = stats.rate
	info.fires = { fired = stats.fired, landed = stats.accepted }
	info.dynamite = (function()
		local owned = false
		pcall(function()
			owned = GC.hasTool("Dynamite") == true
		end)
		return { owned = owned, thrown = dynStats.thrown, lastBlast = dynStats.lastBlast, bought = dynStats.bought }
	end)()
	info.guard = { hits = guardStats.hits, lastSeen = guardStats.lastSeen, enabled = cfg.shadowGuard }
	info.autoBuy = cfg.autoBuy
	info.buyLadder = { last = ladderState.last, blocked = ladderState.blocked }
	info.clean = {
		pending = cleanStats.pending,
		cleaned = cleanStats.cleaned,
		lastPerStar = cleanStats.lastPerStar,
		lastLaunch = cleanStats.lastLaunch,
		totalEarned = cleanStats.totalEarned,
		totalLaunched = cleanStats.totalLaunched,
		alwaysClean = cfg.alwaysClean,
		cleanWithFarm = cfg.cleanWithFarm,
	}
	return info
end

getgenv().NSSTART = function()
	if farmToggle then
		farmToggle:Set(true)
	end
end

-- Dump the per-fire yield log: { avg, fires, entries = { {sent, got, room, x, z} } }
getgenv().NSFIRES = function(n)
	local entries = {}
	local start = math.max(1, #fireLog - (n or 60) + 1)
	for i = start, #fireLog do
		local f = fireLog[i]
		entries[#entries + 1] = { f.sent, f.got, f.room, f.x, f.z }
	end
	return {
		avg = fireAvg.n > 0 and (fireAvg.stars / fireAvg.n) or 0,
		fires = fireAvg.n,
		entries = entries,
	}
end

-- Dynamite throw log: { thrown, lastBlast, blasts = { yield, ... } }
getgenv().NSDYN = function()
	return {
		thrown = dynStats.thrown,
		lastBlast = dynStats.lastBlast,
		blasts = dynLog,
	}
end

----------------------------------------------------------------
-- Wire-up (order matters)
----------------------------------------------------------------
QuickBar:Bind(EZ, Window)
NotifHistory:Bind(EZ, Window)
QuickBar:Pin("AutoFarm", { Icon = "crosshair" })
QuickBar:Pin("HoldClick", { Icon = "mouse-pointer-click" })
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
	grabToken += 1
	alwaysToken += 1
	for _, conn in ipairs(Conns) do
		pcall(function()
			conn:Disconnect()
		end)
	end
	pcall(function() QuickBar:Destroy() end)
	pcall(function() NotifHistory:Destroy() end)
	pcall(function() Window:Destroy() end) -- close the UI too, so re-runs are clean
	getgenv().__NS_EZ_LOADED = nil
	getgenv().__NS_EZ_DESTROY = nil
	getgenv().NSINFO = nil
	getgenv().NSBUY = nil
	getgenv().NSSTART = nil
	getgenv().NSFIRES = nil
	getgenv().NSDYN = nil
end
getgenv().__NS_EZ_DESTROY = teardown
EZ:OnDestroy(teardown)

getgenv().__NS_EZ_LOADED = true
log:Info(("loaded — %s · flip Auto Farm to start"):format(CS.Name or ("Chapter " .. CHAPTER)))
EZ:Notify({ Title = "StarLoop · " .. (CS.Name or ("Chapter " .. CHAPTER)), Content = "RightShift toggles the menu. Flip Auto Farm to farm.", Type = "info" })
