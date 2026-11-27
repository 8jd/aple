--[[
	AppleHunt.lua (walk-only, avoids minigames)

	Workspace.AppleHunt.HiddenApple

	START (button or RightShift): remembers where you stand ("home"), then
	for every apple: walk to it -> collect -> walk home -> short wait -> repeat.
	STOP: walks you back home.

	Avoids: CONFIG.avoid regions (chess seating, time bomb zone). Apples inside
	them are ignored, routes that cross them get detoured around the corners,
	and the Seated state is disabled so you can't be dropped onto a seat.
	Unstuck: jump right away -> strafe around the obstacle -> re-plan the path.
]]

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local UserInputService = game:GetService("UserInputService")
local PathfindingService = game:GetService("PathfindingService")

local CONFIG = {
	folderName = "AppleHunt",
	appleName = "HiddenApple",
	collectTimeout = 3,
	homeWait = 2,
	rescanDelay = 1,
	maxWalkTime = 45,
	autoEquipFirstTool = true,
	autoExecuteOnTeleport = true,
	-- Required for automatic re-execution after teleport/rejoin.
	-- Set this to the RAW URL of a hosted copy of this script.
	scriptUrl = "",
	balancePath = { "FallShop", "Panel", "Strip", "Balance", "Content" },
	toggleKey = Enum.KeyCode.RightShift,
	showHud = true,
	useFireTouch = false,
	wander = false,         -- start with idle wandering on (also a HUD button)
	wanderMin = 10,         -- how far each random walk goes (studs)
	wanderMax = 30,
	wanderLeash = 60,       -- never drift further than this from where you started idling
	stayAtApple = false,    -- start in "stay where the last apple was" mode (also a HUD button)

	-- places to stay out of (padding = extra studs around them)
	avoid = {
		{ path = { "AutumnMap", "Fall2026_Update", "ChessLounge", "Seating" }, padding = 5 },
		{ path = { "TimeBomb", "Arena", "Zone" }, padding = 8 },
	},

	-- unstuck tuning
	stuckCheck = 0.8,       -- allow normal acceleration / jump arcs before judging movement
	stuckDistance = 0.65,   -- minimum horizontal movement per check
}

local player = Players.LocalPlayer
local state = {
	running = false,
	dead = false,
	needHome = false,
	collected = 0,
	balance = "?",
	status = "stopped",
}
state.stayMode = CONFIG.stayAtApple
state.wander = CONFIG.wander
state.wandering = false
state.wanderAnchor = nil
state.watch = nil -- apple we're currently walking to; if it vanishes, the walk aborts
local origin = nil
local skipped = {}

-- kill every earlier copy (registry) before this one starts
local ENV = (getgenv and getgenv()) or _G
ENV.AppleHuntRegistry = ENV.AppleHuntRegistry or {}
for _, stopFn in ipairs(ENV.AppleHuntRegistry) do
	pcall(stopFn)
end
ENV.AppleHuntRegistry = {}
local connections = {}

-- stop any previous copy of this script
if getgenv then
	local env = getgenv()
	if env.AppleHuntStop then
		pcall(env.AppleHuntStop)
	end
	env.AppleHuntStop = function()
		state.running = false
		state.dead = true
	end
end

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------

local function getChar()
	local char = player.Character
	if not char then return nil end
	local hum = char:FindFirstChildOfClass("Humanoid")
	local root = char:FindFirstChild("HumanoidRootPart")
	if hum and root and hum.Health > 0 then
		return char, hum, root
	end
	return nil
end

-- Equip the first Tool in the Backpack (the Speed Coil if it is first there).
-- Retry briefly because Backpack/Character replication can finish after spawn.
local function equipFirstTool()
	task.spawn(function()
		for _ = 1, 20 do
			if state.dead then return end
			local char, hum = getChar()
			local backpack = player:FindFirstChildOfClass("Backpack")
			if char and hum and backpack then
				local firstTool
				for _, item in ipairs(backpack:GetChildren()) do
					if item:IsA("Tool") then
						firstTool = item
						break
					end
				end
				if firstTool then
					pcall(function()
						hum:EquipTool(firstTool)
					end)
					return
				end
			end
			task.wait(0.25)
		end
	end)
end

local function inWorld(part)
	return part and part.Parent ~= nil and part:IsDescendantOf(Workspace)
end

local function flatDist(a, b)
	return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
end

