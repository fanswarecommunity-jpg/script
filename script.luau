-- AimAssist.luau  --  run from an executor that provides mousemoverel
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
local CONFIG_FILE = "aim_assist_config.json"

-- Executor capabilities. nil = UNSET (feature gated), never a fake function.
local moveMouseRel = mousemoverel
local DrawingNew = Drawing and Drawing.new
local mouseClick = mouse1click
local windowActive = isrbxactive or iswindowactive -- optional; nil = skip the focus check
local AIM_BUTTON = Enum.UserInputType.MouseButton2 -- aimbot and triggerbot only while this is held
local DRAW_COLOR = Color3.fromRGB(255, 130, 200)

-- ---------------------------------------------------------------- config
local DEFAULTS = {
	smoothness = 8,           -- 1 = instant snap, higher = slower, softer
	stickiness = 50,          -- 0..100, see keepLockRadius()
	fovRadiusPx = 200,        -- aimbot: screen radius around the cursor for acquiring targets
	maxStepPx = 60,           -- cap on mouse movement per frame
	aimYOffsetPx = 0,         -- added to target Y (screen space, +down)
	maxDistanceStuds = 1000,
	teamCheck = true,
	aimPart = "Head",
	esp = false,              -- click toggle: boxes
	triggerbot = false,       -- click toggle: fires only while AIM_BUTTON is held
	triggerTolerance = 1.0,   -- multiplier on the head's projected radius (1.0 = on the head)
	triggerIntervalMs = 100,  -- min time between clicks; weapon-dependent, uncalibrated
	enableKey = "F6",
	disableKey = "F7",        -- same as enableKey => single toggle key
	uiKey = "RightShift",     -- show/hide window
}

local function validKeyName(name)
	if type(name) ~= "string" then return false end
	local ok, kc = pcall(function() return Enum.KeyCode[name] end)
	return ok and kc ~= nil
end

local function loadConfig()
	local cfg = table.clone(DEFAULTS)
	if readfile and isfile then
		local ok, raw = pcall(function()
			if isfile(CONFIG_FILE) then return readfile(CONFIG_FILE) end
			return nil
		end)
		if ok and raw then
			local ok2, data = pcall(HttpService.JSONDecode, HttpService, raw)
			if ok2 and type(data) == "table" then
				for k, default in pairs(DEFAULTS) do
					if type(data[k]) == type(default) then cfg[k] = data[k] end
				end
			end
		end
	end
	for _, k in ipairs({ "enableKey", "disableKey", "uiKey" }) do
		if not validKeyName(cfg[k]) then cfg[k] = DEFAULTS[k] end
	end
	return cfg
end

local function saveConfig(cfg)
	if not writefile then return false end
	local ok = pcall(function()
		writefile(CONFIG_FILE, HttpService:JSONEncode(cfg))
	end)
	return ok
end

local cfg = loadConfig()

-- ---------------------------------------------------------------- pure logic
local function smoothStep(dx, dy, smoothness, maxStep)
	local s = math.max(1, smoothness)
	local sx, sy = dx / s, dy / s
	local mag = math.sqrt(sx * sx + sy * sy)
	if maxStep > 0 and mag > maxStep then
		local k = maxStep / mag
		sx, sy = sx * k, sy * k
	end
	return sx, sy
end

-- Locked target is kept while it stays within this screen radius of the cursor.
local function keepLockRadius(stickiness, fov)
	return fov * (1 + math.clamp(stickiness, 0, 100) / 100)
end

-- Frames the lock survives when the target is momentarily invalid (0..15).
local function lockGraceFrames(stickiness)
	return math.floor(math.clamp(stickiness, 0, 100) / 100 * 15)
end

