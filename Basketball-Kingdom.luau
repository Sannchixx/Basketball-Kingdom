--// Basketball Hub v9
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local UIS = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")

local lp = Players.LocalPlayer
local Remote = RS:WaitForChild("BasketballRemote")

-- закрыть предыдущий запуск
local genv = (getgenv and getgenv()) or _G
if genv.BBallHubUnload then pcall(genv.BBallHubUnload) end

--------------------------------------------------------------------
-- КОНФИГ
--------------------------------------------------------------------
local FILE = "BBallHub9.json"
local DEFAULT = {
    Toggles = {
        BallToHand = false, AutoShoot = false, AutoSteal = false,
        AutoBlock = false, SafeShoot = false, LogRemote = false,
        StealReturn = true, BlockReturn = false,
    },
    Binds = {
        BallToHand = "F4", AutoShoot = "F2", AutoSteal = "F3",
        AutoBlock = "F5", SafeShoot = "F6", Menu = "RightShift",
    },
    Values = {
        PickupRange = 20, ShootRange = 50, StealRange = 80, ShootPower = 0.96,
        AimDelay = 0.15, BlockRange = 200, BlockSafeDist = 14, BlockHold = 0,
        SafeStep = 8, StealInterval = 0.05, StealDist = 0.3, StealTime = 3,
        StealDelay = 0.05, BlockDist = 2.8,
    },
    Text = {
        StealAction = "Steal", StealEnd = "", PickupAction = "",
        BlockAction = "Block", BlockEndAction = "BlockEnd",
    },
}

local function deepCopy(t)
    local r = {}
    for k, v in pairs(t) do
        r[k] = type(v) == "table" and deepCopy(v) or v
    end
    return r
end

local Config = deepCopy(DEFAULT)
pcall(function()
    if isfile and isfile(FILE) then
        local data = HttpService:JSONDecode(readfile(FILE))
        for sec, tbl in pairs(DEFAULT) do
            if type(data[sec]) == "table" then
                for k, v in pairs(tbl) do
                    local got = data[sec][k]
                    if got ~= nil and type(got) == type(v) then
                        Config[sec][k] = got
                    end
                end
            end
        end
    end
end)

local function save()
    pcall(function()
        if writefile then writefile(FILE, HttpService:JSONEncode(Config)) end
    end)
end

local T, V, TX = Config.Toggles, Config.Values, Config.Text

--------------------------------------------------------------------
-- СОСТОЯНИЕ
--------------------------------------------------------------------
local alive = true
local conns = {}
local function track(c) table.insert(conns, c) return c end

local lastShot, lastPick = 0, 0
local picking, shooting, stealing, blocking = false, false, false, false
local LEAD = 0.08 -- упреждение по скорости цели (сек)

--------------------------------------------------------------------
-- ЛОГ REMOTE
--------------------------------------------------------------------
local hooked = false
local function setupLog()
    if hooked then return end
    if not (hookmetamethod and newcclosure and getnamecallmethod) then
        warn("[BBALL] hookmetamethod недоступен в этом executor")
        return
    end
    hooked = true
    local old
    old = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
        if alive and T.LogRemote and self == Remote and getnamecallmethod() == "FireServer" then
            local n = select("#", ...)
            local parts = {}
            for i = 1, n do
                parts[i] = tostring((select(i, ...)))
            end
            print("[BBALL]", table.concat(parts, ", "))
        end
        return old(self, ...)
    end))
end
if T.LogRemote then setupLog() end

--------------------------------------------------------------------
-- ХЕЛПЕРЫ
--------------------------------------------------------------------
local function hrpOf(plr)
    local ch = plr and plr.Character
    return ch and ch:FindFirstChild("HumanoidRootPart")
end

local function ownerOf(inst)
    local p = inst
    while p and p ~= workspace do
        local pl = Players:GetPlayerFromCharacter(p)
        if pl then return pl end
        p = p.Parent
    end
    return nil
end