local function waitUntil(seconds, condition)
	local t = 0
	while t < seconds and not state.dead and state.running do
		if condition and condition() then return true end
		t += task.wait(0.05)
	end
	return condition ~= nil and condition() or false
end

---------------------------------------------------------------------------
-- avoid regions
---------------------------------------------------------------------------

local regions = {}
local lastScan = -1e9

local function findByPath(root, names)
	local node = root
	for _, name in ipairs(names) do
		node = node and node:FindFirstChild(name)
		if not node then return nil end
	end
	return node
end

-- world-aligned bounding box of every part inside `inst`
local function boundsOf(inst)
	local lo, hi
	local function add(part)
		local cf, s = part.CFrame, part.Size
		local r, u, l = cf.RightVector, cf.UpVector, cf.LookVector
		local hx = (math.abs(r.X) * s.X + math.abs(u.X) * s.Y + math.abs(l.X) * s.Z) / 2
		local hy = (math.abs(r.Y) * s.X + math.abs(u.Y) * s.Y + math.abs(l.Y) * s.Z) / 2
		local hz = (math.abs(r.Z) * s.X + math.abs(u.Z) * s.Y + math.abs(l.Z) * s.Z) / 2
		local p = cf.Position
		local a = Vector3.new(p.X - hx, p.Y - hy, p.Z - hz)
		local b = Vector3.new(p.X + hx, p.Y + hy, p.Z + hz)
		if not lo then
			lo, hi = a, b
		else
			lo = Vector3.new(math.min(lo.X, a.X), math.min(lo.Y, a.Y), math.min(lo.Z, a.Z))
			hi = Vector3.new(math.max(hi.X, b.X), math.max(hi.Y, b.Y), math.max(hi.Z, b.Z))
		end
	end
	if inst:IsA("BasePart") then add(inst) end
	for _, d in ipairs(inst:GetDescendants()) do
		if d:IsA("BasePart") then add(d) end
	end
	return lo, hi
end

local function refreshRegions()
	if os.clock() - lastScan < 5 then return end
	lastScan = os.clock()
	local fresh = {}
	for _, cfg in ipairs(CONFIG.avoid) do
		local inst = findByPath(Workspace, cfg.path)
		if inst then
			local lo, hi = boundsOf(inst)
			if lo then
				local pad = Vector3.new(cfg.padding, 0, cfg.padding)
				table.insert(fresh, { lo = lo - pad, hi = hi + pad })
			end
		end
	end
	regions = fresh
end

local function contains(region, pos)
	return pos.X >= region.lo.X and pos.X <= region.hi.X
		and pos.Z >= region.lo.Z and pos.Z <= region.hi.Z
		and pos.Y >= region.lo.Y - 25 and pos.Y <= region.hi.Y + 25
end

-- is `pos` inside any region we haven't been told to ignore?
local function inAvoid(pos, skip)
	for idx, r in ipairs(regions) do
		if not (skip and skip[idx]) and contains(r, pos) then
			return true
		end
	end
	return false
end

local function segmentClear(a, b, skip)
	local dist = (b - a).Magnitude
	local steps = math.max(1, math.ceil(dist / 3))
	for i = 0, steps do
		if inAvoid(a:Lerp(b, i / steps), skip) then
			return false
		end
	end
	return true
end

local function pathClear(points, skip)
	for i = 1, #points do
		if inAvoid(points[i].Position, skip) then return false end
		if i > 1 and not segmentClear(points[i - 1].Position, points[i].Position, skip) then
			return false
		end
	end
	return true
end

local function pathLength(points)
	local len = 0
	for i = 2, #points do
		len += (points[i].Position - points[i - 1].Position).Magnitude
	end
	return len
end

---------------------------------------------------------------------------
-- apples / balance
---------------------------------------------------------------------------

local function getApples()
	refreshRegions()
	local folder = Workspace:FindFirstChild(CONFIG.folderName)
	local list = {}
	if not folder then return list end
	for _, d in ipairs(folder:GetDescendants()) do
		if d.Name == CONFIG.appleName and d:IsA("BasePart") and not skipped[d]
			and not inAvoid(d.Position) then
			table.insert(list, d)
		end
	end
	return list
end

local function nearest(apples, from)
	local best, bestDist
	for _, a in ipairs(apples) do
		local dist = (a.Position - from).Magnitude
		if not bestDist or dist < bestDist then
			best, bestDist = a, dist
		end
	end
	return best