-- Screen-space rectangle of a world-space oriented box. Returns nil if any corner is
-- behind the camera or the result is not finite/plausible.
local function projectBox(cam, cf, size)
	local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
	local h = size / 2
	for _, sx in ipairs({ -1, 1 }) do
		for _, sy in ipairs({ -1, 1 }) do
			for _, sz in ipairs({ -1, 1 }) do
				local v = cam:WorldToViewportPoint(cf:PointToWorldSpace(Vector3.new(h.X * sx, h.Y * sy, h.Z * sz)))
				if v.Z <= 0 then return nil end
				minX, minY = math.min(minX, v.X), math.min(minY, v.Y)
				maxX, maxY = math.max(maxX, v.X), math.max(maxY, v.Y)
			end
		end
	end
	if minX ~= minX or minY ~= minY or maxX ~= maxX or maxY ~= maxY then return nil end
	if maxX - minX > 20000 or maxY - minY > 20000 then return nil end
	return minX, minY, maxX, maxY
end

-- Is the viewport center inside the head's projected circle (radius * tolerance)?
local function headOnCenter(centerDistPx, headRadiusPx, tolerance)
	return centerDistPx <= math.max(0, headRadiusPx * tolerance)
end

-- ---------------------------------------------------------------- targeting
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = true

local function getAimPart(player)
	if player == LocalPlayer then return nil end
	if cfg.teamCheck and player.Team ~= nil and player.Team == LocalPlayer.Team then return nil end
	local char = player.Character
	if not char then return nil end
	local hum = char:FindFirstChildOfClass("Humanoid")
	if not hum or hum.Health <= 0 then return nil end
	local part = char:FindFirstChild(cfg.aimPart)
	if not part or not part:IsA("BasePart") then return nil end
	return part
end

-- Alive, team-checked enemy character (not the local player), or nil.
local function getEspCharacter(player)
	if player == LocalPlayer then return nil end
	if cfg.teamCheck and player.Team ~= nil and player.Team == LocalPlayer.Team then return nil end
	local char = player.Character
	if not char then return nil end
	local hum = char:FindFirstChildOfClass("Humanoid")
	if not hum or hum.Health <= 0 then return nil end
	return char
end

local function screenPoint(part)
	local cam = workspace.CurrentCamera
	if not cam then return nil end
	local pos = part.Position
	if (pos - cam.CFrame.Position).Magnitude > cfg.maxDistanceStuds then return nil end
	local v, onScreen = cam:WorldToViewportPoint(pos)
	if not onScreen or v.Z <= 0 then return nil end
	return Vector2.new(v.X, v.Y)
end

-- Wall check is always on: no camera = cannot prove visibility = not visible.
local function isVisible(part)
	local cam = workspace.CurrentCamera
	if not cam then return false end
	local origin = cam.CFrame.Position
	local filter = {}
	if LocalPlayer.Character then filter[1] = LocalPlayer.Character end
	rayParams.FilterDescendantsInstances = filter
	local hit = workspace:Raycast(origin, part.Position - origin, rayParams)
	return hit == nil or hit.Instance:IsDescendantOf(part.Parent)
end

local function pickNearest(cursor, radius)
	local best, bestPart, bestPoint, bestD
	for _, p in ipairs(Players:GetPlayers()) do
		local part = getAimPart(p)
		if part then
			local sp = screenPoint(part)
			if sp then
				local d = (sp - cursor).Magnitude
				if d <= radius and (bestD == nil or d < bestD) and isVisible(part) then
					best, bestPart, bestPoint, bestD = p, part, sp, d
				end
			end
		end
	end
	return best, bestPart, bestPoint
end

-- ---------------------------------------------------------------- state
local state = {
	enabled = false,
	status = "disabled",
	lockedPlayer = nil,
	grace = 0,
	accX = 0,
	accY = 0,
	rebinding = nil,
	unloaded = false,
}

