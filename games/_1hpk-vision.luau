-- 1HPK // Patrol Vision - debug overlay for the elytra patrol. Lives as its own
-- chunk because the main module hit Luau's 200-local register limit. The main
-- module calls render(dbg, state, block, ringH, cruise, enabled) every frame
-- and destroy() on teardown. Fixed Drawing pool, built once, all-or-nothing.
if game.GameId ~= 10769069172 then return end

local objs = nil
local trail = {}
local lastSample = 0
local PATH_SEGS = 40
local TRAIL_MAX = 60

local STATE_COLORS = {
	CRUISE = Color3.fromRGB(90, 200, 255),
	SWOOP = Color3.fromRGB(255, 170, 60),
	STRIKE = Color3.fromRGB(255, 80, 80),
	PEEL = Color3.fromRGB(255, 230, 90),
	PAUSE = Color3.fromRGB(170, 170, 185),
	TRANSIT = Color3.fromRGB(120, 200, 140),
	CLIMB = Color3.fromRGB(140, 220, 255),
	PULL = Color3.fromRGB(255, 230, 90),
	ESCAPE = Color3.fromRGB(200, 170, 255),
	HOP = Color3.fromRGB(200, 130, 255),
	TRAPPED = Color3.fromRGB(255, 60, 60),
	DEAD = Color3.fromRGB(150, 150, 150),
	["NO ELYTRA"] = Color3.fromRGB(150, 150, 150),
	BROKEN = Color3.fromRGB(255, 100, 100),
	OFF = Color3.fromRGB(150, 150, 150),
}

local function destroy()
	if not objs then
		return
	end
	for _, d in ipairs(objs.pool) do
		pcall(function()
			d:Remove()
		end)
	end
	objs = nil
	trail = {}
end

local function makeLine(pool, color, thickness, transparency)
	local d = Drawing.new("Line")
	d.Color = color
	d.Thickness = thickness
	d.Transparency = transparency or 1
	d.Visible = false
	table.insert(pool, d)
	return d
end

local function buildPool()
	local o = { pool = {}, path = {}, trail = {}, texts = {} }
	for _ = 1, PATH_SEGS do
		table.insert(o.path, makeLine(o.pool, Color3.fromRGB(80, 190, 255), 1, 0.55))
	end
	for _ = 1, TRAIL_MAX do
		table.insert(o.trail, makeLine(o.pool, Color3.fromRGB(110, 255, 170), 1, 0.5))
	end
	o.rayDown = makeLine(o.pool, Color3.fromRGB(255, 110, 110), 2)
	o.rayFwd = makeLine(o.pool, Color3.fromRGB(255, 200, 80), 2)
	o.tgtLine = makeLine(o.pool, Color3.fromRGB(255, 80, 80), 2)
	o.aimLine = makeLine(o.pool, Color3.fromRGB(255, 255, 110), 1)
	o.tgtRing = Drawing.new("Circle")
	o.tgtRing.Thickness = 2
	o.tgtRing.NumSides = 24
	o.tgtRing.Filled = false
	o.tgtRing.Color = Color3.fromRGB(255, 80, 80)
	o.tgtRing.Visible = false
	table.insert(o.pool, o.tgtRing)
	o.aimDot = Drawing.new("Circle")
	o.aimDot.Thickness = 1
	o.aimDot.NumSides = 12
	o.aimDot.Filled = false
	o.aimDot.Radius = 5
	o.aimDot.Color = Color3.fromRGB(255, 255, 110)
	o.aimDot.Visible = false
	table.insert(o.pool, o.aimDot)
	for _ = 1, 9 do
		local t = Drawing.new("Text")
		t.Size = 14
		t.Center = false
		t.Outline = true
		t.Color = Color3.fromRGB(235, 235, 245)
		t.Visible = false
		table.insert(o.texts, t)
		table.insert(o.pool, t)
	end
	return o
end

local function project(cam, wp)
	local sp = cam:WorldToViewportPoint(wp)
	if sp.Z <= 0 then
		return nil
	end
	return Vector2.new(sp.X, sp.Y)
end

local function drawLine(cam, l, a, b)
	local sa = project(cam, a)
	if not sa then
		l.Visible = false
		return
	end
	local sb = project(cam, b)
	if not sb then
		l.Visible = false
		return
	end
	l.From = sa
	l.To = sb
	l.Visible = true
end