local ballCache, ballT = {}, 0
local function getBalls()
    if tick() - ballT < 1 then return ballCache end
    ballT = tick()
    local res, seen = {}, {}
    for _, d in ipairs(workspace:GetDescendants()) do
        local n = d.Name:lower()
        if n:find("ball") and not n:find("hoop") then
            local part
            if d:IsA("BasePart") then
                part = d
            elseif d:IsA("Model") then
                part = d.PrimaryPart or d:FindFirstChildWhichIsA("BasePart")
            end
            if part and not seen[part] and not (part.Anchored and not ownerOf(part)) then
                seen[part] = true
                table.insert(res, part)
            end
        end
    end
    ballCache = res
    return res
end

local HAND_NAMES = { "RightHand", "LeftHand", "Right Arm", "Left Arm" }

local function nearHand(plr, ball, dist)
    local ch = plr.Character
    if not ch then return false end
    for _, hn in ipairs(HAND_NAMES) do
        local h = ch:FindFirstChild(hn)
        if h and (h.Position - ball.Position).Magnitude < dist then
            return true
        end
    end
    return false
end

local function strictHolder(ball) return ownerOf(ball) end

local function proximityHolder(ball, exclude)
    for _, pl in ipairs(Players:GetPlayers()) do
        if pl ~= exclude and nearHand(pl, ball, 3.5) then
            return pl
        end
    end
    return nil
end

local function hasBall(plr)
    local ch = plr.Character
    if not ch then return false end
    if ch:GetAttribute("HasBall") or plr:GetAttribute("HasBall") then return true end
    for _, b in ipairs(getBalls()) do
        if b:IsDescendantOf(ch) then return true end
    end
    for _, d in ipairs(ch:GetDescendants()) do
        if d.Name:lower():find("basketball") then return true end
    end
    return false
end

local function looseBall()
    local hrp = hrpOf(lp)
    if not hrp then return nil end
    local best, bd = nil, math.huge
    for _, b in ipairs(getBalls()) do
        if b.Parent and not strictHolder(b) and not proximityHolder(b, lp) then
            local d = (b.Position - hrp.Position).Magnitude
            if d < bd then best, bd = b, d end
        end
    end
    return best
end

local function ballOf(plr)
    for _, b in ipairs(getBalls()) do
        if b.Parent and (ownerOf(b) == plr or nearHand(plr, b, 3.5)) then
            return b
        end
    end
    return nil
end

local function holdsBall(plr)
    if hasBall(plr) then return true end
    return ballOf(plr) ~= nil
end

-- ближайший игрок с мячом (prefer — текущая цель, если у неё ещё мяч)
local function findHolder(range, prefer)
    local me = hrpOf(lp)
    if not me then return nil end
    if prefer then
        local h = hrpOf(prefer)
        if h and holdsBall(prefer) then return prefer, h end
    end
    local best, bp, bh = range, nil, nil
    for _, pl in ipairs(Players:GetPlayers()) do
        if pl ~= lp then
            local h = hrpOf(pl)
            if h then
                local d = (h.Position - me.Position).Magnitude
                if d < best and holdsBall(pl) then
                    best, bp, bh = d, pl, h
                end
            end
        end
    end
    return bp, bh
end

local hoops, hoopT = {}, 0
local function findHoop()
    local hrp = hrpOf(lp)
    if not hrp then return nil end
    if tick() - hoopT > 3 then
        hoopT = tick()
        hoops = {}
        for _, d in ipairs(workspace:GetDescendants()) do
            if d:IsA("BasePart") then
                local n = d.Name:lower()
                if n:find("hoop") or n:find("rim") or n:find("goal") then
                    table.insert(hoops, d)
                end
            end
        end
    end
    local best, bd = nil, math.huge
    for _, h in ipairs(hoops) do
        if h.Parent then
            local d = (h.Position - hrp.Position).Magnitude
            if d < bd then best, bd = h, d end
        end
    end
    return best
end

local function getHand(char)
    return char:FindFirstChild("RightHand") or char:FindFirstChild("Right Arm")
        or char:FindFirstChild("LeftHand") or char:FindFirstChild("Left Arm")
        or char:FindFirstChild("HumanoidRootPart")
end

local function enemyDistAt(pos)
    local best = math.huge
    for _, pl in ipairs(Players:GetPlayers()) do
        if pl ~= lp then
            local h = hrpOf(pl)
            if h then
                local d = (h.Position - pos).Magnitude
                if d < best then best = d end
            end
        end
    end
    return best