end

local function resolveBalanceNode()
	local roots = { player:FindFirstChild("PlayerGui"), game:GetService("StarterGui") }
	for _, root in ipairs(roots) do
		local node = findByPath(root, CONFIG.balancePath)
		if node then return node end
	end
	return nil
end

local function readBalance()
	local node = resolveBalanceNode()
	if not node then return end
	local ok, text = pcall(function() return node.Text end)
	if ok and type(text) == "string" and text ~= "" then
		state.balance = text
	end
end

---------------------------------------------------------------------------
-- walking (pathfinding + avoidance + unstuck)
---------------------------------------------------------------------------

local wanderCheck = 0

local function canWalk(force)
	if state.dead then return false end
	-- someone else grabbed the apple we're heading to: stop walking
	if state.watch and not inWorld(state.watch) then return false end
	-- while wandering, drop everything the moment an apple spawns
	if state.wandering and state.running then
		if os.clock() - wanderCheck > 0.4 then
			wanderCheck = os.clock()
			if #getApples() > 0 then
				state.wandering = false
			end
		end
		local _, _, wr = getChar()
		if wr and state.wanderStartY and wr.Position.Y < state.wanderStartY - 20 then
			state.wandering = false -- falling / off the map: stop walking
		end
		if not state.wandering then return false end
	end
	return state.running or (force and state.needHome)
end

local function computePath(fromPos, target)
	local path = PathfindingService:CreatePath({
		AgentRadius = 2,
		AgentHeight = 5,
		AgentCanJump = true,
		AgentJumpHeight = 10,
		AgentCanClimb = true,
		WaypointSpacing = 4,
	})
	local ok = pcall(function()
		path:ComputeAsync(fromPos, target)
	end)
	if ok and path.Status == Enum.PathStatus.Success then
		return path:GetWaypoints(), path
	end
	return nil, path
end

local function groundNear(x, y, z)
	local hit = Workspace:Raycast(Vector3.new(x, y + 80, z), Vector3.new(0, -400, 0))
	if hit then return hit.Position + Vector3.new(0, 3, 0) end
	return Vector3.new(x, y, z)
end

local function cornersOf(r)
	local m = 3 -- stay a little outside the padded box
	local y = (r.lo.Y + r.hi.Y) / 2
	return {
		groundNear(r.lo.X - m, y, r.lo.Z - m),
		groundNear(r.hi.X + m, y, r.lo.Z - m),
		groundNear(r.hi.X + m, y, r.hi.Z + m),
		groundNear(r.lo.X - m, y, r.hi.Z + m),
	}
end

-- a route that keeps out of the avoid regions; nil if there isn't one
local function planRoute(fromPos, target)
	refreshRegions()

	-- if we start/finish inside a region, don't let that block every route
	local skip = {}
	for idx, r in ipairs(regions) do
		if contains(r, fromPos) or contains(r, target) then
			skip[idx] = true
		end
	end

	local direct = computePath(fromPos, target)
	if direct and pathClear(direct, skip) then
		return direct
	end
	if not direct and #regions == 0 then
		return nil
	end

	-- detour via the corners of each region
	local best, bestLen
	for idx, r in ipairs(regions) do
		if not skip[idx] then
			for _, corner in ipairs(cornersOf(r)) do
				local p1 = computePath(fromPos, corner)
				if p1 and pathClear(p1, skip) then
					local p2 = computePath(corner, target)
					if p2 and pathClear(p2, skip) then
						local len = pathLength(p1) + pathLength(p2)
						if not bestLen or len < bestLen then
							local joined = {}
							for _, wp in ipairs(p1) do table.insert(joined, wp) end
							for _, wp in ipairs(p2) do table.insert(joined, wp) end
							best, bestLen = joined, len
						end
					end
				end
			end
		end
	end
	return best
end