local connections = {}
local function bind(signal, fn)
	local c = signal:Connect(fn)
	connections[#connections + 1] = c
	return c
end

local function resetLock()
	state.lockedPlayer = nil
	state.grace = 0
	state.accX, state.accY = 0, 0
end

-- ---------------------------------------------------------------- ESP
local espBoxes = {}

local function removeDrawing(obj)
	if obj then pcall(function() obj:Remove() end) end
end

local function removeEspBox(player)
	removeDrawing(espBoxes[player])
	espBoxes[player] = nil
end

local function updateEsp()
	if not DrawingNew then return end
	local cam = workspace.CurrentCamera
	if not (cfg.esp and cam) then
		for _, box in pairs(espBoxes) do box.Visible = false end
		return
	end
	for _, p in ipairs(Players:GetPlayers()) do
		local box = espBoxes[p]
		local minX, minY, maxX, maxY
		local char = getEspCharacter(p)
		if char then
			local cf, size = char:GetBoundingBox()
			if (cf.Position - cam.CFrame.Position).Magnitude <= cfg.maxDistanceStuds then
				minX, minY, maxX, maxY = projectBox(cam, cf, size)
			end
		end
		if minX then
			if not box then
				box = DrawingNew("Square")
				box.Filled = false
				box.Thickness = 1
				box.Color = DRAW_COLOR
				box.Transparency = 1
				espBoxes[p] = box
			end
			box.Position = Vector2.new(minX, minY)
			box.Size = Vector2.new(maxX - minX, maxY - minY)
			box.Visible = true
		elseif box then
			box.Visible = false
		end
	end
end

bind(Players.PlayerRemoving, removeEspBox)

-- ---------------------------------------------------------------- aim loop
local function step()
	if not state.enabled then
		state.status = "disabled"
		resetLock()
		return
	end
	if not moveMouseRel then
		state.status = "enabled, but mousemoverel is missing in this executor"
		return
	end
	if not UserInputService:IsMouseButtonPressed(AIM_BUTTON) then
		state.status = "armed, hold right click to aim"
		resetLock()
		return
	end

	local cursor = UserInputService:GetMouseLocation()
	local target, part, point

	if state.lockedPlayer then
		local lp = state.lockedPlayer
		local lpart = getAimPart(lp)
		local lpoint = lpart and screenPoint(lpart)
		if lpart and lpoint
			and (lpoint - cursor).Magnitude <= keepLockRadius(cfg.stickiness, cfg.fovRadiusPx)
			and isVisible(lpart) then
			target, part, point = lp, lpart, lpoint
			state.grace = lockGraceFrames(cfg.stickiness)
		elseif state.grace > 0 then
			state.grace -= 1
			state.status = "holding lock"
			return
		else
			resetLock()
		end
	end

	if not target then
		target, part, point = pickNearest(cursor, cfg.fovRadiusPx)
		if not target then
			state.status = "armed, no visible target"
			state.accX, state.accY = 0, 0
			return
		end
		state.lockedPlayer = target
		state.grace = lockGraceFrames(cfg.stickiness)
	end

	local dx = point.X - cursor.X
	local dy = (point.Y + cfg.aimYOffsetPx) - cursor.Y
	local sx, sy = smoothStep(dx, dy, cfg.smoothness, cfg.maxStepPx)
	state.accX += sx
	state.accY += sy
	local mx = state.accX >= 0 and math.floor(state.accX) or math.ceil(state.accX)
	local my = state.accY >= 0 and math.floor(state.accY) or math.ceil(state.accY)
	state.accX -= mx
	state.accY -= my
	if mx ~= 0 or my ~= 0 then
		moveMouseRel(mx, my)
	end
	state.status = "tracking " .. target.Name
end

-- ---------------------------------------------------------------- UI
local function create(class, props, parent)
	local o = Instance.new(class)
	for k, v in pairs(props) do o[k] = v end
	o.Parent = parent
	return o
end

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "AimAssistUI"
screenGui.ResetOnSpawn = false
screenGui.IgnoreGuiInset = true
screenGui.DisplayOrder = 1000

do
	local parent
	if gethui then
		local ok, h = pcall(gethui)
		if ok and h then parent = h end
	end
	parent = parent or CoreGui
	local ok = pcall(function() screenGui.Parent = parent end)
	if not ok or screenGui.Parent == nil then
		screenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")
	end
end

local BG, PANEL, ACCENT, TEXT = Color3.fromRGB(24, 22, 32), Color3.fromRGB(38, 34, 52),
	DRAW_COLOR, Color3.fromRGB(235, 230, 245)

local window = create("Frame", {
	Name = "Window", Size = UDim2.fromOffset(280, 544), Position = UDim2.fromOffset(40, 60),
	BackgroundColor3 = BG, BorderSizePixel = 0,
}, screenGui)
create("UICorner", { CornerRadius = UDim.new(0, 8) }, window)

local titleBar = create("TextLabel", {
	Size = UDim2.new(1, 0, 0, 28), BackgroundColor3 = PANEL, BorderSizePixel = 0,
	Text = "  Aim Assist", TextColor3 = ACCENT, TextXAlignment = Enum.TextXAlignment.Left,
	Font = Enum.Font.GothamBold, TextSize = 14,
}, window)
create("UICorner", { CornerRadius = UDim.new(0, 8) }, titleBar)

local statusLabel = create("TextLabel", {
	Position = UDim2.fromOffset(12, 460), Size = UDim2.new(1, -24, 0, 32), BackgroundTransparency = 1,
	TextColor3 = TEXT, TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
	TextWrapped = true, Font = Enum.Font.Gotham, TextSize = 12, Text = "",
}, window)

local flashText, flashUntil = nil, 0
local function notify(msg)
	flashText, flashUntil = msg, os.clock() + 3
end

-- dragging by title bar
do
	local dragging, startMouse, startPos = false, nil, nil
	bind(titleBar.InputBegan, function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 then
			dragging = true
			startMouse = Vector2.new(i.Position.X, i.Position.Y)
			startPos = window.Position
		end
	end)
	bind(UserInputService.InputChanged, function(i)
		if dragging and i.UserInputType == Enum.UserInputType.MouseMovement then
			local d = Vector2.new(i.Position.X, i.Position.Y) - startMouse
			window.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
				startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end)
	bind(UserInputService.InputEnded, function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 then dragging = false end
	end)
end

local function addSlider(y, label, key, lo, hi, integer)
	local title = create("TextLabel", {
		Position = UDim2.fromOffset(12, y), Size = UDim2.new(1, -24, 0, 16), BackgroundTransparency = 1,
		TextColor3 = TEXT, TextXAlignment = Enum.TextXAlignment.Left, Font = Enum.Font.Gotham, TextSize = 12,
	}, window)
	local bar = create("Frame", {
		Position = UDim2.fromOffset(12, y + 20), Size = UDim2.new(1, -24, 0, 12),
		BackgroundColor3 = PANEL, BorderSizePixel = 0,
	}, window)
	create("UICorner", { CornerRadius = UDim.new(0, 6) }, bar)
	local fill = create("Frame", { Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = ACCENT, BorderSizePixel = 0 }, bar)
	create("UICorner", { CornerRadius = UDim.new(0, 6) }, fill)

	local function render()
		local a = (cfg[key] - lo) / (hi - lo)
		fill.Size = UDim2.new(math.clamp(a, 0, 1), 0, 1, 0)
		title.Text = string.format("%s: %s", label, integer and tostring(cfg[key]) or string.format("%.1f", cfg[key]))
	end
	local function setFromX(x)
		local a = math.clamp((x - bar.AbsolutePosition.X) / math.max(1, bar.AbsoluteSize.X), 0, 1)
		local v = lo + a * (hi - lo)
		cfg[key] = integer and math.floor(v + 0.5) or math.floor(v * 10 + 0.5) / 10
		render()
	end
	local dragging = false
	bind(bar.InputBegan, function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 then
			dragging = true
			setFromX(i.Position.X)
		end
	end)
	bind(UserInputService.InputChanged, function(i)
		if dragging and i.UserInputType == Enum.UserInputType.MouseMovement then setFromX(i.Position.X) end
	end)
	bind(UserInputService.InputEnded, function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 then dragging = false end
	end)
	render()
end

local function addButton(x, y, w, text, onClick)
	local b = create("TextButton", {
		Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, 24), BackgroundColor3 = PANEL,
		BorderSizePixel = 0, Text = text, TextColor3 = TEXT, Font = Enum.Font.Gotham, TextSize = 12,
		AutoButtonColor = true,
	}, window)
	create("UICorner", { CornerRadius = UDim.new(0, 6) }, b)
	bind(b.MouseButton1Click, onClick)
	return b