end

local function nearestEnemyDist(hrp)
    return enemyDistAt(hrp.Position)
end

local function findSidestep(hoop, hrp)
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = { lp.Character }
    local curDist = nearestEnemyDist(hrp)
    local best, bestScore = nil, -math.huge
    for i = 0, 7 do
        local ang = math.rad(i * 45)
        local dir = Vector3.new(math.cos(ang), 0, math.sin(ang))
        for _, dist in ipairs({ 4, V.SafeStep }) do
            local cand = hrp.Position + dir * dist
            local floor = workspace:Raycast(cand + Vector3.new(0, 2, 0), Vector3.new(0, -10, 0), params)
            if floor then
                local dy = hrp.Position.Y - floor.Position.Y
                local wall = workspace:Raycast(hrp.Position, cand - hrp.Position, params)
                if dy >= 1.5 and dy <= 5 and not wall
                    and (hoop.Position - cand).Magnitude <= V.ShootRange then
                    local ed = enemyDistAt(cand)
                    if ed >= curDist + 1.5 and ed > bestScore then
                        best, bestScore = cand, ed
                    end
                end
            end
        end
    end
    return best
end

local function touchBall(char, ball)
    local hand = getHand(char)
    local hrp = char:FindFirstChild("HumanoidRootPart")
    if firetouchinterest then
        if hand then
            pcall(function()
                firetouchinterest(hand, ball, 0)
                firetouchinterest(hand, ball, 1)
            end)
        end
        if hrp then
            pcall(function()
                firetouchinterest(hrp, ball, 0)
                firetouchinterest(hrp, ball, 1)
            end)
        end
    end
    if fireproximityprompt then
        local function scan(root)
            for _, d in ipairs(root:GetDescendants()) do
                if d:IsA("ProximityPrompt") then pcall(fireproximityprompt, d) end
            end
        end
        scan(ball)
        if ball.Parent and ball.Parent ~= workspace and ball.Parent:IsA("Model") then
            scan(ball.Parent)
        end
    end
    if TX.PickupAction ~= "" then
        Remote:FireServer(TX.PickupAction)
    end
end

-- движение: жёсткая постановка персонажа в точку каждый кадр
local function flatLook(h)
    local lv = h.CFrame.LookVector
    local f = Vector3.new(lv.X, 0, lv.Z)
    if f.Magnitude < 0.01 then return Vector3.new(0, 0, -1) end
    return f.Unit
end

local function leadPos(h)
    local v = h.AssemblyLinearVelocity
    return h.Position + Vector3.new(v.X, 0, v.Z) * LEAD
end

local function stick(hrp, pos, lookAt)
    local flat = Vector3.new(lookAt.X - pos.X, 0, lookAt.Z - pos.Z)
    if flat.Magnitude > 0.01 then
        hrp.CFrame = CFrame.lookAt(pos, Vector3.new(lookAt.X, pos.Y, lookAt.Z))
    else
        hrp.CFrame = CFrame.new(pos)
    end
    hrp.AssemblyLinearVelocity = Vector3.zero
    hrp.AssemblyAngularVelocity = Vector3.zero
end

local function setAutoRotate(on)
    local ch = lp.Character
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    if hum then pcall(function() hum.AutoRotate = on end) end
end

-- отладка из консоли
local function balls()
    local hrp = hrpOf(lp)
    print("---- balls() ----")
    for _, b in ipairs(getBalls()) do
        local d = hrp and (b.Position - hrp.Position).Magnitude or -1
        local ow = ownerOf(b)
        local px = proximityHolder(b, nil)
        print(string.format("%s | dist=%.1f | anchored=%s | owner=%s | near=%s",
            b:GetFullName(), d, tostring(b.Anchored),
            ow and ow.Name or "-", px and px.Name or "-"))
    end
    print("hasBall(me) =", hasBall(lp))
end
genv.balls = balls

--------------------------------------------------------------------
-- ФУНКЦИИ
--------------------------------------------------------------------