-- Head to one waypoint. Gets unstuck fast:
--   1st stuck check -> jump,  2nd -> back off + strafe around,  3rd -> re-plan.
-- returns "arrived" | "done" | "replan" | "abort"
local function walkToWaypoint(hum, root, wpPos, target, radius, reachDist, force, jump)
	local wpStart = os.clock()
	local lastPos, lastCheck = root.Position, os.clock()
	local stuckLevel = 0

	if jump then
		hum.Jump = true
	end
	hum:MoveTo(wpPos)

	while canWalk(force) and root.Parent do
		if flatDist(root.Position, wpPos) <= reachDist then return "arrived" end
		if flatDist(root.Position, target) <= radius then return "done" end
		if os.clock() - wpStart > 10 then return "replan" end

		if hum.Sit then
			hum.Sit = false
			hum.Jump = true
		end

		if os.clock() - lastCheck >= CONFIG.stuckCheck then
			local moved = flatDist(root.Position, lastPos)
			if moved < CONFIG.stuckDistance then
				stuckLevel += 1
				if stuckLevel == 1 then
					-- First recovery: jump while continuing toward the waypoint.
					hum.Jump = true
					hum:MoveTo(wpPos)
				elseif stuckLevel == 2 then
					-- Second recovery: try a short side-step, then resume the route.
					local dir = (wpPos - root.Position) * Vector3.new(1, 0, 1)
					if dir.Magnitude < 0.1 then
						dir = root.CFrame.LookVector * Vector3.new(1, 0, 1)
					end
					if dir.Magnitude > 0.1 then
						dir = dir.Unit
						local side = Vector3.new(-dir.Z, 0, dir.X)
						local sign = (math.random() < 0.5) and 1 or -1
						local escape = root.Position + side * (4 * sign) + dir * 2
						if not inAvoid(escape) then
							hum.Jump = true
							hum:MoveTo(escape)
							task.wait(0.35)
						end
						hum:MoveTo(wpPos)
					end
				else
					return "replan"
				end
			else
				stuckLevel = 0
			end
			lastPos, lastCheck = root.Position, os.clock()
		end
		task.wait(0.05)
	end
	return "abort"
end