end

-- Click toggle bound to a boolean config key. precheck(wantOn) -> ok, reason; a failed
-- precheck keeps the toggle OFF and shows the reason in the status line.
local function addToggle(x, y, w, label, key, precheck)
	local btn
	local function refresh()
		btn.Text = label .. ": " .. (cfg[key] and "ON" or "OFF")
	end
	btn = addButton(x, y, w, "", function()
		local want = not cfg[key]
		if precheck then
			local ok, why = precheck(want)
			if not ok then
				notify(why)
				return
			end
		end
		cfg[key] = want
		refresh()
	end)
	refresh()
	return refresh
end

addSlider(38, "Smoothness (1 = snap)", "smoothness", 1, 40, false)
addSlider(78, "Stickiness", "stickiness", 0, 100, true)
addSlider(118, "FOV radius (px)", "fovRadiusPx", 20, 800, true)
addSlider(158, "Max step (px/frame)", "maxStepPx", 1, 200, true)
addSlider(198, "Aim Y offset (px)", "aimYOffsetPx", -100, 100, true)
addSlider(238, "Max distance (studs)", "maxDistanceStuds", 50, 3000, true)
addSlider(278, "Trigger head tolerance (x)", "triggerTolerance", 0.2, 3, false)
addSlider(318, "Trigger interval (ms)", "triggerIntervalMs", 30, 500, true)