-- Телепорт мяча в руку (свободный мяч, игрок стоит на месте)
local function pickupInner()
    if tick() - lastShot < 1.5 or tick() - lastPick < 0.5 then return end
    local char, hrp = lp.Character, hrpOf(lp)
    if not char or not hrp or hasBall(lp) then return end
    local ball = looseBall()
    if not ball then return end
    if (ball.Position - hrp.Position).Magnitude > V.PickupRange then return end
    lastPick = tick()
    touchBall(char, ball)
end
local function pickup()
    if picking then return end
    picking = true
    pcall(pickupInner)
    picking = false
end

-- Авто-бросок
local function shootInner()
    local char, hrp = lp.Character, hrpOf(lp)
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or not hasBall(lp) then return end
    local hoop = findHoop()
    if not hoop or (hoop.Position - hrp.Position).Magnitude > V.ShootRange then return end

    if T.SafeShoot and nearestEnemyDist(hrp) < V.BlockSafeDist then
        local spot = findSidestep(hoop, hrp)
        if spot then
            hum:MoveTo(spot)
            local t0 = tick()
            while alive and tick() - t0 < 0.8 and hasBall(lp) do
                local a = Vector3.new(hrp.Position.X, 0, hrp.Position.Z)
                local b = Vector3.new(spot.X, 0, spot.Z)
                if (a - b).Magnitude < 1.5 then break end
                task.wait(0.05)
            end
        end
    end
    if not hasBall(lp) then return end

    local face = Vector3.new(hoop.Position.X, hrp.Position.Y, hoop.Position.Z)
    if (face - hrp.Position).Magnitude > 0.1 then
        hrp.CFrame = CFrame.lookAt(hrp.Position, face)
    end
    Remote:FireServer("Aim", 1)
    task.wait(V.AimDelay)
    Remote:FireServer("Shoot", V.ShootPower, 0)
    lastShot = tick()
    task.wait(0.2)
    Remote:FireServer("Aim", 0)
    task.wait(1)
end
local function doShoot()
    if shooting then return end
    shooting = true
    pcall(shootInner)
    shooting = false
end

-- Авто-перехват: встаём вплотную к мячу и держим позицию каждый кадр
local function stealInner()
    local hrp = hrpOf(lp)
    if not hrp or hasBall(lp) then return end

    local target, tHrp = findHolder(V.StealRange)
    local fallback = false
    if not target then
        local best = math.min(V.StealRange, 8)
        for _, pl in ipairs(Players:GetPlayers()) do
            if pl ~= lp then
                local h = hrpOf(pl)
                if h then
                    local d = (h.Position - hrp.Position).Magnitude
                    if d < best then best, target, tHrp = d, pl, h end
                end
            end
        end
        fallback = target ~= nil
    end
    if not target or not tHrp then return end

    setAutoRotate(false)
    local origin = hrp.CFrame

    local function place()
        local tPos = tHrp.Position
        local ball = ballOf(target)
        local fwd = flatLook(tHrp)
        local base
        if ball then
            local v = ball.AssemblyLinearVelocity
            base = ball.Position + Vector3.new(v.X, 0, v.Z) * LEAD
        else
            base = leadPos(tHrp) + fwd * 1.5
        end
        local dir = Vector3.new(base.X - tPos.X, 0, base.Z - tPos.Z)
        if dir.Magnitude < 0.3 then dir = fwd else dir = dir.Unit end
        local pos = Vector3.new(base.X, tPos.Y, base.Z) + dir * V.StealDist
        stick(hrp, pos, Vector3.new(base.X, pos.Y, base.Z))
    end

    local limit = fallback and math.min(V.StealTime, 1.5) or V.StealTime
    local ok = false
    local t0 = tick()
    local lastCheck, lastFire = 0, 0

    while alive and T.AutoSteal do
        if not (hrp.Parent and tHrp.Parent) then break end
        place()
        local now = tick()
        -- бьём только после того, как сервер успел увидеть новую позицию
        if now - t0 >= V.StealDelay and now - lastFire >= V.StealInterval then
            lastFire = now
            Remote:FireServer(TX.StealAction)
            local ball = ballOf(target)
            if ball and lp.Character then touchBall(lp.Character, ball) end
        end
        if now - lastCheck >= 0.1 then
            lastCheck = now
            if hasBall(lp) then ok = true break end
            if not fallback and not holdsBall(target) then break end
        end
        if now - t0 > limit then break end
        RunService.Heartbeat:Wait()
    end

    if TX.StealEnd ~= "" then Remote:FireServer(TX.StealEnd) end
    task.wait(0.1)
    if hasBall(lp) then ok = true end
    -- возвращаемся только если точно не вышло и мяч всё ещё у соперника
    if not ok and T.StealReturn and hrp.Parent and not hasBall(lp)
        and (fallback or holdsBall(target)) then
        hrp.CFrame = origin
    end
    task.wait(ok and 0.4 or 0.3)