-- Walk to `target` until within `radius` (flat). Returns true if it got there.
local function navigate(hum, root, target, radius, force)
	hum.AutoJumpEnabled = true
	pcall(function()
		hum:SetStateEnabled(Enum.HumanoidStateType.Seated, false) -- never sit in seats
	end)

	local startTime = os.clock()
	local attempt = 0

	while canWalk(force) and root.Parent and os.clock() - startTime < CONFIG.maxWalkTime do
		if hum.Sit then
			hum.Sit = false
			hum.Jump = true
		end
		if flatDist(root.Position, target) <= radius then
			return true
		end

		attempt += 1
		local points = planRoute(root.Position, target)
		if not points then
			-- no pathfinder route: only walk straight if that stays out of the zones
			local skip = {}
			for idx, r in ipairs(regions) do
				if contains(r, root.Position) or contains(r, target) then skip[idx] = true end
			end
			if segmentClear(root.Position, target, skip) then
				points = { { Position = target, Action = Enum.PathWaypointAction.Walk } }
			else
				return false -- can't get there without crossing a minigame
			end
		end

		local replan = false
		for i, wp in ipairs(points) do
			if not canWalk(force) or not root.Parent then return false end
			-- The first waypoint is normally the start position. Skip it only when
			-- it is already under the character; otherwise follow every waypoint.
			if i > 1 or flatDist(root.Position, wp.Position) > 2 then
				local reachDist = (i == #points) and math.max(2.5, radius) or 2.5
				local shouldJump = wp.Action == Enum.PathWaypointAction.Jump
				local result = walkToWaypoint(
					hum, root, wp.Position, target, radius, reachDist, force, shouldJump
				)
				if result == "done" then return true end
				if result == "abort" then return false end
				if result == "replan" then
					replan = true
					break
				end
			end
		end

		if replan or flatDist(root.Position, target) > radius then
			-- every few failed rounds, hop sideways out of a corner
			if attempt % 3 == 0 then
				local ang = math.random() * math.pi * 2
				local side = root.Position + Vector3.new(math.cos(ang), 0, math.sin(ang)) * 6
				if not inAvoid(side) then
					hum.Jump = true
					hum:MoveTo(side)
					task.wait(0.5)
				end
			else
				task.wait(0.05)
			end
		end
	end

	return root.Parent ~= nil and flatDist(root.Position, target) <= radius + 2
end

---------------------------------------------------------------------------
-- HUD
---------------------------------------------------------------------------

local labels = {}
local toggle -- defined below
local unload -- defined below
local updateHud -- defined below

local function buildHud()
	if not CONFIG.showHud then return end
	local parent = (gethui and gethui()) or player:WaitForChild("PlayerGui")

	local old = parent:FindFirstChild("AppleHuntHUD")
	if old then old:Destroy() end

	local gui = Instance.new("ScreenGui")
	gui.Name = "AppleHuntHUD"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 999999
	gui.IgnoreGuiInset = true

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(240, 252)
	frame.Position = UDim2.fromOffset(16, 16)
	frame.BackgroundColor3 = Color3.fromRGB(15, 15, 15)
	frame.BackgroundTransparency = 0.25
	frame.BorderSizePixel = 0
	frame.Parent = gui

	local function label(name, y, color)
		local l = Instance.new("TextLabel")
		l.Name = name
		l.Size = UDim2.new(1, -16, 0, 22)
		l.Position = UDim2.fromOffset(8, y)
		l.BackgroundTransparency = 1
		l.TextColor3 = color
		l.TextXAlignment = Enum.TextXAlignment.Left
		l.Font = Enum.Font.GothamMedium
		l.TextSize = 16
		l.Parent = frame
		return l
	end

	labels.collected = label("Collected", 6, Color3.new(1, 1, 1))
	labels.balance = label("Balance", 30, Color3.fromRGB(130, 255, 150))
	labels.status = label("Status", 54, Color3.fromRGB(255, 200, 120))

	local button = Instance.new("TextButton")
	button.Name = "Toggle"
	button.Size = UDim2.new(1, -16, 0, 36)
	button.Position = UDim2.fromOffset(8, 88)
	button.BorderSizePixel = 0
	button.Font = Enum.Font.GothamBold
	button.TextSize = 18
	button.TextColor3 = Color3.new(1, 1, 1)
	button.Parent = frame
	button.MouseButton1Click:Connect(function()
		toggle()
	end)

	labels.button = button

	local mode = Instance.new("TextButton")
	mode.Name = "Mode"
	mode.Size = UDim2.new(1, -16, 0, 30)
	mode.Position = UDim2.fromOffset(8, 132)
	mode.BorderSizePixel = 0
	mode.BackgroundColor3 = Color3.fromRGB(60, 60, 75)
	mode.Font = Enum.Font.GothamMedium
	mode.TextSize = 14
	mode.TextColor3 = Color3.new(1, 1, 1)
	mode.Parent = frame
	mode.MouseButton1Click:Connect(function()
		state.stayMode = not state.stayMode
		updateHud()
	end)
	labels.mode = mode

	local wander = Instance.new("TextButton")
	wander.Name = "Wander"
	wander.Size = UDim2.new(1, -16, 0, 30)
	wander.Position = UDim2.fromOffset(8, 170)
	wander.BorderSizePixel = 0
	wander.BackgroundColor3 = Color3.fromRGB(60, 60, 75)
	wander.Font = Enum.Font.GothamMedium
	wander.TextSize = 14
	wander.TextColor3 = Color3.new(1, 1, 1)
	wander.Parent = frame
	wander.MouseButton1Click:Connect(function()
		state.wander = not state.wander
		updateHud()
	end)
	labels.wander = wander

	local unloadBtn = Instance.new("TextButton")
	unloadBtn.Name = "Unload"
	unloadBtn.Size = UDim2.new(1, -16, 0, 30)
	unloadBtn.Position = UDim2.fromOffset(8, 208)
	unloadBtn.BorderSizePixel = 0
	unloadBtn.BackgroundColor3 = Color3.fromRGB(110, 40, 40)
	unloadBtn.Font = Enum.Font.GothamMedium
	unloadBtn.TextSize = 14
	unloadBtn.TextColor3 = Color3.new(1, 1, 1)
	unloadBtn.Text = "UNLOAD script"
	unloadBtn.Parent = frame
	unloadBtn.MouseButton1Click:Connect(function()
		unload()
	end)
	gui.Parent = parent
	labels.gui = gui
end

updateHud = function()
	if not labels.gui then return end
	labels.collected.Text = "Collected: " .. state.collected
	labels.balance.Text = "Balance: " .. tostring(state.balance)
	labels.status.Text = state.status
	if labels.mode then
		labels.mode.Text = state.stayMode and "After apple: STAY there" or "After apple: go HOME"
	end
	if labels.wander then
		labels.wander.Text = state.wander and "Idle: WANDER around" or "Idle: stand still"
	end
	if state.running then
		labels.button.Text = "STOP"
		labels.button.BackgroundColor3 = Color3.fromRGB(190, 55, 55)
	else
		labels.button.Text = "START"
		labels.button.BackgroundColor3 = Color3.fromRGB(50, 160, 80)
	end
end

---------------------------------------------------------------------------
-- start / stop
---------------------------------------------------------------------------

toggle = function()
	if state.dead then return end
	if state.running then
		state.running = false
		state.needHome = true
		state.status = "stopping..."
	else
		local _, _, root = getChar()
		origin = root and root.CFrame or nil
		state.needHome = false
		state.running = true
		state.status = "starting"
	end
	updateHud()
end

-- Best-effort client idle activity. This cannot override a game's own
-- server-side AFK timer or guarantee that Roblox will not disconnect you.
-- Keep the periodic input and Idled event fallback independent of path movement.
do
	local VirtualUser = game:GetService("VirtualUser")
	local lastPoke = -1e9

	local function poke()
		if state.dead or os.clock() - lastPoke < 5 then return end
		lastPoke = os.clock()
		local ok, err = pcall(function()
			local camera = Workspace.CurrentCamera
			local cf = camera and camera.CFrame or CFrame.new()
			VirtualUser:CaptureController()
			VirtualUser:Button2Down(Vector2.new(), cf)
			task.wait(0.1)
			VirtualUser:Button2Up(Vector2.new(), cf)
		end)
		if not ok then
			warn("[AppleHunt] anti-idle input failed:", err)
		end
	end

	print("[AppleHunt] client idle activity enabled (best effort)")

	connections.antiIdle = player.Idled:Connect(function(idleTime)
		print("[AppleHunt] idle for", math.floor(idleTime), "s, sending input")
		poke()
	end)

	task.spawn(function()
		while not state.dead do
			poke()
			task.wait(60)
		end
	end)
end

-- Queue a fresh copy after a teleport. A hosted raw script URL is required:
-- the executor cannot reload a local file path after the game teleports.
do
	local queueFn = queue_on_teleport or queueonteleport
	if CONFIG.autoExecuteOnTeleport and type(queueFn) == "function" then
		local url = CONFIG.scriptUrl
		if type(url) == "string" and url ~= "" then
			local queued = "task.wait(2); loadstring(game:HttpGet("
				.. string.format("%q", url)
				.. "))()"
			local ok, err = pcall(queueFn, queued)
			if not ok then
				warn("[AppleHunt] teleport auto-execute queue failed:", err)
			else
				print("[AppleHunt] queued to run again after teleport")
			end
		else
			warn("[AppleHunt] set CONFIG.scriptUrl to a raw hosted script URL to enable auto-execute after teleport")
		end
	end
end

if CONFIG.autoEquipFirstTool then
	equipFirstTool()
	connections.characterAdded = player.CharacterAdded:Connect(function()
		task.wait(0.5)
		equipFirstTool()
	end)
end

connections.input = UserInputService.InputBegan:Connect(function(input, processed)
	if processed or state.dead then return end
	if input.KeyCode == CONFIG.toggleKey then
		toggle()
	end
end)

---------------------------------------------------------------------------
-- main loop
---------------------------------------------------------------------------

-- fully shut the script down: stop loops, release the character, remove every HUD
unload = function()
	if state.dead then return end
	state.running = false
	state.needHome = false
	state.wandering = false
	state.dead = true

	local _, hum, root = getChar()
	if hum and root then
		pcall(function()
			hum:MoveTo(root.Position) -- cancel any walk in progress
			hum:SetStateEnabled(Enum.HumanoidStateType.Seated, true) -- undo our seat block
		end)
		root.Anchored = false
	end

	for _, conn in pairs(connections) do
		pcall(function()
			conn:Disconnect()
		end)
	end

	-- remove this HUD and any leftover HUD from duplicate copies
	local containers = { player:FindFirstChild("PlayerGui") }
	if gethui then
		local okHui, hui = pcall(gethui)
		if okHui and hui then table.insert(containers, hui) end
	end
	local okCore, core = pcall(function()
		return game:GetService("CoreGui")
	end)
	if okCore and core then table.insert(containers, core) end
	for _, container in ipairs(containers) do
		for _, g in ipairs(container:GetChildren()) do
			if g.Name == "AppleHuntHUD" then
				pcall(function()
					g:Destroy()
				end)
			end
		end
	end
	labels.gui = nil

	ENV.AppleHuntStop = nil
	ENV.AppleHuntRegistry = {}
	print("[AppleHunt] unloaded")
end
ENV.AppleHuntStop = unload
table.insert(ENV.AppleHuntRegistry, unload)

-- remote logger: installs 3 seconds after execution, prints every
-- FireServer / InvokeServer call the client makes
task.delay(3, function()
	if ENV.AppleHuntRemoteHook then return end -- don't stack hooks on re-execute
	if not hookmetamethod or not getnamecallmethod then return end
	ENV.AppleHuntRemoteHook = true

	local wrap = newcclosure or function(f) return f end
	local old
	old = hookmetamethod(game, "__namecall", wrap(function(self, ...)
		local m = getnamecallmethod()
		if m == "FireServer" or m == "InvokeServer" then
			print(m, self:GetFullName(), ...)
		end
		return old(self, ...)
	end))
end)

-- balance lookup: exact path first, then search for the shop's Balance label
readBalance = function()
	local gui = player:FindFirstChild("PlayerGui")
	local node = gui and findByPath(gui, CONFIG.balancePath)
	if not node and gui then
		local shop = gui:FindFirstChild("FallShop", true)
		local bal = shop and shop:FindFirstChild("Balance", true)
		node = bal and (bal:FindFirstChild("Content") or bal)
	end
	if node then
		local ok, text = pcall(function()
			return node.Text
		end)
		if ok and text ~= nil and tostring(text) ~= "" then
			state.balance = tostring(text)
		end
	end
end

buildHud()
readBalance()
updateHud()

-- keep the balance live (the shop UI can load after the script starts)
task.spawn(function()
	while not state.dead do
		readBalance()
		updateHud()
		task.wait(0.5)
	end
end)

-----------------------------------------------------------------------
-- idle behaviour: acts like someone bored, hanging out alone
-----------------------------------------------------------------------

-- floor under (x, z) near height y; nil if there's nothing there (void) or it's water
local function findGround(x, y, z)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { player.Character }
	local hit = Workspace:Raycast(Vector3.new(x, y + 8, z), Vector3.new(0, -60, 0), params)
	if not hit or hit.Material == Enum.Material.Water then
		return nil
	end
	return hit.Position
end

-- a spot is safe when it and a ring around it all have floor at about the same
-- height (so: no ledges, no edges of the map, no water)
local function safeSpot(spot)
	local offsets = { { 0, 0 }, { 4, 0 }, { -4, 0 }, { 0, 4 }, { 0, -4 }, { 3, 3 }, { -3, -3 } }
	for _, o in ipairs(offsets) do
		local g = findGround(spot.X + o[1], spot.Y, spot.Z + o[2])
		if not g or math.abs(g.Y - spot.Y) > 4 then
			return false
		end
	end
	return true
end

-- a route is fine if it isn't a huge detour, never drops far, and stays over floor
local function routeSafe(route, fromPos, goal)
	if not route then return false end
	if pathLength(route) > (goal - fromPos).Magnitude * 1.8 + 6 then return false end
	for i, wp in ipairs(route) do
		if wp.Position.Y < fromPos.Y - 12 then return false end
		if i % 2 == 0 and not findGround(wp.Position.X, wp.Position.Y, wp.Position.Z) then
			return false
		end
	end
	return true
end

local function idleFor(minS, maxS, label)
	state.status = label
	updateHud()
	waitUntil(minS + math.random() * (maxS - minS), function()
		return #getApples() > 0
	end)
end

local function walkWander(hum, root, target, radius)
	state.wanderStartY = root.Position.Y
	state.wandering = true
	navigate(hum, root, target, radius)
	state.wandering = false
end

-- walk to a random safe spot minD..maxD studs away; false if none was found
local function stroll(minD, maxD, label)
	local char, hum, root = getChar()
	if not char then return false end

	state.wanderAnchor = state.wanderAnchor or root.Position
	local base = root.Position
	if flatDist(base, state.wanderAnchor) > CONFIG.wanderLeash then
		base = state.wanderAnchor -- drifted too far: head back toward where we started idling
	end

	for _ = 1, 10 do
		local ang = math.random() * math.pi * 2
		local d = minD + math.random() * (maxD - minD)
		local g = findGround(base.X + math.cos(ang) * d, root.Position.Y, base.Z + math.sin(ang) * d)
		if g and not inAvoid(g) and safeSpot(g) and segmentClear(root.Position, g) then
			local route = planRoute(root.Position, g + Vector3.new(0, 3, 0))
			if routeSafe(route, root.Position, g) then
				state.status = label
				updateHud()
				walkWander(hum, root, g, 3)
				return true
			end
		end
	end
	return false
end

-- one "moment" of idle life, picked at random like a bored person would
local wanderOnce
wanderOnce = function()
	local char, hum, root = getChar()
	if not char then return end

	local roll = math.random()
	if roll < 0.40 then
		idleFor(4, 14, "hanging out")
	elseif roll < 0.55 then
		if math.random() < 0.5 then hum.Jump = true end
		idleFor(2, 6, "bored")
	elseif roll < 0.75 then
		if not stroll(2, 5, "shuffling around") then idleFor(2, 5, "hanging out") end
		if state.running then idleFor(1, 4, "hanging out") end
	elseif roll < 0.93 then
		if not stroll(8, 22, "strolling") then idleFor(2, 5, "hanging out") end
		if state.running then idleFor(2, 8, "hanging out") end
	else
		-- pace: walk out a bit, pause, then wander back near where we were
		local startPos = root.Position
		if stroll(6, 12, "pacing") and state.running and #getApples() == 0 then
			idleFor(1, 3, "thinking")
			local c2, h2, r2 = getChar()
			if c2 and state.running and #getApples() == 0 and safeSpot(startPos) then
				state.status = "pacing back"
				updateHud()
				walkWander(h2, r2, startPos, 3)
			end
		else
			idleFor(2, 5, "hanging out")
		end
	end
end

local function goHome(force)
	local char, hum, root = getChar()
	if not (char and origin) then return end
	if not force then
		waitUntil(0.3 + math.random() * 0.6) -- don't turn around instantly
	end
	state.status = "walking home"
	updateHud()
	local ok = navigate(hum, root, origin.Position, 4, force)
	if not ok and force and state.needHome then
		char:PivotTo(origin) -- stuck for good: last resort
	end
end

task.spawn(function()
	while not state.dead do
		updateHud()

		if not state.running then
			if state.needHome then
				goHome(true)
				state.needHome = false
				origin = nil
			end
			state.status = "stopped"
			task.wait(0.2)
			continue
		end

		local char, hum, root = getChar()
		if not char then
			state.status = "waiting for character"
			task.wait(0.25)
			continue
		end
		origin = origin or root.CFrame

		local apple = nearest(getApples(), root.Position)
		if not apple then
			state.status = "no apples, watching"
			table.clear(skipped)
			updateHud()
			if state.wander then
				wanderOnce()
			else
				waitUntil(CONFIG.rescanDelay)
			end
			continue
		end

		state.wanderAnchor = nil
		state.status = "noticed apple"
		updateHud()
		waitUntil(0.4 + math.random() * 0.9, function() -- reaction time
			return not inWorld(apple)
		end)

		local taken = not inWorld(apple)
		local reached = false
		if not taken then
			state.status = "walking to apple"
			updateHud()
			state.watch = apple
			reached = navigate(hum, root, apple.Position, 2 + math.random())
			state.watch = nil
			taken = not inWorld(apple)
		end

		if taken then
			-- beaten to it: don't wander to an empty spot, just look for the next one
			if state.running then
				state.status = "apple taken, rescanning"
				updateHud()
				if #getApples() > 0 then
					continue -- another apple is up, go straight for it
				end
			end
		elseif reached and state.running then
			if apple.Position.Y - root.Position.Y > 3 then
				hum.Jump = true
			end
			if CONFIG.useFireTouch and firetouchinterest then
				pcall(function()
					firetouchinterest(root, apple, 0)
					firetouchinterest(root, apple, 1)
				end)
			end
			state.status = "collecting"
			updateHud()
			local got = waitUntil(CONFIG.collectTimeout, function()
				return not inWorld(apple)
			end)
			if got then
				state.collected += 1
			elseif state.running then
				skipped[apple] = true
			end
		elseif state.running then
			skipped[apple] = true -- couldn't get there safely
		end

		readBalance()
		updateHud()

		if state.running then
			if not state.stayMode then
				goHome(false)
			end
		end
		if state.running then
			state.status = state.stayMode and "staying at apple spot" or "waiting at home"
			updateHud()
			waitUntil(CONFIG.homeWait * (0.7 + math.random() * 0.8))
		end
	end

	if labels.gui then labels.gui:Destroy() end
end)