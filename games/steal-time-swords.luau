-- Game guard: this module only runs in its own game —
-- "[🎄] Steal TIME for SWORDS" (universe 5048990623, place 14639856040).
-- Anywhere else (autoexec, a shared hub, a wrong map entry) it exits
-- before touching anything.
if game.GameId ~= 5048990623 then return end

--[[
    Steal TIME for SWORDS — Fast Case Opener
    Built on EZ-UI-Library (https://github.com/Beastaive22/EZ-UI-Library)
    Executor: Potassium / sUNC

    Cases in this game are opened through ReplicatedStorage.Remotes.Cases:

        OpenCase:FireServer(caseName, multi)   -- multi=true opens 3 at once
        OpenKeyCase:FireServer()               -- key shop draw, 50 keyTokens
        CaseOpened  -> (caseName, items table, count)   server accepted
        CaseFailed  -> (caseName, "afford", currency)   server refused
        GetCaseItems:InvokeServer(caseName)    -- { items, currency, cost }

    Case names are the Frame names of PlayerGui.Menus.Cases (rgb, frost,
    katana, obliv, vio, neo, ghoul, summer, ocean, dual, staff, plus the
    three Gems cases gem1/gem2/gem3 at 25 Gems each). Costs are read live
    through GetCaseItems, so price changes and new cases are picked up by
    the Refresh button, not by editing this file.

    The game's own client (CaseController) refuses to send the next open
    until a ~3s roll animation finishes; the server does not care about
    that animation. Live probing of the server's actual behaviour showed:

      - exactly ONE case open may be in flight per player; extra fires
        sent while one is still processing are silently dropped (no cost,
        no reward), and
      - the server answers every accepted open with CaseOpened ~0.2-0.35s
        after the fire.

    So the fastest safe pattern is response-driven: fire one request, the
    instant CaseOpened comes back fire the next. This keeps the rate at
    whatever the server demonstrably accepts (it can never outrun the
    server's own gate, so the Aegis anti-cheat's RemoteSpam check never
    sees more traffic than the game's own accepted pace), and with
    multi=true every accepted request yields 3 swords instead of 1 —
    roughly 4-9x the vanilla click rate. Requests that time out are
    treated as dropped: short backoff, retry, and the loop disarms
    itself after a run of consecutive timeouts instead of hammering.

    The loop stops itself on "Not enough <currency>" (CaseFailed afford)
    and on the Max opens guard. Opening in parallel with the game's own
    menu is fine — both go through the same one-in-flight gate; manual
    opens will show up in the counters because CaseOpened is a shared
    event. Keep the floor delay at 0 for max speed; raise it only if you
    want to look more human.

    Key draws: OpenKeyCase takes no arguments and costs 50 keyTokens per
    draw. The game's own 5x button fires 5 draws 0.2s apart, so the key
    loop matches that pacing by default.

    Nothing runs until the ARM toggle is switched on. Toggle UI: RightShift
]]

local game = game
local getgenv = getgenv

print("[STS-OPENER] starting")
if getgenv().__STS_OPENER_DESTROY then
    pcall(getgenv().__STS_OPENER_DESTROY)
end

----------------------------------------------------------------
-- Library (canonical EZ-UI-Library setup)
----------------------------------------------------------------

local repo = "https://raw.githubusercontent.com/Beastaive22/EZ-UI-Library/main/"
local EZ = loadstring(game:HttpGet(repo .. "Library.lua"))()
local Icons = loadstring(game:HttpGet(repo .. "addons/Icons.lua"))()
local SaveManager = loadstring(game:HttpGet(repo .. "addons/SaveManager.lua"))()
local ThemeManager = loadstring(game:HttpGet(repo .. "addons/ThemeManager.lua"))()

EZ:SetIcons(Icons)
SaveManager:Bind(EZ, "StealTimeOpenerConfigs")
ThemeManager:Bind(EZ, { File = "StealTimeOpener_Theme.txt" })
ThemeManager:LoadSaved() -- apply saved theme before the window builds: no colour flash
for name, tbl in EZ.Themes do ThemeManager:AddTheme(name, tbl) end

----------------------------------------------------------------
-- Runtime handles
----------------------------------------------------------------

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local lp = Players.LocalPlayer

local CasesRemotes = ReplicatedStorage:WaitForChild("Remotes"):WaitForChild("Cases")
local OpenCase = CasesRemotes:WaitForChild("OpenCase")
local OpenKeyCase = CasesRemotes:WaitForChild("OpenKeyCase")
local CaseOpened = CasesRemotes:WaitForChild("CaseOpened")
local CaseFailed = CasesRemotes:WaitForChild("CaseFailed")
local GetCaseItems = CasesRemotes:WaitForChild("GetCaseItems")

local PlayerDataClient = require(ReplicatedStorage:WaitForChild("Modules"):WaitForChild("PlayerDataClient"))

local TIME_STAT = "Time ⏳"
local KEY_COST = 50 -- keyTokens per OpenKeyCase draw (game's own 5x button checks >= 250 for 5)

----------------------------------------------------------------
-- Formatting (the game's own compact notation style)
----------------------------------------------------------------

local SUFFIXES = { "", "K", "M", "B", "T", "Qd", "Qn" }

local function fmt(n)
    n = tonumber(n) or 0
    if n >= 1e21 then
        return string.format("%.2fe%d", n / 10 ^ math.floor(math.log10(n)), math.floor(math.log10(n)))
    end
    local tier = math.min(math.floor(math.log10(math.max(n, 1)) / 3), #SUFFIXES - 1)
    local scaled = n / 10 ^ (tier * 3)
    if tier == 0 then
        return (scaled % 1 == 0) and tostring(math.floor(scaled)) or string.format("%.2f", scaled)
    end
    return string.format("%.2f%s", scaled, SUFFIXES[tier + 1])
end

----------------------------------------------------------------
-- Case discovery (Frame names of the Cases menu, priced via GetCaseItems)
----------------------------------------------------------------

local CASES = {} -- { { name, currency, cost, items } } sorted cheapest-first

-- Fallbacks so the dropdown is never empty if the menu has not streamed
-- in yet or GetCaseItems is refusing; Refresh re-queries everything live.
local KNOWN = {
    "rgb", "frost", "katana", "obliv", "vio", "neo", "darknes",
    "gem1", "ghoul", "summer", "ocean", "gem2", "gem3", "dual", "staff",
}

local function scanCases()
    local seen = {}
    local list = {}
    local function probe(name)
        if not name or seen[name] then return end
        seen[name] = true
        local ok, res = pcall(function() return GetCaseItems:InvokeServer(name) end)
        if ok and type(res) == "table" and type(res.cost) == "number" and res.cost > 0 then
            list[#list + 1] = {
                name = name,
                currency = tostring(res.currency or "?"),
                cost = res.cost,
                items = type(res.items) == "table" and #res.items or 0,
            }
        end
    end

    for _, name in ipairs(KNOWN) do probe(name) end
    local menus = lp:FindFirstChild("PlayerGui")
    local casesMenu = menus and menus:FindFirstChild("Menus")
    casesMenu = casesMenu and casesMenu:FindFirstChild("Cases")
    if casesMenu then
        for _, frame in ipairs(casesMenu:GetChildren()) do
            if frame:IsA("Frame") and frame.Name ~= "Frame" then
                probe(frame.Name)
            end
        end
    end

    table.sort(list, function(a, b) return a.cost < b.cost end)
    CASES = list
end

scanCases()

local function caseByName(name)
    for _, c in ipairs(CASES) do
        if c.name == name then return c end
    end
    return nil
end

----------------------------------------------------------------
-- Open loop state
----------------------------------------------------------------

local running = true -- master lifecycle (script teardown)
local armed = false -- the ARM toggle
local selectedName = (CASES[1] and CASES[1].name) or "rgb"
local multiMode = false -- 3x
local floorDelay = 0 -- extra seconds between accepted opens
local maxOpens = 0 -- 0 = no limit
local drawingKeys = false
local keyDelay = 0.2

local stats = {
    opens = 0, -- accepted OpenCase requests
    swords = 0, -- items granted (multi counts 3)
    spent = 0, -- Time deducted by our accepted opens
    keyDraws = 0,
    startedAt = 0,
}

local RESPONSE_TIMEOUT = 2.0
local MAX_TIMEOUTS = 10
local response = nil -- { kind = "opened"|"failed", n, reason, currency } for the latest fire

local connections = {}

local function watch()
    connections[#connections + 1] = CaseOpened.OnClientEvent:Connect(function(_, items, _)
        stats.opens += 1
        stats.swords += (type(items) == "table" and #items) or 1
        response = { kind = "opened", n = (type(items) == "table" and #items) or 1 }
    end)
    connections[#connections + 1] = CaseFailed.OnClientEvent:Connect(function(_, reason, currency)
        response = { kind = "failed", reason = tostring(reason), currency = tostring(currency) }
    end)
end
watch()

local function balance()
    local ok, v = pcall(function() return PlayerDataClient.GetStat(TIME_STAT) end)
    return ok and tonumber(v) or 0
end

local function keyTokens()
    local ok, v = pcall(function() return PlayerDataClient.GetStat("keyTokens") end)
    return ok and tonumber(v) or 0
end

----------------------------------------------------------------
-- Window
----------------------------------------------------------------

local Window = EZ:CreateWindow({
    Title = "STS Fast Opener",
    ToggleKey = Enum.KeyCode.RightShift,
})

local Tab = Window:AddTab("Opener", "package")

local LeftBox = Tab:AddLeftGroupbox("Case")
local RightBox = Tab:AddRightGroupbox("Pacing & safety")
local StatusSection = Tab:AddSection("Status")

local Log = StatusSection:AddLog({ Height = 130 })

----------------------------------------------------------------
-- Left: target case + mode + arm
----------------------------------------------------------------

local function caseDisplay()
    local c = caseByName(selectedName)
    if not c then return selectedName end
    return string.format("%s — %s %s per open (%s for 3x)", c.name, fmt(c.cost), c.currency, fmt(c.cost * 3))
end

local CaseInfo = LeftBox:AddLabel({ Text = caseDisplay(), DoesWrap = true })

local CaseDropdown = LeftBox:AddDropdown("TargetCase", {
    Text = "Case",
    Values = (function()
        local v = {}
        for _, c in ipairs(CASES) do v[#v + 1] = c.name end
        if #v == 0 then v = { "rgb" } end
        return v
    end)(),
    Default = selectedName,
    Searchable = true,
    Tooltip = "Which case the loop opens. Prices come live from the server.",
    Callback = function(v)
        selectedName = v
        CaseInfo:SetText(caseDisplay())
    end,
})

LeftBox:AddButton({
    Text = "Refresh cases & prices",
    Tooltip = "Re-queries GetCaseItems for every known case (picks up new cases and price changes).",
    Callback = function()
        task.spawn(function()
            scanCases()
            local names = {}
            for _, c in ipairs(CASES) do names[#names + 1] = c.name end
            CaseDropdown:Refresh(names)
            CaseInfo:SetText(caseDisplay())
            Log:Success((" rescanned: %d openable cases"):format(#CASES))
        end)
    end,
})

local ModeDropdown = LeftBox:AddDropdown("OpenMode", {
    Text = "Mode",
    Values = { "1x", "3x" },
    Default = "3x",
    Tooltip = "3x sends one request for 3 opens — same server round trip, 3 swords.",
    Callback = function(v) multiMode = (v == "3x") end,
})

local ArmToggle = LeftBox:AddToggle("Arm", {
    Text = "ARM — open loop",
    Default = false,
    Tooltip = "Fires one open, waits for the server answer, fires again. Nothing is sent while off.",
    Callback = function(v)
        if v then
            local c = caseByName(selectedName)
            if not c then
                Log:Error(" no case selected")
                ArmToggle:Set(false, true)
                return
            end
            stats.startedAt = os.clock()
            stats.opens, stats.swords, stats.spent = 0, 0, 0
            armed = true
            Log:Success((" armed: %s %s"):format(selectedName, multiMode and "3x" or "1x"))
            EZ:Notify({ Title = "Opener", Content = ("Opening %s (%s) — watch the log":format(selectedName, multiMode and "3x" or "1x")), Type = "success", Duration = 4 })
        else
            armed = false
            Log:Info(" disarmed")
        end
    end,
})

----------------------------------------------------------------
-- Right: pacing, guards, key draws
----------------------------------------------------------------

RightBox:AddSlider("FloorDelay", {
    Text = "Floor delay",
    Min = 0, Max = 2, Increment = 0.05, Default = 0, Suffix = "s",
    Tooltip = "Extra wait after every accepted open. 0 = maximum speed (response-driven).",
    Callback = function(v) floorDelay = v end,
})

RightBox:AddSlider("MaxOpens", {
    Text = "Stop after opens",
    Min = 0, Max = 50000, Increment = 500, Default = 0,
    Tooltip = "0 = keep going until you run out. Counts accepted opens (a 3x counts as 1).",
    Callback = function(v) maxOpens = v end,
})

RightBox:AddDivider("Key draws")

RightBox:AddLabel("OpenKeyCase: 50 keyTokens per draw, no arguments. The game's own 5x button fires 5 draws 0.2s apart — this loop matches that.")

RightBox:AddSlider("KeyDelay", {
    Text = "Key draw delay",
    Min = 0.05, Max = 2, Increment = 0.05, Default = 0.2, Suffix = "s",
    Tooltip = "Seconds between OpenKeyCase fires. 0.2 = the vanilla 5x button's pacing.",
    Callback = function(v) keyDelay = v end,
})

RightBox:AddToggle("DrawKeys", {
    Text = "Draw key cases",
    Default = false,
    Tooltip = "Fires OpenKeyCase while you hold 50+ keyTokens. Stops itself otherwise.",
    Callback = function(v)
        drawingKeys = v
        if v then
            stats.startedAt = os.clock()
            Log:Success(" key draws started")
        else
            Log:Info(" key draws stopped")
        end
    end,
})

----------------------------------------------------------------
-- Status section (live labels)
----------------------------------------------------------------

local StateLabel = StatusSection:AddLabel("State: idle")
local TotalsLabel = StatusSection:AddLabel("—")
local BalanceLabel = StatusSection:AddLabel("—")

local ok, changedSignal = pcall(function()
    return PlayerDataClient.GetStatChangedSignal(TIME_STAT)
end)
if ok and changedSignal then
    connections[#connections + 1] = changedSignal:Connect(function()
        BalanceLabel:SetText("Balance: " .. fmt(balance()) .. " Time ⏳")
    end)
end

local function updateStatus(stateText)
    local elapsed = stats.startedAt > 0 and (os.clock() - stats.startedAt) or 0
    local rate = elapsed > 0 and (stats.opens / elapsed) or 0
    StateLabel:SetText("State: " .. stateText)
    TotalsLabel:SetText(("Opens: %d  |  Swords: %d  |  Spent: %s Time  |  Rate: %.2f opens/s  |  Key draws: %d")
        :format(stats.opens, stats.swords, fmt(stats.spent), rate, stats.keyDraws))
end

task.spawn(function()
    while running do
        BalanceLabel:SetText("Balance: " .. fmt(balance()) .. " Time ⏳")
        task.wait(0.5)
    end
end)

----------------------------------------------------------------
-- The response-driven open loop
----------------------------------------------------------------

local function disarm(reason)
    if ArmToggle then ArmToggle:Set(false) end -- fires the callback -> armed = false
    Log:Warn(" " .. reason)
    EZ:Notify({ Title = "Opener stopped", Content = reason, Type = "warning", Duration = 6 })
end

task.spawn(function()
    local timeouts = 0
    while running do
        if not armed then
            updateStatus("idle")
            task.wait(0.15)
        else
            local c = caseByName(selectedName)
            if not c then
                disarm("case vanished — re-pick it")
            else
                local cost = multiMode and c.cost * 3 or c.cost
                if maxOpens > 0 and stats.opens >= maxOpens then
                    disarm(("max opens reached (%d)"):format(maxOpens))
                elseif balance() < cost then
                    disarm(("not enough Time for %s (%s needed)"):format(selectedName, fmt(cost)))
                else
                    updateStatus(("opening %s %s"):format(selectedName, multiMode and "3x" or "1x"))
                    response = nil
                    OpenCase:FireServer(selectedName, multiMode)

                    local t0 = os.clock()
                    while running and armed and not response and os.clock() - t0 < RESPONSE_TIMEOUT do
                        task.wait(0.02)
                    end

                    if not running or not armed then
                        -- disarmed mid-wait; drop through to the top of the loop
                    elseif not response then
                        timeouts += 1
                        Log:Warn(" no answer — request dropped, backing off")
                        if timeouts >= MAX_TIMEOUTS then
                            disarm(("%d unanswered requests in a row — server stopped accepting"):format(MAX_TIMEOUTS))
                        else
                            task.wait(0.35)
                        end
                    else
                        timeouts = 0
                        if response.kind == "opened" then
                            stats.spent += cost
                            Log:Info((" %s opened (+%d sword%s)"):format(selectedName, response.n, response.n == 1 and "" or "s"))
                        else -- failed
                            if response.reason == "afford" then
                                disarm("not enough " .. (response.currency:gsub(" ⏳", "")))
                            else
                                Log:Warn((" refused (%s) — retrying"):format(response.reason))
                                task.wait(0.35)
                            end
                        end
                        if floorDelay > 0 then task.wait(floorDelay) end
                    end
                end
            end
        end
    end
end)

----------------------------------------------------------------
-- Key draw loop (vanilla 5x pacing, stops under 50 keyTokens)
----------------------------------------------------------------

task.spawn(function()
    while running do
        if not drawingKeys then
            task.wait(0.25)
        elseif keyTokens() < KEY_COST then
            if DrawKeys then DrawKeys:Set(false) end
            EZ:Notify({ Title = "Key draws", Content = "Under 50 keyTokens — stopped.", Type = "info", Duration = 5 })
        else
            OpenKeyCase:FireServer()
            stats.keyDraws += 1
            task.wait(keyDelay)
        end
    end
end)

----------------------------------------------------------------
-- Teardown
----------------------------------------------------------------

local function destroy()
    running = false
    armed = false
    drawingKeys = false
    for _, c in ipairs(connections) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(connections)
end

getgenv().__STS_OPENER_DESTROY = destroy
EZ:OnDestroy(destroy)

SaveManager:LoadAutoloadConfig() -- LAST: pushes saved values into elements