end
local function doSteal()
    if stealing then return end
    stealing = true
    pcall(stealInner)
    setAutoRotate(true)
    stealing = false
end

-- Авто-блок: встаём перед лицом игрока с мячом и держим блок непрерывно
local function blockInner()
    local hrp = hrpOf(lp)
    if not hrp or hasBall(lp) then return end

    local target, tHrp = findHolder(V.BlockRange)
    if not target or not tHrp then return end

    setAutoRotate(false)
    local origin = hrp.CFrame

    local function place()
        local base = leadPos(tHrp)
        local pos = Vector3.new(base.X, tHrp.Position.Y, base.Z) + flatLook(tHrp) * V.BlockDist
        stick(hrp, pos, Vector3.new(base.X, pos.Y, base.Z))
    end

    place()
    Remote:FireServer(TX.BlockAction)
    local pressT = tick()
    local lastCheck = tick()

    while alive and T.AutoBlock do
        RunService.Heartbeat:Wait()
        if not (hrp.Parent and tHrp.Parent) then break end
        place()
        local now = tick()
        if now - lastCheck >= 0.1 then
            lastCheck = now
            if hasBall(lp) then break end
            if not holdsBall(target) then
                local nt, nh = findHolder(V.BlockRange)
                if not nt then break end
                target, tHrp = nt, nh
            end
        end
        -- BlockHold = 0 -> держим блок без перенажатия, пока есть цель
        if V.BlockHold > 0 and now - pressT >= V.BlockHold then
            Remote:FireServer(TX.BlockEndAction)
            RunService.Heartbeat:Wait()
            if hrp.Parent and tHrp.Parent then place() end
            Remote:FireServer(TX.BlockAction)
            pressT = tick()
        end
    end

    Remote:FireServer(TX.BlockEndAction)
    task.wait(0.1)
    if T.BlockReturn and hrp.Parent and not hasBall(lp) then
        hrp.CFrame = origin
    end
    task.wait(0.1)
end
local function doBlock()
    if blocking then return end
    blocking = true
    pcall(blockInner)
    setAutoRotate(true)
    blocking = false
end

--------------------------------------------------------------------
-- ГЛАВНЫЙ ЦИКЛ
--------------------------------------------------------------------
task.spawn(function()
    while alive do
        if T.BallToHand then task.spawn(pickup) end
        if T.AutoShoot then task.spawn(doShoot) end
        if T.AutoSteal then task.spawn(doSteal) end
        if T.AutoBlock then task.spawn(doBlock) end
        task.wait(0.1)
    end
end)

--------------------------------------------------------------------
-- UI
--------------------------------------------------------------------
local COL_BG = Color3.fromRGB(24, 24, 30)
local COL_ROW = Color3.fromRGB(44, 44, 54)
local COL_ON = Color3.fromRGB(40, 140, 80)
local COL_ACC = Color3.fromRGB(70, 90, 170)
local WHITE = Color3.new(1, 1, 1)

local function corner(o, r)
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, r or 6)
    c.Parent = o
end

local gui = Instance.new("ScreenGui")
gui.Name = "BBallHub"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
if syn and syn.protect_gui then pcall(syn.protect_gui, gui) end
do
    local ok = pcall(function()
        gui.Parent = (gethui and gethui()) or game:GetService("CoreGui")
    end)
    if not ok or not gui.Parent then
        gui.Parent = lp:WaitForChild("PlayerGui")
    end
end