local function render(dbg, s, block, ringH, cruise, enabled)
	if not enabled then
		if objs then
			destroy()
		end
		return
	end
	if not (Drawing and Drawing.new) then
		return
	end
	if not objs then
		local ok, o = pcall(buildPool)
		if not ok or not o then
			return
		end
		objs = o
	end
	local cam = workspace.CurrentCamera
	if not cam or not (s and s.pos) then
		return
	end
	local now = os.clock()
	-- flown trail sampling
	if now - lastSample > 0.1 then
		local wp = s.pos * block
		local last = trail[#trail]
		if not last or (wp - last).Magnitude > block * 0.5 then
			table.insert(trail, wp)
			if #trail > TRAIL_MAX then
				table.remove(trail, 1)
			end
			lastSample = now
		end
	end
	for _, l in ipairs(objs.trail) do
		l.Visible = false
	end
	for _, l in ipairs(objs.path) do
		l.Visible = false
	end
	objs.rayDown.Visible = false
	objs.rayFwd.Visible = false
	objs.tgtLine.Visible = false
	objs.aimLine.Visible = false
	objs.tgtRing.Visible = false
	objs.aimDot.Visible = false
	for _, t in ipairs(objs.texts) do
		t.Visible = false
	end
	local eyeW = (s.pos + Vector3.new(0, s.eyeHeight or 1.62, 0)) * block
	-- planned ring path: the square at cruise altitude
	local H = ringH * block
	local pathY = cruise * block
	local corners = {
		Vector3.new(-H, pathY, -H), Vector3.new(H, pathY, -H),
		Vector3.new(H, pathY, H), Vector3.new(-H, pathY, H),
	}
	local perSide = PATH_SEGS / 4
	local idx = 0
	local px, pz = s.pos.X * block, s.pos.Z * block
	local maxSeg = 45 * block
	local maxSeg2 = maxSeg * maxSeg
	for c = 1, 4 do
		local a = corners[c]
		local b = corners[c % 4 + 1]
		for k = 0, perSide - 1 do
			idx += 1
			local l = objs.path[idx]
			local p1 = a:Lerp(b, k / perSide)
			local p2 = a:Lerp(b, (k + 1) / perSide)
			-- only draw ring segments near the player: distant segments cross the
			-- view as meaningless lines when you are flying on the path yourself
			local mx, mz = (p1.X + p2.X) * 0.5, (p1.Z + p2.Z) * 0.5
			if (mx - px) * (mx - px) + (mz - pz) * (mz - pz) <= maxSeg2 then
				drawLine(cam, l, p1, p2)
			else
				l.Visible = false
			end
		end
	end
	-- flown trail
	for i = 2, #trail do
		drawLine(cam, objs.trail[i - 1], trail[i - 1], trail[i])
	end
	-- the real rays
	if dbg.downHit then
		drawLine(cam, objs.rayDown, s.pos * block, (s.pos + Vector3.new(0, -math.min(dbg.downHit, 40), 0)) * block)
	end
	if dbg.fwdHit and dbg.fwdDir then
		local o = (s.pos + Vector3.new(0, s.eyeHeight or 1.62, 0)) * block
		drawLine(cam, objs.rayFwd, o, o + dbg.fwdDir * math.min(dbg.fwdHit, 40) * block)
	end
	-- aim point on the ring
	if dbg.aim then
		drawLine(cam, objs.aimLine, eyeW, dbg.aim)
		local sp = project(cam, dbg.aim)
		if sp then
			objs.aimDot.Position = sp
			objs.aimDot.Visible = true
		end
	end
	-- target line + strike ring
	if dbg.tgt and dbg.tgt.Parent then
		local anchor = dbg.tgt:FindFirstChild("Torso") or dbg.tgt:FindFirstChild("Head")
		if anchor then
			drawLine(cam, objs.tgtLine, eyeW, anchor.Position)
			local sp = project(cam, anchor.Position)
			if sp then
				objs.tgtRing.Position = sp
				objs.tgtRing.Radius = math.clamp(2600 / math.max(dbg.tdist or 1, 1), 10, 70)
				objs.tgtRing.Visible = true
			end
		end
	end
	-- thoughts panel (right of the hub window)
	-- defensive reads: this chunk is fetched separately from the main module, so it
	-- has to tolerate a main module that does not (yet) send one of these fields
	local lines = {
		("AUTO FARM: %s"):format(dbg.state or "?"),
		("tgt: %s%s"):format(dbg.tgt and dbg.tgt.Name or "-", (dbg.tgt and dbg.tgtBot) and " [BOT]" or ""),
		("dist %s  alt %.1f/%d  spd %.2f"):format(dbg.tgt and ("%.1fb"):format(dbg.tdist or 0) or "-", dbg.alt or 0, cruise or 0, dbg.speed or 0),
		("ring %db  arc %d%%"):format(ringH or 0, (dbg.arcTotal or 0) > 0 and math.floor((dbg.arc or 0) / dbg.arcTotal * 100 + 0.5) or 0),
		("ray-down %s  ray-fwd %s"):format(dbg.downHit and ("%.1fb"):format(dbg.downHit) or "clear", dbg.fwdHit and ("%.1fb"):format(dbg.fwdHit) or "clear"),
		("held %s  stance %s"):format(tostring(dbg.held), dbg.stance and "ON" or "off"),
		("kills %d"):format(dbg.kills or 0),
		("> %s"):format(dbg.note or "-"),
	}
	local panelX = cam.ViewportSize and (cam.ViewportSize.X - 260) or 14
	for i, t in ipairs(objs.texts) do
		local txt = lines[i]
		if txt then
			t.Text = txt
			t.Position = Vector2.new(panelX, 140 + (i - 1) * 17)
			t.Color = (i == 1) and (STATE_COLORS[dbg.state] or t.Color) or t.Color
			t.Visible = true
		end
	end
end

return {
	render = render,
	destroy = destroy,
}