addToggle(12, 362, 126, "Team check", "teamCheck")
addToggle(142, 362, 126, "ESP boxes", "esp", function(want)
	if want and not DrawingNew then
		return false, "ESP needs the Drawing library (missing in this executor)"
	end
	return true
end)
addToggle(12, 394, 126, "Triggerbot", "triggerbot", function(want)
	if want and not mouseClick then
		return false, "triggerbot needs mouse1click (missing in this executor)"
	end
	return true
end)

local enableBtn, disableBtn
local function refreshKeyButtons()
	enableBtn.Text = "Enable: " .. (state.rebinding == "enableKey" and "press key..." or cfg.enableKey)
	disableBtn.Text = "Disable: " .. (state.rebinding == "disableKey" and "press key..." or cfg.disableKey)
end
enableBtn = addButton(12, 426, 126, "", function() state.rebinding = "enableKey"; refreshKeyButtons() end)
disableBtn = addButton(142, 426, 126, "", function() state.rebinding = "disableKey"; refreshKeyButtons() end)
refreshKeyButtons()

local function unload()
	if state.unloaded then return end
	state.unloaded = true
	state.enabled = false
	for _, c in ipairs(connections) do c:Disconnect() end
	table.clear(connections)
	for p in pairs(espBoxes) do removeEspBox(p) end
	screenGui:Destroy()
end

addButton(12, 504, 82, "Save", function()
	notify(saveConfig(cfg) and "saved" or "save failed (no writefile?)")
end)
addButton(100, 504, 82, "Hide", function() window.Visible = false end)
addButton(188, 504, 80, "Unload", unload)

-- Saved config may have features on: re-check capabilities, fall back to OFF visibly.
if cfg.esp and not DrawingNew then
	cfg.esp = false
	notify("ESP needs the Drawing library (missing in this executor)")
end
if cfg.triggerbot and not mouseClick then
	cfg.triggerbot = false
	notify("triggerbot needs mouse1click (missing in this executor)")
end