local main = Instance.new("Frame")
main.Size = UDim2.new(0, 330, 0, 540)
main.Position = UDim2.new(0.5, -165, 0.5, -270)
main.BackgroundColor3 = COL_BG
main.BorderSizePixel = 0
main.Parent = gui
corner(main, 8)

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, 0, 0, 32)
title.BackgroundColor3 = COL_ACC
title.BorderSizePixel = 0
title.Font = Enum.Font.GothamBold
title.TextSize = 14
title.TextColor3 = WHITE
title.Text = "🏀 Basketball Hub v9"
title.Parent = main
corner(title, 8)

-- перетаскивание
do
    local dragging, dragStart, startPos
    track(title.InputBegan:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
            or i.UserInputType == Enum.UserInputType.Touch then
            dragging, dragStart, startPos = true, i.Position, main.Position
        end
    end))
    track(UIS.InputChanged:Connect(function(i)
        if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement
            or i.UserInputType == Enum.UserInputType.Touch) then
            local d = i.Position - dragStart
            main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
                startPos.Y.Scale, startPos.Y.Offset + d.Y)
        end
    end))
    track(UIS.InputEnded:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
            or i.UserInputType == Enum.UserInputType.Touch then
            dragging = false
        end
    end))
end

local scroll = Instance.new("ScrollingFrame")
scroll.Position = UDim2.new(0, 0, 0, 36)
scroll.Size = UDim2.new(1, 0, 1, -40)
scroll.BackgroundTransparency = 1
scroll.BorderSizePixel = 0
scroll.ScrollBarThickness = 4
scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
scroll.Parent = main

local layout = Instance.new("UIListLayout")
layout.Padding = UDim.new(0, 5)
layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
layout.SortOrder = Enum.SortOrder.LayoutOrder
layout.Parent = scroll

local order = 0
local function nextOrder() order = order + 1 return order end

local function addSection(text)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(1, -10, 0, 22)
    l.BackgroundTransparency = 1
    l.Font = Enum.Font.GothamBold
    l.TextSize = 12
    l.TextColor3 = Color3.fromRGB(150, 170, 255)
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.Text = text
    l.LayoutOrder = nextOrder()
    l.Parent = scroll
end

-- бинды
local listening = nil -- { name=, btn= }
local bindButtons = {}

local function refreshBind(name)
    local b = bindButtons[name]
    if b then
        local k = Config.Binds[name]
        b.Text = (k == nil or k == "") and "—" or k
    end
end

local function makeBindButton(parent, bindKey, size, pos)
    local b = Instance.new("TextButton")
    b.Size = size
    b.Position = pos
    b.BackgroundColor3 = COL_ROW
    b.Font = Enum.Font.Gotham
    b.TextSize = 12
    b.TextColor3 = WHITE
    b.AutoButtonColor = true
    b.Parent = parent
    corner(b, 6)
    bindButtons[bindKey] = b
    refreshBind(bindKey)
    b.MouseButton1Click:Connect(function()
        if listening and listening.btn ~= b then refreshBind(listening.name) end
        listening = { name = bindKey, btn = b }
        b.Text = "..."
    end)
    return b
end

local refreshers = {}

local function setToggle(key, value)
    T[key] = value
    if refreshers[key] then refreshers[key]() end
    if key == "LogRemote" and value then setupLog() end
    save()
end

local function addToggleRow(label, key, bindKey)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -10, 0, 30)
    row.BackgroundTransparency = 1
    row.LayoutOrder = nextOrder()
    row.Parent = scroll

    local btn = Instance.new("TextButton")
    btn.Size = bindKey and UDim2.new(1, -80, 1, 0) or UDim2.new(1, 0, 1, 0)
    btn.AutoButtonColor = false
    btn.Font = Enum.Font.Gotham
    btn.TextSize = 13
    btn.TextColor3 = WHITE
    btn.TextXAlignment = Enum.TextXAlignment.Left
    btn.Parent = row
    corner(btn, 6)

    local function refresh()
        local on = T[key]
        btn.BackgroundColor3 = on and COL_ON or COL_ROW
        btn.Text = (on and "  ✅ " or "  ⬜ ") .. label
    end
    refreshers[key] = refresh
    refresh()
    btn.MouseButton1Click:Connect(function() setToggle(key, not T[key]) end)

    if bindKey then
        makeBindButton(row, bindKey, UDim2.new(0, 74, 1, 0), UDim2.new(1, -74, 0, 0))
    end
end

local function addBindRow(label, bindKey)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -10, 0, 30)
    row.BackgroundColor3 = COL_ROW
    row.LayoutOrder = nextOrder()
    row.Parent = scroll
    corner(row, 6)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(1, -90, 1, 0)
    l.Position = UDim2.new(0, 8, 0, 0)
    l.BackgroundTransparency = 1
    l.Font = Enum.Font.Gotham
    l.TextSize = 13
    l.TextColor3 = WHITE
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.Text = label
    l.Parent = row
    makeBindButton(row, bindKey, UDim2.new(0, 74, 0, 24), UDim2.new(1, -78, 0, 3))
end

local function addSlider(label, key, min, max, step)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -10, 0, 44)
    row.BackgroundColor3 = COL_ROW
    row.LayoutOrder = nextOrder()
    row.Parent = scroll
    corner(row, 6)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -12, 0, 20)
    lbl.Position = UDim2.new(0, 8, 0, 2)
    lbl.BackgroundTransparency = 1
    lbl.Font = Enum.Font.Gotham
    lbl.TextSize = 12
    lbl.TextColor3 = WHITE
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local bar = Instance.new("TextButton")
    bar.Text = ""
    bar.AutoButtonColor = false
    bar.Size = UDim2.new(1, -16, 0, 14)
    bar.Position = UDim2.new(0, 8, 0, 24)
    bar.BackgroundColor3 = Color3.fromRGB(30, 30, 38)
    bar.Parent = row
    corner(bar, 5)

    local fill = Instance.new("Frame")
    fill.BackgroundColor3 = COL_ACC
    fill.BorderSizePixel = 0
    fill.Parent = bar
    corner(fill, 5)

    local function setVal(v)
        v = math.clamp(v, min, max)
        v = math.floor(v / step + 0.5) * step
        v = tonumber(string.format("%.3f", v))
        V[key] = v
        lbl.Text = label .. ": " .. tostring(v)
        fill.Size = UDim2.new((v - min) / (max - min), 0, 1, 0)
    end
    setVal(V[key])

    local dragging = false
    local function fromX(x)
        local rel = (x - bar.AbsolutePosition.X) / math.max(1, bar.AbsoluteSize.X)
        setVal(min + (max - min) * math.clamp(rel, 0, 1))
    end
    bar.InputBegan:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
            or i.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            fromX(i.Position.X)
        end
    end)
    track(UIS.InputChanged:Connect(function(i)
        if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement
            or i.UserInputType == Enum.UserInputType.Touch) then
            fromX(i.Position.X)
        end
    end))
    track(UIS.InputEnded:Connect(function(i)
        if dragging and (i.UserInputType == Enum.UserInputType.MouseButton1
            or i.UserInputType == Enum.UserInputType.Touch) then
            dragging = false
            save()
        end
    end))
end

local function addTextBox(label, key)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -10, 0, 30)
    row.BackgroundColor3 = COL_ROW
    row.LayoutOrder = nextOrder()
    row.Parent = scroll
    corner(row, 6)

    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0.5, -8, 1, 0)
    l.Position = UDim2.new(0, 8, 0, 0)
    l.BackgroundTransparency = 1
    l.Font = Enum.Font.Gotham
    l.TextSize = 12
    l.TextColor3 = WHITE
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.Text = label
    l.Parent = row

    local tb = Instance.new("TextBox")
    tb.Size = UDim2.new(0.5, -8, 0, 22)
    tb.Position = UDim2.new(0.5, 0, 0, 4)
    tb.BackgroundColor3 = Color3.fromRGB(30, 30, 38)
    tb.Font = Enum.Font.Gotham
    tb.TextSize = 12
    tb.TextColor3 = WHITE
    tb.PlaceholderText = "(пусто)"
    tb.ClearTextOnFocus = false
    tb.Text = TX[key]
    tb.Parent = row
    corner(tb, 5)
    tb.FocusLost:Connect(function()
        TX[key] = tb.Text
        save()
    end)
end