-- ---------------------------------------------------------------- triggerbot
local triggerLast = 0
local triggerStatus = nil

local function headRadiusPx(cam, head)
	local a = cam:WorldToViewportPoint(head.Position)
	local b = cam:WorldToViewportPoint(head.Position + cam.CFrame.RightVector * (head.Size.X / 2))
	return math.max(1, (Vector2.new(b.X, b.Y) - Vector2.new(a.X, a.Y)).Magnitude)
end

local function cursorOverWindow()
	if not window.Visible then return false end
	local m = UserInputService:GetMouseLocation()
	local p, s = window.AbsolutePosition, window.AbsoluteSize
	return m.X >= p.X and m.X <= p.X + s.X and m.Y >= p.Y and m.Y <= p.Y + s.Y
end

-- Enemy whose Head is on screen center AND visible through the wall-check ray, or nil.
local function findTriggerTarget()
	local cam = workspace.CurrentCamera
	if not cam then return nil end
	local center = cam.ViewportSize / 2
	for _, p in ipairs(Players:GetPlayers()) do
		local char = getEspCharacter(p)
		local head = char and char:FindFirstChild("Head")
		if head and head:IsA("BasePart") then
			local sp = screenPoint(head) -- also applies Max distance and on-screen checks
			if sp and headOnCenter((sp - center).Magnitude, headRadiusPx(cam, head), cfg.triggerTolerance)
				and isVisible(head) then
				return p
			end
		end
	end
	return nil
end

local function updateTrigger()
	if not cfg.triggerbot then
		triggerStatus = nil
		return
	end
	if not mouseClick then
		triggerStatus = "mouse1click missing"
		return
	end
	if not UserInputService:IsMouseButtonPressed(AIM_BUTTON) then
		triggerStatus = "waiting, hold right click to aim"
		return
	end
	if windowActive then
		local ok, active = pcall(windowActive)
		if ok and not active then
			triggerStatus = "paused, game window not focused"
			return
		end
	end
	if UserInputService:GetFocusedTextBox() or cursorOverWindow() then
		triggerStatus = "paused, typing or cursor over UI"
		return
	end
	local target = findTriggerTarget()
	if not target then
		triggerStatus = "no head on center"
		return
	end
	local now = os.clock()
	if now - triggerLast >= cfg.triggerIntervalMs / 1000 then
		triggerLast = now
		mouseClick()
		triggerStatus = "firing at " .. target.Name
	else
		triggerStatus = "cooldown (" .. target.Name .. ")"
	end
end

-- ---------------------------------------------------------------- input + main loop
bind(UserInputService.InputBegan, function(input)
	if input.UserInputType ~= Enum.UserInputType.Keyboard then return end
	if UserInputService:GetFocusedTextBox() then return end
	local name = input.KeyCode.Name

	if state.rebinding then
		if input.KeyCode ~= Enum.KeyCode.Escape and input.KeyCode ~= Enum.KeyCode.Unknown then
			cfg[state.rebinding] = name
		end
		state.rebinding = nil
		refreshKeyButtons()
		return
	end

	if name == cfg.enableKey then
		state.enabled = (cfg.enableKey == cfg.disableKey) and not state.enabled or true
		resetLock()
	elseif name == cfg.disableKey then
		state.enabled = false
		resetLock()
	elseif name == cfg.uiKey then
		window.Visible = not window.Visible
	end
end)

local function guard(fn)
	local ok, err = pcall(fn)
	if not ok then state.status = "error: " .. tostring(err) end
end

bind(RunService.RenderStepped, function()
	if state.unloaded then return end
	guard(updateEsp)
	guard(updateTrigger)
	guard(step)

	local text = (state.enabled and "ON  | " or "OFF | ") .. state.status
	if triggerStatus then
		text ..= "\nTrigger: " .. triggerStatus
	end
	if flashText and os.clock() < flashUntil then text = flashText end
	if statusLabel.Text ~= text then statusLabel.Text = text end
end)