local function addButton(text, cb)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(1, -10, 0, 30)
    b.BackgroundColor3 = COL_ACC
    b.Font = Enum.Font.GothamBold
    b.TextSize = 13
    b.TextColor3 = WHITE
    b.Text = text
    b.LayoutOrder = nextOrder()
    b.Parent = scroll
    corner(b, 6)
    b.MouseButton1Click:Connect(cb)
end

-- ФУНКЦИИ
addSection("ФУНКЦИИ")
addToggleRow("Телепорт мяча в руку", "BallToHand", "BallToHand")
addToggleRow("Авто-бросок", "AutoShoot", "AutoShoot")
addToggleRow("Авто-перехват", "AutoSteal", "AutoSteal")
addToggleRow("Авто-блок", "AutoBlock", "AutoBlock")
addToggleRow("Безопасный бросок", "SafeShoot", "SafeShoot")

-- НАСТРОЙКИ
addSection("НАСТРОЙКИ")
addSlider("Дальность телепорта мяча", "PickupRange", 5, 300, 1)
addSlider("Дальность броска", "ShootRange", 10, 150, 1)
addSlider("Сила броска", "ShootPower", 0.5, 1, 0.01)
addSlider("Задержка прицеливания", "AimDelay", 0, 0.5, 0.01)
addSlider("Дальность перехвата", "StealRange", 5, 200, 1)
addSlider("Дистанция до мяча при перехвате", "StealDist", 0, 4, 0.1)
addSlider("Задержка первого удара (сек)", "StealDelay", 0, 0.5, 0.01)
addSlider("Интервал перехвата (сек)", "StealInterval", 0.03, 0.5, 0.01)
addSlider("Время перехвата (сек)", "StealTime", 0.5, 10, 0.5)
addSlider("Дальность блока", "BlockRange", 10, 400, 1)
addSlider("Дистанция блока перед лицом", "BlockDist", 1, 6, 0.1)
addSlider("Перенажатие блока (0 = держать всегда)", "BlockHold", 0, 30, 0.5)
addSlider("Безопасная дистанция до врага", "BlockSafeDist", 4, 40, 1)
addSlider("Шаг в сторону", "SafeStep", 3, 15, 1)

-- REMOTE
addSection("ДЕЙСТВИЯ REMOTE")
addTextBox("Перехват", "StealAction")
addTextBox("Конец перехвата", "StealEnd")
addTextBox("Подбор (если есть)", "PickupAction")
addTextBox("Блок", "BlockAction")
addTextBox("Конец блока", "BlockEndAction")

-- ПРОЧЕЕ
addSection("ПРОЧЕЕ")
addBindRow("Кнопка меню", "Menu")
addToggleRow("Лог Remote в консоль", "LogRemote")
addToggleRow("Вернуться после неудачного перехвата", "StealReturn")
addToggleRow("Вернуться после блока", "BlockReturn")
addButton("🔍 Показать мячи", balls)
addButton("💾 Сохранить", function() save() end)

local function unload()
    alive = false
    for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
    setAutoRotate(true)
    pcall(function() gui:Destroy() end)
    genv.BBallHubUnload = nil
end
genv.BBallHubUnload = unload
addButton("❌ Unload", unload)

-- ГОРЯЧИЕ КЛАВИШИ
track(UIS.InputBegan:Connect(function(input)
    if input.UserInputType ~= Enum.UserInputType.Keyboard then return end

    if listening then
        local name = listening.name
        if input.KeyCode == Enum.KeyCode.Escape then
            Config.Binds[name] = ""
        else
            Config.Binds[name] = input.KeyCode.Name
        end
        refreshBind(name)
        listening = nil
        save()
        return
    end

    if UIS:GetFocusedTextBox() then return end
    local kn = input.KeyCode.Name

    if Config.Binds.Menu ~= "" and kn == Config.Binds.Menu then
        main.Visible = not main.Visible
        return
    end
    for _, key in ipairs({ "BallToHand", "AutoShoot", "AutoSteal", "AutoBlock", "SafeShoot" }) do
        if Config.Binds[key] ~= "" and kn == Config.Binds[key] then
            setToggle(key, not T[key])
        end
    end
end))