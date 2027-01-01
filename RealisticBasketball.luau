--!nocheck
-- larp.cc — Realistic Basketball AutoGreen / AutoGuard / AutoBlock menu.
-- Supported builds:
--   MyCourt  place 134449897209783 (placeVersion 240, verified 2026-12-30)
--   Park     place 116959115391591 (placeVersion 194, verified 2026-12-30)
--   Blacktop place 71756907519503  (placeVersion 9, verified 2026-12-30)
--
-- Execute this single script. It installs the engine and opens a WindUI window
-- titled "larp.cc" with three toggles:
--   Enable AutoGreen  - hold E to shoot, hold Space to dunk; randomized
--                       non-zero release inside or just beside the green
--                       window, with rests, so timing is not identically perfect
--   Enable AutoGuard  - hold G for a steering assist toward the closest
--                       opponent; WASD still sets direction and speed
--   Enable AutoBlock  - while G is held near a shooter, presses the game's
--                       block (Space) timed to the shooter's release
-- Re-executing replaces both the old window and the old engine instead of
-- stacking wrappers.
--
-- WindUI is open source (MIT): https://github.com/Footagesus/WindUI

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local SUPPORTED_PLACES = {
    [134449897209783] = "MyCourt",
    [116959115391591] = "Park",
    [72035145778779] = "Park",
    [71756907519503] = "Blacktop",
}
local placeMode = SUPPORTED_PLACES[game.PlaceId]
local WINDUI_URL = "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"
local SIM_STEP = 1 / 60
local CALL_LEAD = SIM_STEP * 1.5

-- AutoBlock timing: press Space when this many seconds remain before the
-- shooter's nominal release (Defense.Reach only lets a held-ball block connect
-- in the last 0.25 s for jumpers, 0.35 s for layups, 0.45 s for dunks; the
-- game's block planner, Defense.Choose, takes reg163 = seconds remaining and
-- picks a block clip whose hit time matches it). 0.45 s is the dunk window and
-- sits inside the range of block clip hit times (0.35..0.777 on Park v194).
local BLOCK_REMAIN = 0.45
local BLOCK_HOLD = 0.28
local BLOCK_RANGE = 8.0
local BLOCK_MANUAL_ONLY = true -- only block while G (StanceAction) is physically held

-- AutoGreen restraint. Perfect flicks every possession are what a stat-based
-- anti-cheat looks at, so the release is deliberately placed off center instead
-- of exactly on Shot.perfect. Each shot draws a release offset as a fraction
-- of the estimated live green window, on a random side of perfect:
--   green  - inside the window (scored green)
--   edge   - right at the window edge (next to the green)
--   near   - just past the edge, slightly below the green (a little lower on
--            the meter), never a full early/late brick
-- The fraction, side and band are rerolled every shot, and after a few assisted
-- greens the assist pauses for a while so those shots are taken manually.
local GREEN_REST_AFTER_MIN = 4  -- assisted greens before a manual rest at minimum
local GREEN_REST_AFTER_MAX = 6  -- assisted greens before a manual rest at maximum
local GREEN_REST_MIN = 12       -- seconds of rest at minimum
local GREEN_REST_MAX = 28       -- seconds of rest at maximum
local GREEN_BAND_INSIDE_MIN = 0.25 -- fraction of the window used well inside the green
local GREEN_BAND_INSIDE_MAX = 0.85
local GREEN_BAND_EDGE_MIN = 0.85   -- at the edge of the green window
local GREEN_BAND_EDGE_MAX = 1.05
local GREEN_BAND_NEAR_MIN = 1.05   -- just past the edge, still near the green
local GREEN_BAND_NEAR_MAX = 1.30
local GREEN_NEAR_CAP = 0.036       -- seconds; near offsets never become a full brick
local GREEN_EDGE_CHANCE = 0.28     -- chance the release sits on the window edge
local GREEN_NEAR_CHANCE = 0.12     -- chance the release sits just outside it
-- Conservative openness/contest used only to estimate a safe nonzero timing
-- offset. Real values come from Build.Shot on the server; assuming a fairly
-- contested shot keeps the planned release inside the real open-shot window.
local GREEN_EST_OPEN = 0.62
local GREEN_EST_CONTEST = 0.32
local GREEN_WINDOW_FALLBACK = 0.028

-- AutoGuard tuning. G enables a steering assist, not autopilot: the keys you
-- hold still set the direction and the assist only bends your movement vector
-- toward the guard spot. With no movement key held the assist walks there at
-- walk speed; holding an opposite key still moves you the way you pressed.
local GUARD_GAP = 2.4        -- studs kept between us and the player we guard
local GUARD_RAMP = 3.0       -- studs from the aim point where speed ramps up
local GUARD_STOP = 0.45      -- studs from the aim point where the assist stops
local GUARD_MAX_DIST = 65    -- ignore targets further than this
local GUARD_LEAD = 0.05      -- seconds of target velocity to lead by
local GUARD_LEAD_MAX = 1.2   -- studs cap on that lead
local GUARD_DEADZONE = 0.05  -- physical stick magnitude treated as no input
local GUARD_STEER_WEIGHT = 0.65 -- how hard the assist bends your stick (0..1)
local GUARD_IDLE = 0.35      -- assist speed with no key held, close to the spot
local GUARD_IDLE_MAX = 0.60  -- assist speed with no key held, far from the spot
local GUARD_SMOOTH = 0.22    -- per-step smoothing of the assist vector at 60 Hz

-- Replace any previous copy of this menu/engine first.
local previousUI = getgenv().LarpCC
if previousUI and type(previousUI.Unload) == "function" then
    pcall(previousUI.Unload)
end
if getgenv().RB_AutoGreen and type(getgenv().RB_AutoGreen.Stop) == "function" then
    pcall(getgenv().RB_AutoGreen.Stop)
end

assert(placeMode, string.format("larp.cc does not yet support place %d (MyCourt, Park and Blacktop only)", game.PlaceId))

local LocalPlayer = Players.LocalPlayer
local Simulation = ReplicatedStorage:WaitForChild("Simulation")
local Shot = require(Simulation:WaitForChild("Shot"))
local Clips = require(ReplicatedStorage:WaitForChild("Clips"))
local Movement = require(Simulation:WaitForChild("Movement"))
local okDefense, Defense = pcall(function()
    return require(Simulation:WaitForChild("Defense"))
end)
if not okDefense then
    Defense = nil
end
local okCourts, Courts = pcall(function()
    return require(ReplicatedStorage:WaitForChild("Courts"))
end)
if not okCourts then
    Courts = nil
end

local oldSimulate = Movement.SimulatePlayer
assert(type(oldSimulate) == "function", "Movement.SimulatePlayer is missing; the game build may have changed")

local events = {}
local stats = {
    shots = 0,
    results = 0,
    perfect = 0,
    lastResult = nil,
    lastErr = nil,
    blocks = 0,
    lastBlockDist = nil,
    lastBlockRemain = nil,
    held = 0,
    nearEdges = 0,
    rests = 0,
    greenClaims = 0,
}
local state = {
    active = false,
    shotAt = 0,
    target = 0,
    released = false,
    fireCount = 0,
    fireAt = 0,
    baselineAt = -1,
    isDunk = false,
    actionName = "ShootAction",
}
local pending = nil
local stopped = false
local greenEnabled = true
local guardEnabled = true
local blockEnabled = true
local unloaded = false

-- Input is sampled off the simulation callback: UserInputService:IsKeyDown is
-- not allowed inside the hooked Movement.SimulatePlayer call (Roblox throws
-- "not allowed for simulation callbacks"), so a small background loop mirrors
-- the keys into plain Lua booleans that the callback can read.
local held = {
    g = false,
    space = false,
    move = Vector2.zero,
}

local rng = Random.new()
local function randRange(a, b)
    return a + (b - a) * rng:NextNumber()
end

local greenState = {
    claims = 0,      -- assisted green releases since the last rest
    restAfter = 0,   -- assisted greens before the next rest
    streak = 0,      -- consecutive assisted green/edge releases
    restUntil = 0,   -- time() until which AutoGreen leaves shots to the player
}
greenState.restAfter = rng:NextInteger(GREEN_REST_AFTER_MIN, GREEN_REST_AFTER_MAX)

local guardState = {
    moving = false,
    targetName = nil,
    dist = nil,
    outWx = 0,
    outWz = 0,
    fireX = 0,
    fireY = 0,
}

local blockState = {
    shotMan = nil,
    shotT0 = nil,
    shotClip = nil,
    rel = 0,
    pressAt = 0,
    holdUntil = 0,
    pressed = false,
    resolved = false,
    pressedDist = nil,
    pressedAt = 0,
    diagManErr = nil,
    diagScanErr = nil,
    diagHolder = nil,
    diagSeen = nil,
    diagShotSeen = 0,
}

local function numberOr(value, fallback)
    if type(value) == "number" and value == value then
        return value
    end
    return fallback
end

local function horizontal(v)
    return Vector3.new(v.X, 0, v.Z)
end

local function record(kind, text)
    local line = string.format("%.3f %s %s", time(), kind, text)
    events[#events + 1] = line
    if #events > 40 then
        table.remove(events, 1)
    end
    pcall(print, "[larp.cc] " .. line)
end

local function findCharacter()
    local character = LocalPlayer.Character
    local hrp = character and character:FindFirstChild("HumanoidRootPart")
    local context = LocalPlayer:FindFirstChild("GameplayContext")
    local sa = context and context:FindFirstChild("ShootAction")
    local ba = context and context:FindFirstChild("BlockAction")
    return hrp, sa, ba, context, character
end

task.spawn(function()
    while not stopped do
        pcall(function()
            local uis = UserInputService
            held.g = uis:IsKeyDown(Enum.KeyCode.G)
            held.space = uis:IsKeyDown(Enum.KeyCode.Space)
            local x, y = 0, 0
            if uis:IsKeyDown(Enum.KeyCode.D) then x += 1 end
            if uis:IsKeyDown(Enum.KeyCode.A) then x -= 1 end
            if uis:IsKeyDown(Enum.KeyCode.W) then y += 1 end
            if uis:IsKeyDown(Enum.KeyCode.S) then y -= 1 end
            held.move = Vector2.new(x, y)
        end)
        task.wait(0.012)
    end
end)

-- ===========================================================================
-- AutoGreen (hold E to shoot, hold Space to dunk)
-- ===========================================================================

local function settleResult(hrp)
    if not pending then
        return
    end
    local resultAt = numberOr(hrp:GetAttribute("ResultAt"), -1)
    local result = hrp:GetAttribute("Result")
    if resultAt > pending.baselineAt and type(result) == "string" then
        local err = numberOr(hrp:GetAttribute("Err"), 0)
        stats.results += 1
        stats.lastResult = result
        stats.lastErr = err
        if result == "Perfect" then
            stats.perfect += 1
        end
        record("RESULT", string.format("%s err=%+.4f grade=%s kind=%s", result, err, tostring(hrp:GetAttribute("Grade")), tostring(pending.kind)))
        pending = nil
    elseif time() - pending.queuedAt > 2 then
        pending = nil
    end
end

local function queueResult(shotAt, baselineAt, kind)
    pending = { shotAt = shotAt, baselineAt = baselineAt, kind = kind, queuedAt = time() }
end

-- Decide how this shot gets released. Everything is chosen once, at shot
-- start, so the timing pattern per shot is independent and uneven.
local function choosePlan(now, isDunk)
    if now < greenState.restUntil then
        return { kind = "manual rest" }
    end
    local dunkWide = if isDunk then numberOr(Shot.Tuning and Shot.Tuning.dunkWide, 1.3) else 1
    -- Shot.window(openness, contest, moving, distanceFactor, dunkWide). The
    -- real openness/contest come from Build.Shot on the server; this open-shot
    -- estimate keeps the offset inside the live window.
    local window = numberOr(Shot.window(GREEN_EST_OPEN, GREEN_EST_CONTEST, 0, 0, dunkWide), GREEN_WINDOW_FALLBACK)
    if window <= 0 then
        window = GREEN_WINDOW_FALLBACK
    end
    window = math.clamp(window, 0.005, 0.040)
    local side = if rng:NextNumber() < 0.5 then -1 else 1
    local roll = rng:NextNumber()
    if roll < GREEN_NEAR_CHANCE then
        -- Just past the green edge: slightly early or late, a little lower on
        -- the meter, but never a full off-window brick.
        local offTime = side * math.min(window * randRange(GREEN_BAND_NEAR_MIN, GREEN_BAND_NEAR_MAX), GREEN_NEAR_CAP)
        return { kind = "near", offTime = offTime, window = window }
    end
    if roll < GREEN_NEAR_CHANCE + GREEN_EDGE_CHANCE then
        -- Right at the edge of the green window.
        local offTime = side * window * randRange(GREEN_BAND_EDGE_MIN, GREEN_BAND_EDGE_MAX)
        return { kind = "edge", offTime = offTime, window = window }
    end
    -- Inside the green window, off center.
    local offTime = side * window * randRange(GREEN_BAND_INSIDE_MIN, GREEN_BAND_INSIDE_MAX)
    return { kind = "green", offTime = offTime, window = window }
end

local function consider(player, key)
    local now = time()
    if player ~= LocalPlayer then
        return
    end
    local hrp, sa, ba = findCharacter()
    if hrp ~= key or not sa then
        return
    end

    settleResult(hrp)

    local clipId = hrp:GetAttribute("Clip")
    local item = clipId ~= nil and Clips.list[clipId] or nil
    local t0 = numberOr(hrp:GetAttribute("T0"), 0)
    local shootAt = numberOr(hrp:GetAttribute("ShootAt"), 0)
    local letGo = numberOr(hrp:GetAttribute("LetGo"), 0)
    -- Dunks use the same Shot timing path, but the game reads BlockAction
    -- (Space) instead of ShootAction (E) to decide when the dunk releases.
    local isDunk = item ~= nil and item.kind == "shot"
        and (hrp:GetAttribute("Dunk") == true or Shot.kind(item) == "dunk")
    local shotActive = item ~= nil and item.kind == "shot"
        and shootAt > 0 and letGo == 0 and t0 > 0
        and (not isDunk or ba ~= nil)
    local releaseAction = if isDunk then ba else sa

    if state.active and (not shotActive or shootAt ~= state.shotAt) then
        if letGo > 0 then
            queueResult(state.shotAt, state.baselineAt, state.kind)
        end
        state.active = false
    end

    if not shotActive then
        return
    end

    local beat = numberOr(LocalPlayer:GetAttribute("Beat"), 0)
    local perfect = Shot.perfect(item, t0, shootAt, beat)
    if type(perfect) ~= "number" or perfect ~= perfect then
        return
    end

    if not state.active then
        local plan = choosePlan(now, isDunk)
        local target = perfect + (plan.offTime or 0) - CALL_LEAD
        if type(target) ~= "number" or target ~= target then
            return
        end
        state.active = true
        state.shotAt = shootAt
        state.target = target
        state.released = false
        state.fireAt = 0
        state.fireCount = 0
        state.isDunk = isDunk
        state.kind = plan.kind
        state.plan = plan
        state.actionName = if isDunk then "BlockAction" else "ShootAction"
        state.baselineAt = numberOr(hrp:GetAttribute("ResultAt"), -1)
        stats.shots += 1
        if plan.kind == "manual rest" then
            state.released = true
            record("HOLD", string.format("%s clip=%s manual until %.1f", state.actionName, tostring(item.name or clipId), greenState.restUntil))
        else
            record("ARM", string.format("%s clip=%s %s off=%+.4f win=%.4f callAt=%.4f perfect=%.4f",
                state.actionName, tostring(item.name or clipId), plan.kind, plan.offTime, plan.window, target, perfect))
        end
    else
        state.target = perfect + (state.plan.offTime or 0) - CALL_LEAD
    end

    if state.kind == "manual rest" then
        return
    end

    local retry = state.released and now - state.fireAt >= SIM_STEP * 2.5
    if now >= state.target and (not state.released or retry) then
        local firstAttempt = not state.released
        local ok, err = pcall(function()
            releaseAction:Fire(false)
        end)
        state.released = true
        state.fireAt = now
        state.fireCount += 1
        if firstAttempt and ok then
            local plan = state.plan
            if state.kind == "green" or state.kind == "edge" then
                greenState.claims += 1
                greenState.streak += 1
                stats.greenClaims = greenState.claims
                if greenState.claims >= greenState.restAfter then
                    local rest = randRange(GREEN_REST_MIN, GREEN_REST_MAX)
                    greenState.restUntil = now + rest
                    greenState.claims = 0
                    greenState.restAfter = rng:NextInteger(GREEN_REST_AFTER_MIN, GREEN_REST_AFTER_MAX)
                    stats.rests += 1
                    record("REST", string.format("auto assist paused for %.1fs", rest))
                end
            else
                greenState.streak = 0
                stats.nearEdges += 1
            end
            record("RELEASE", string.format("%s off=%+.4f fired=%s err=%s claims=%d streak=%d",
                state.kind, plan.offTime, tostring(ok), tostring(err), stats.greenClaims or 0,
                greenState.streak))
        end
    end
end

-- ===========================================================================
-- AutoGuard (hold G: steering assist toward the closest opponent)
-- ===========================================================================

local function fireMove(moveAction, x, y)
    if not moveAction then
        return false
    end
    local ok, err = pcall(function()
        moveAction:Fire(Vector2.new(x, y))
    end)
    if not ok then
        record("ERROR", "MoveAction:Fire failed: " .. tostring(err))
    end
    return ok
end

local function releaseGuard(moveAction)
    if guardState.moving then
        guardState.moving = false
        guardState.fireX = 0
        guardState.fireY = 0
        guardState.outWx = 0
        guardState.outWz = 0
        guardState.targetName = nil
        -- Hand control back to the physical keys as they are right now; firing
        -- zero would swallow a held W/A/S/D until the player re-presses it.
        local hw = held.move
        local mag = hw.Magnitude
        if mag > 1 then
            hw = hw.Unit
        end
        fireMove(moveAction, hw.X, hw.Y)
    end
end

-- Raw MoveAction (right, forward) to world XZ, inverting Movement.stick():
-- stick(raw) = (raw.X * u.Y - raw.Y * u.X, raw.X * u.X + raw.Y * u.Y),
-- world = (stick.X, -stick.Y) with u = ViewAction.Unit.
local function rawToWorld(rx, ry, viewState)
    if typeof(viewState) == "Vector2" and viewState.Magnitude > 0.5 and viewState.Magnitude <= 100 then
        local u = viewState.Unit
        local sx = rx * u.Y - ry * u.X
        local sy = rx * u.X + ry * u.Y
        return sx, -sy
    end
    return rx, -ry
end

-- World XZ to raw MoveAction, the exact inverse of rawToWorld.
local function worldToRaw(wx, wz, viewState)
    local sx, sy = wx, -wz
    if typeof(viewState) == "Vector2" and viewState.Magnitude > 0.5 and viewState.Magnitude <= 100 then
        local u = viewState.Unit
        return sx * u.Y + sy * u.X, -sx * u.X + sy * u.Y
    end
    return sx, sy
end

local function pickGuardTarget(character, hrp)
    local mySide = hrp:GetAttribute("Side")
    local myCourt = character and character:GetAttribute("Court")
    if myCourt == nil then
        myCourt = hrp:GetAttribute("Court")
    end
    local myPos = hrp.Position
    local best, bestD, bestHasBall = nil, math.huge, false
    local fallback, fallbackD = nil, math.huge
    for _, pl in ipairs(Players:GetPlayers()) do
        if pl ~= LocalPlayer then
            local ch = pl.Character
            local other = ch and ch:FindFirstChild("HumanoidRootPart")
            if other and other:IsDescendantOf(workspace) then
                local otherCourt = ch:GetAttribute("Court")
                if otherCourt == nil then
                    otherCourt = other:GetAttribute("Court")
                end
                local sameCourt = myCourt == nil or otherCourt == nil or otherCourt == myCourt
                if sameCourt then
                    local otherSide = other:GetAttribute("Side")
                    local d = (horizontal(other.Position) - horizontal(myPos)).Magnitude
                    if d <= GUARD_MAX_DIST then
                        if mySide ~= nil and otherSide ~= nil then
                            if otherSide ~= mySide and d < bestD then
                                best, bestD, bestHasBall = other, d, other:GetAttribute("HasBall") == true
                            end
                        elseif d < fallbackD then
                            fallback, fallbackD = other, d
                        end
                    end
                end
            end
        end
    end
    if best then
        return best, bestHasBall, bestD
    end
    if fallback then
        return fallback, fallback:GetAttribute("HasBall") == true, fallbackD
    end
    return nil, false, nil
end

local function considerGuard(now, key)
    local hrpFound, _, _, context, character = findCharacter()
    local moveAction = context and context:FindFirstChild("MoveAction")
    if not guardEnabled or stopped or not context or not moveAction or hrpFound ~= key then
        releaseGuard(moveAction)
        return
    end
    local hrp = hrpFound
    -- Holding G enables the steering assist; your own WASD still controls
    -- direction and speed. It does not hijack input while you have the ball.
    local gDown = held.g
    if not gDown or hrp:GetAttribute("HasBall") == true then
        if guardState.moving then
            record("GUARD", "stop (" .. (if not gDown then "G released" else "has ball") .. ")")
        end
        releaseGuard(moveAction)
        return
    end
    local myCourt = character and character:GetAttribute("Court")
    if myCourt == nil then
        myCourt = hrp:GetAttribute("Court")
    end
    if myCourt == nil then
        releaseGuard(moveAction)
        return
    end
    local target, _, targetDist = pickGuardTarget(character, hrp)
    if not target then
        releaseGuard(moveAction)
        return
    end

    local myPos = hrp.Position
    local tp = target.Position
    local vel = target.AssemblyLinearVelocity
    local lead = Vector3.new(vel.X, 0, vel.Z) * GUARD_LEAD
    if lead.Magnitude > GUARD_LEAD_MAX then
        lead = lead.Unit * GUARD_LEAD_MAX
    end
    local px, pz = tp.X + lead.X, tp.Z + lead.Z

    local hoop = nil
    if Courts then
        local ok, h = pcall(Courts.Hoop, hrp)
        if ok and typeof(h) == "Vector3" then
            hoop = h
        end
    end

    -- Stand a little on the hoop side of the player we are guarding, so the
    -- assist puts you between them and the basket instead of behind them.
    local aimX, aimZ = px, pz
    if hoop then
        local tx, tz = hoop.X - px, hoop.Z - pz
        local hd = math.sqrt(tx * tx + tz * tz)
        if hd > 0.5 then
            local off = math.min(GUARD_GAP, hd * 0.5)
            aimX += tx / hd * off
            aimZ += tz / hd * off
        end
    end

    local dx, dz = aimX - myPos.X, aimZ - myPos.Z
    local dist = math.sqrt(dx * dx + dz * dz)
    local targetName = target.Parent and target.Parent.Name or "?"
    if not guardState.moving then
        guardState.moving = true
        guardState.targetName = targetName
        guardState.outWx = 0
        guardState.outWz = 0
        record("GUARD", string.format("assist on target=%s dist=%.1f", targetName, targetDist or dist))
    end
    guardState.dist = dist

    local view = context:FindFirstChild("ViewAction")
    local viewState = view and view:GetState()

    -- Physical input, read off the simulation callback by the small loop.
    local phys = held.move
    local physMag = phys.Magnitude
    if physMag > 1 then
        phys = phys.Unit
        physMag = 1
    end
    local manual = physMag >= GUARD_DEADZONE
    local manualWx, manualWz = 0, 0
    if manual then
        manualWx, manualWz = rawToWorld(phys.X, phys.Y, viewState)
    end

    -- Assist vector toward the guard spot. It fades to zero at the spot.
    local assistX, assistZ = 0, 0
    if dist > GUARD_STOP then
        local ramp = math.clamp(dist / GUARD_RAMP, 0.15, 1)
        assistX = dx / dist * ramp
        assistZ = dz / dist * ramp
    end

    local targetWx, targetWz, speed
    if manual then
        -- Your stick magnitude is your speed. Steering only blends the
        -- assist in when you are already moving toward the spot (dot > 0);
        -- push away or sideways and you go exactly where you pressed.
        local dot = manualWx * assistX + manualWz * assistZ
        if dot <= 0 then
            targetWx, targetWz, speed = manualWx, manualWz, physMag
        else
            local weight = GUARD_STEER_WEIGHT * (0.35 + 0.65 * dot)
            local bx = manualWx * (1 - weight) + assistX * weight
            local bz = manualWz * (1 - weight) + assistZ * weight
            local bm = math.sqrt(bx * bx + bz * bz)
            if bm > 0.001 then
                targetWx, targetWz, speed = bx / bm, bz / bm, physMag
            else
                targetWx, targetWz, speed = manualWx, manualWz, physMag
            end
        end
    else
        -- No movement key: the assist follows at a walk, slower when close.
        local idle = GUARD_IDLE + (GUARD_IDLE_MAX - GUARD_IDLE) * math.clamp(dist / GUARD_RAMP, 0, 1)
        speed = if dist > GUARD_STOP then idle else 0
        targetWx, targetWz = assistX * speed, assistZ * speed
    end

    -- Smooth so the stick does not snap every time the target or camera moves.
    local alpha = GUARD_SMOOTH
    guardState.outWx += (targetWx - guardState.outWx) * alpha
    guardState.outWz += (targetWz - guardState.outWz) * alpha
    local outWx, outWz = guardState.outWx, guardState.outWz
    local outMag = math.sqrt(outWx * outWx + outWz * outWz)
    if outMag > 1 then
        outWx, outWz = outWx / outMag, outWz / outMag
        outMag = 1
    end
    -- Stop fully when the target is essentially reached and no key is held.
    if not manual and dist <= GUARD_STOP then
        outWx, outWz, outMag = 0, 0, 0
    end

    local rx, ry = 0, 0
    if outMag >= 0.02 then
        rx, ry = worldToRaw(outWx, outWz, viewState)
    end
    if math.abs(rx - guardState.fireX) + math.abs(ry - guardState.fireY) > 0.015 then
        if fireMove(moveAction, rx, ry) then
            guardState.fireX = rx
            guardState.fireY = ry
        end
    end
end

-- ===========================================================================
-- AutoBlock (press the game's own block for a nearby opponent's shot)
-- ===========================================================================

local function releaseBlock(blockAction)
    if blockState.pressed then
        blockState.pressed = false
        if blockAction then
            -- If the player is physically holding Space (manual block), hand the
            -- action back as pressed instead of cancelling their input.
            local keep = held.space
            pcall(function()
                blockAction:Fire(keep)
            end)
        end
    end
end

local function findBallHandler(hrp, character)
    local mySide = hrp:GetAttribute("Side")
    local myCourt = character and character:GetAttribute("Court")
    if myCourt == nil then
        myCourt = hrp:GetAttribute("Court")
    end
    local best, bestD = nil, math.huge
    for _, pl in ipairs(Players:GetPlayers()) do
        if pl ~= LocalPlayer and pl.Character then
            local other = pl.Character:FindFirstChild("HumanoidRootPart")
            if other and other:IsDescendantOf(workspace) and other:GetAttribute("HasBall") == true then
                local otherCourt = pl.Character:GetAttribute("Court")
                if otherCourt == nil then
                    otherCourt = other:GetAttribute("Court")
                end
                local sameCourt = myCourt == nil or otherCourt == nil or otherCourt == myCourt
                local otherSide = other:GetAttribute("Side")
                local isOpponent = mySide == nil or otherSide == nil or otherSide ~= mySide
                local d = (other.Position - hrp.Position).Magnitude
                if sameCourt and isOpponent and d < bestD then
                    best, bestD = other, d
                end
            end
        end
    end
    return best
end

local function considerBlock(now, key)
    local hrp, _, blockAction, _, character = findCharacter()
    if hrp ~= key or not blockAction then
        releaseBlock(blockAction)
        return
    end
    if not blockEnabled or stopped or not Defense then
        releaseBlock(blockAction)
        return
    end
    if hrp:GetAttribute("HasBall") == true then
        releaseBlock(blockAction)
        return
    end
    -- In Movement, G (StanceAction) turns Space from a jump into a block
    -- (vertical impulse is BlockAction - StanceAction). AutoBlock therefore
    -- only works while G is physically held, which is also what makes a block
    -- read as a normal user action.
    if BLOCK_MANUAL_ONLY and not held.g then
        if blockState.pressed then
            releaseBlock(blockAction)
            record("BLOCK", "released (G let go)")
        end
        blockState.shotMan = nil
        blockState.resolved = false
        return
    end

    local man = nil
    local okMan, found = pcall(Defense.Man, hrp)
    if okMan then
        man = found
    elseif blockState.diagManErr == nil then
        blockState.diagManErr = tostring(found)
        record("BLOCK", "Defense.Man error: " .. tostring(found))
    end
    if not man then
        local okScan, scanned = pcall(findBallHandler, hrp, character)
        if okScan then
            man = scanned
        elseif blockState.diagScanErr == nil then
            blockState.diagScanErr = tostring(scanned)
            record("BLOCK", "fallback scan error: " .. tostring(scanned))
        end
    end
    if not man then
        blockState.diagHolder = nil
        releaseBlock(blockAction)
        return
    end
    blockState.diagHolder = man.Parent and man.Parent.Name or "?"

    local clipId = man:GetAttribute("Clip")
    local item = clipId ~= nil and Clips.list[clipId] or nil
    local t0 = numberOr(man:GetAttribute("T0"), 0)
    local letGo = numberOr(man:GetAttribute("LetGo"), 0)
    local shooting = item ~= nil and item.kind == "shot" and t0 > 0 and letGo == 0
    if not shooting then
        blockState.diagSeen = string.format("c=%s kind=%s t0=%.2f lg=%s", tostring(clipId), tostring(item and item.kind), t0, tostring(man:GetAttribute("LetGo")))
        -- Shot finished, cancelled or never started.
        if blockState.pressed then
            releaseBlock(blockAction)
            record("BLOCK", "released (shot over)")
        end
        if blockState.shotMan == man and blockState.resolved then
            blockState.resolved = false
        end
        return
    end

    blockState.diagSeen = string.format("SHOT %s rel=%.2f t0=%.2f now=%.2f", tostring(item.name or clipId), numberOr(item.rel, -1), t0, now)
    blockState.diagShotSeen = (blockState.diagShotSeen or 0) + 1

    if blockState.shotMan ~= man or blockState.shotT0 ~= t0 then
        blockState.shotMan = man
        blockState.shotT0 = t0
        blockState.shotClip = clipId
        blockState.rel = numberOr(item.rel, 0.6)
        blockState.pressAt = t0 + blockState.rel - BLOCK_REMAIN - CALL_LEAD
        blockState.holdUntil = t0 + blockState.rel + BLOCK_HOLD
        blockState.pressed = false
        blockState.resolved = false
        blockState.pressedDist = nil
    end

    if not blockState.resolved and now >= blockState.pressAt then
        local d = (horizontal(man.Position) - horizontal(hrp.Position)).Magnitude
        local stillShooting = man:GetAttribute("Clip") == clipId and man:GetAttribute("HasBall") == true
        if d <= BLOCK_RANGE and stillShooting then
            local ok, err = pcall(function()
                blockAction:Fire(true)
            end)
            blockState.pressed = ok
            blockState.pressedAt = now
            blockState.pressedDist = d
            if ok then
                stats.blocks += 1
                stats.lastBlockDist = d
                stats.lastBlockRemain = t0 + blockState.rel - now
                record("BLOCK", string.format("attempt #%d clip=%s remain=%.3f dist=%.1f", stats.blocks, tostring(item.name or clipId), stats.lastBlockRemain, d))
            else
                record("ERROR", "BlockAction:Fire failed: " .. tostring(err))
            end
        else
            local who = man.Parent and man.Parent.Name or "?"
            if stats.lastSkipMan ~= who or now - (stats.lastSkipAt or 0) > 2 then
                stats.lastSkipMan = who
                stats.lastSkipAt = now
                record("BLOCK", string.format("skip %s dist=%.1f still=%s", who, d, tostring(stillShooting)))
            end
        end
        blockState.resolved = true
    end

    if blockState.pressed and now >= blockState.holdUntil then
        releaseBlock(blockAction)
        record("BLOCK", "released (hold done)")
    end
end

-- ===========================================================================
-- Hook
-- ===========================================================================

local function hookedSimulate(player, key, parent, dt)
    if not stopped and player == LocalPlayer then
        if greenEnabled then
            local ok, err = pcall(consider, player, key)
            if not ok then
                greenEnabled = false
                record("ERROR", "autogreen disabled: " .. tostring(err))
            end
        end
        if guardEnabled then
            local ok, err = pcall(considerGuard, time(), key)
            if not ok then
                guardEnabled = false
                releaseGuard(LocalPlayer:FindFirstChild("GameplayContext") and LocalPlayer.GameplayContext:FindFirstChild("MoveAction"))
                record("ERROR", "autoguard disabled: " .. tostring(err))
            end
        end
        if blockEnabled then
            local ok, err = pcall(considerBlock, time(), key)
            if not ok then
                blockEnabled = false
                releaseBlock(LocalPlayer:FindFirstChild("GameplayContext") and LocalPlayer.GameplayContext:FindFirstChild("BlockAction"))
                record("ERROR", "autoblock disabled: " .. tostring(err))
            end
        end
    end
    return oldSimulate(player, key, parent, dt)
end

Movement.SimulatePlayer = hookedSimulate

local api = {}
api.PlaceId = game.PlaceId
api.Mode = placeMode
api.BuildVersion = game.PlaceVersion
api.Stats = stats
api.Events = events

function api.Status()
    local parts = {
        string.format("shots=%d perfect=%d/%d claims=%d near=%d rests=%d", stats.shots, stats.perfect, stats.results, stats.greenClaims or 0, stats.nearEdges, stats.rests),
        string.format("active=%s released=%s target=%.4f", tostring(state.active), tostring(state.released), state.target),
        string.format("last=%s err=%s", tostring(stats.lastResult), tostring(stats.lastErr)),
        string.format("guard=%s moving=%s target=%s dist=%s out=%.2f,%.2f", tostring(guardEnabled), tostring(guardState.moving), tostring(guardState.targetName), guardState.dist and string.format("%.1f", guardState.dist) or "-", guardState.outWx, guardState.outWz),
        string.format("block=%s attempts=%d lastDist=%s gated=%s", tostring(blockEnabled), stats.blocks, stats.lastBlockDist and string.format("%.1f", stats.lastBlockDist) or "-", tostring(BLOCK_MANUAL_ONLY)),
        string.format("blkDiag holder=%s seen=%s shots=%s pressed=%s manErr=%s scanErr=%s", tostring(blockState.diagHolder), tostring(blockState.diagSeen), tostring(blockState.diagShotSeen), tostring(blockState.pressed), tostring(blockState.diagManErr), tostring(blockState.diagScanErr)),
    }
    if stopped then
        parts[#parts + 1] = "STOPPED"
    end
    return table.concat(parts, " | ")
end

function api.IsEnabled()
    return greenEnabled and not stopped
end

function api.Pause()
    greenEnabled = false
end

function api.Resume()
    if not stopped then
        greenEnabled = true
    end
end

function api.IsGuardEnabled()
    return guardEnabled and not stopped
end

function api.SetGuard(enabled)
    guardEnabled = enabled == true and not stopped
    if not guardEnabled then
        local ctx = LocalPlayer:FindFirstChild("GameplayContext")
        releaseGuard(ctx and ctx:FindFirstChild("MoveAction"))
    end
end

function api.IsBlockEnabled()
    return blockEnabled and not stopped
end

function api.SetBlock(enabled)
    blockEnabled = enabled == true and not stopped
    if not blockEnabled then
        local ctx = LocalPlayer:FindFirstChild("GameplayContext")
        releaseBlock(ctx and ctx:FindFirstChild("BlockAction"))
    end
end

function api.Stop()
    if stopped and Movement.SimulatePlayer ~= hookedSimulate then
        return
    end
    stopped = true
    greenEnabled = false
    guardEnabled = false
    blockEnabled = false
    local ctx = LocalPlayer:FindFirstChild("GameplayContext")
    releaseGuard(ctx and ctx:FindFirstChild("MoveAction"))
    releaseBlock(ctx and ctx:FindFirstChild("BlockAction"))
    if Movement.SimulatePlayer == hookedSimulate then
        Movement.SimulatePlayer = oldSimulate
    end
    if getgenv().RB_AutoGreen == api then
        getgenv().RB_AutoGreen = nil
    end
end

getgenv().RB_AutoGreen = api
record("READY", string.format("larp.cc engine loaded on %s (v%d); assist mode: E shoot, Space dunk, G guard assist, hold G+Space AutoBlock %s", placeMode, game.PlaceVersion, Defense and "ready" or "UNAVAILABLE"))

-- Load WindUI (open-source UI library).
local loaded, WindUI = pcall(function()
    local chunk = loadstring(game:HttpGet(WINDUI_URL))
    assert(type(chunk) == "function", "WindUI loader did not return a function")
    return chunk()
end)
if not loaded or type(WindUI) ~= "table" then
    warn("[larp.cc] WindUI failed to load, engine is still active: " .. tostring(WindUI))
    return
end

local okUI, uiError = pcall(function()
    WindUI:SetNotificationLower(true)

    -- Midnight Purple: near-black violet window (#090711), slightly lighter
    -- sidebar (#100D1C), soft violet cards (#191526), accent #A855F7, pale
    -- lavender text (#EDE9F5) and hairline borders (#292238).
    local midnightTheme = {
        Name = "MidnightPurple",
        Accent = Color3.fromHex("#A855F7"),
        Dialog = Color3.fromHex("#100D1C"),
        Outline = Color3.fromHex("#292238"),
        Text = Color3.fromHex("#EDE9F5"),
        Placeholder = Color3.fromHex("#8E85A6"),
        Background = Color3.fromHex("#090711"),
        Button = Color3.fromHex("#A855F7"),
        Icon = Color3.fromHex("#C4B5FD"),
        Toggle = Color3.fromHex("#A855F7"),
        Slider = Color3.fromHex("#A855F7"),
        Checkbox = Color3.fromHex("#A855F7"),
        PanelBackground = Color3.fromHex("#FFFFFF"),
        PanelBackgroundTransparency = 1, -- content floats on the window starfield
        SliderIcon = Color3.fromHex("#C4B5FD"),
        Primary = Color3.fromHex("#A855F7"),
        LabelBackground = Color3.fromHex("#090711"),
        LabelBackgroundTransparency = 0.25,
        ElementBackground = Color3.fromHex("#191526"),
        ElementBackgroundTransparency = 0,
        -- Sidebar tab pills: quiet at rest, soft purple on hover and active.
        TabBackgroundHover = Color3.fromHex("#A855F7"),
        TabBackgroundHoverTransparency = 0.92,
        TabBackgroundActive = Color3.fromHex("#A855F7"),
        TabBackgroundActiveTransparency = 0.86,
        TabBorder = Color3.fromHex("#A855F7"),
        TabBorderTransparencyActive = 0.5,
        TabTextTransparency = 0.42,
        TabTextTransparencyActive = 0,
        TabIconTransparency = 0.45,
        TabIconTransparencyActive = 0.05,
    }
    WindUI:AddTheme(midnightTheme)
    WindUI:SetTheme("MidnightPurple")

    local WINDOW_W = 600
    local SIDEBAR_W = 188
    local LOGO_SIZE = 30
    -- Custom window logo shown at the top-left of the topbar in place of the
    -- lucide crosshair icon. The image is read from Real's workspace (the same
    -- folder the executor's isfile/getcustomasset use), so the same PNG works
    -- without uploading it to Roblox. A Roblox asset ID can be set instead via
    -- LOGO_ASSET_ID. If none of these exists the default lucide icon stays.
    local LOGO_ASSET_ID = nil -- e.g. "rbxassetid://1234567890"
    local LOGO_CANDIDATES = {
        "larp.cc/assets/logo.png",
        "larp.cc/logo.png",
        "larp_logo.png",
    }

    local Window = WindUI:CreateWindow({
        Title = "larp.cc",
        Author = "Realistic Basketball | " .. placeMode,
        Icon = "crosshair",
        Folder = "larp.cc",
        Size = UDim2.fromOffset(WINDOW_W, 470),
        MinSize = Vector2.new(480, 320),
        SideBarWidth = SIDEBAR_W,
        Theme = "MidnightPurple",
        Resizable = false,
        ToggleKeybind = Enum.KeyCode.RightShift,
        IgnoreAlerts = true,
        User = { Enabled = false },
    })

    local mainFrame = Window.UIElements.Main

    -- Title colors: "larp" white, ".cc" purple (RichText is enabled by WindUI
    -- on this label; explicit tags override the theme's TextColor3).
    local topbar = Window.UIElements and mainFrame
        and mainFrame.Main and mainFrame.Main.Topbar
    local titleLabel = topbar and topbar.Left and topbar.Left.Title
        and topbar.Left.Title:FindFirstChild("Title")
    if titleLabel and titleLabel:IsA("TextLabel") then
        titleLabel.RichText = true
        titleLabel.Text = '<font color="#FFFFFF">larp</font><font color="#A855F7">.cc</font>'
    end

    -- Custom top-left logo: replaces WindUI's lucide topbar icon with the
    -- larp.cc image when the file is present in Real's workspace. The logo is
    -- re-checked periodically so saving/replacing the PNG shows up live without
    -- reloading the whole UI.
    local appliedLogoSource = nil
    local appliedLogoStamp = nil
    local appliedLogoAsset = nil

    local function resolveLogo()
        if type(LOGO_ASSET_ID) == "string" and LOGO_ASSET_ID ~= "" then
            return LOGO_ASSET_ID, "asset", LOGO_ASSET_ID
        end
        if type(isfile) == "function" and type(getcustomasset) == "function" then
            for _, path in ipairs(LOGO_CANDIDATES) do
                local okFile, exists = pcall(isfile, path)
                if okFile and exists then
                    local stamp = path
                    if type(readfile) == "function" then
                        local okRead, bytes = pcall(readfile, path)
                        if okRead and type(bytes) == "string" then
                            stamp = path .. ":" .. tostring(#bytes) .. ":" .. tostring(bytes:sub(1, 64))
                        end
                    end
                    if stamp == appliedLogoStamp then
                        return appliedLogoAsset, "file", stamp
                    end
                    local okAsset, asset = pcall(getcustomasset, path)
                    if okAsset and type(asset) == "string" and asset ~= "" then
                        return asset, "file", stamp
                    end
                end
            end
        end
        return nil
    end

    local function findIconFrame()
        if not (topbar and topbar.Left) then
            return nil
        end
        for _, child in ipairs(topbar.Left:GetChildren()) do
            if child:IsA("Frame") and child ~= (titleLabel and titleLabel.Parent)
                and child:FindFirstChildWhichIsA("ImageLabel", true) then
                return child
            end
        end
        return nil
    end

    local function applyLogo()
        local logoAsset, logoSource, logoStamp = resolveLogo()
        if not (logoAsset and logoSource) then
            return false
        end
        local iconFrame = findIconFrame()
        if not iconFrame then
            return false
        end
        if appliedLogoStamp == logoStamp then
            return true
        end
        for _, d in ipairs(iconFrame:GetDescendants()) do
            if d:IsA("ImageLabel") then
                d.Visible = false
            end
        end
        iconFrame.Size = UDim2.fromOffset(LOGO_SIZE, LOGO_SIZE)
        local logo = iconFrame:FindFirstChild("larp.cc.Logo")
        if logo and logo:IsA("ImageLabel") then
            logo:Destroy()
        end
        logo = Instance.new("ImageLabel")
        logo.Name = "larp.cc.Logo"
        logo.BackgroundTransparency = 1
        logo.Image = logoAsset
        logo.Size = UDim2.fromScale(1, 1)
        logo.AnchorPoint = Vector2.new(0.5, 0.5)
        logo.Position = UDim2.fromScale(0.5, 0.5)
        logo.ScaleType = Enum.ScaleType.Fit
        logo.ZIndex = iconFrame.ZIndex + 1
        logo.Parent = iconFrame
        appliedLogoSource = logoSource
        appliedLogoStamp = logoStamp
        appliedLogoAsset = logoAsset
        record("LOGO", "custom topbar logo loaded (" .. logoSource .. ")")
        return true
    end

    if not applyLogo() then
        -- WindUI creates the topbar icon frame in a task.spawn; retry once on
        -- the next deferral in case it was not parented yet.
        task.defer(function()
            pcall(applyLogo)
        end)
    end

    -- While the UI is alive, keep looking for the logo file so a PNG saved
    -- into the workspace afterwards appears without a reload.
    task.spawn(function()
        while not unloaded do
            if not pcall(applyLogo) then
                -- keep trying; a malformed or half-written file is retried later
            end
            task.wait(1.5)
        end
    end)

    -- Sidebar panel: #100D1C card with a #292238 hairline border, drawn behind
    -- WindUI's sidebar content (Main sits at ZIndex 97, above this and the stars).
    local sidebarBackdrop = Instance.new("Frame")
    sidebarBackdrop.Name = "larp.cc.Sidebar"
    sidebarBackdrop.BackgroundColor3 = Color3.fromHex("#100D1C")
    sidebarBackdrop.BackgroundTransparency = 0
    sidebarBackdrop.BorderSizePixel = 0
    sidebarBackdrop.Position = UDim2.fromOffset(6, 58)
    sidebarBackdrop.Size = UDim2.new(0, SIDEBAR_W - 12, 1, -64)
    sidebarBackdrop.ZIndex = 3
    sidebarBackdrop.Active = false
    local sidebarCorner = Instance.new("UICorner")
    sidebarCorner.CornerRadius = UDim.new(0, 14)
    sidebarCorner.Parent = sidebarBackdrop
    local sidebarStroke = Instance.new("UIStroke")
    sidebarStroke.Color = Color3.fromHex("#292238")
    sidebarStroke.Thickness = 1
    sidebarStroke.Transparency = 0.15
    sidebarStroke.Parent = sidebarBackdrop
    sidebarBackdrop.Parent = mainFrame

    -- One sidebar tab per feature, each with its own icon.
    local Tab = Window:Tab({
        Title = "AutoGreen",
        Icon = "zap",
    })
    local DefenseTab = Window:Tab({
        Title = "Defense",
        Icon = "shield",
    })
    local BlockTab = Window:Tab({
        Title = "AutoBlock",
        Icon = "hand",
    })

    -- More breathing room around the cards inside each tab.
    for _, tab in ipairs({ Tab, DefenseTab, BlockTab }) do
        local scroller = tab and tab.UIElements and tab.UIElements.ContainerFrame
        local pad = scroller and scroller:FindFirstChildOfClass("UIPadding")
        if pad then
            pad.PaddingTop = UDim.new(0, 24)
            pad.PaddingBottom = UDim.new(0, 24)
            pad.PaddingLeft = UDim.new(0, 24)
            pad.PaddingRight = UDim.new(0, 24)
        end
    end

    -- Sidebar layout: WindUI sizes the tab list against the raw sidebar width
    -- even though the scroller is padded on both sides, so the pills overflow
    -- the right edge and clip. Recompute the sidebar width from the window
    -- width and lay the tabs out inside the sidebar card with even insets.
    local TOPBAR_H = (Window.Topbar and Window.Topbar.Height) or 52
    local SIDEBAR_MIN, SIDEBAR_MAX = 164, 220
    local SIDEBAR_INSET_X = 14 -- from the sidebar edge; card sits 6 in -> 8 inside
    local SIDEBAR_PAD_TOP = 18
    local SIDEBAR_PAD_BOTTOM = 14
    local TAB_GAP = 8

    local sidebar = Window.UIElements.SideBar
    local sidebarContainer = Window.UIElements.SideBarContainer
    local mainBar = Window.UIElements.MainBar
    local tabList = sidebar and sidebar:FindFirstChild("Frame")

    local function layoutSidebar()
        if not (sidebar and sidebarContainer and mainBar and tabList) then
            return
        end
        local windowW = mainFrame.Size.X.Offset
        if windowW <= 0 then
            windowW = WINDOW_W
        end
        local sidebarW = math.clamp(math.floor(windowW * 0.32 + 0.5), SIDEBAR_MIN, SIDEBAR_MAX)
        Window.SideBarWidth = sidebarW
        sidebarContainer.Size = UDim2.new(0, sidebarW, 1, -TOPBAR_H)
        mainBar.Size = UDim2.new(1, -sidebarW, 1, -TOPBAR_H)
        sidebarBackdrop.Position = UDim2.fromOffset(6, TOPBAR_H + 6)
        sidebarBackdrop.Size = UDim2.new(0, sidebarW - 12, 1, -(TOPBAR_H + 12))

        local sidePad = sidebar:FindFirstChildOfClass("UIPadding")
        if sidePad then
            sidePad.PaddingLeft = UDim.new(0, SIDEBAR_INSET_X)
            sidePad.PaddingRight = UDim.new(0, SIDEBAR_INSET_X)
            sidePad.PaddingTop = UDim.new(0, SIDEBAR_PAD_TOP)
            sidePad.PaddingBottom = UDim.new(0, SIDEBAR_PAD_BOTTOM)
        end
        tabList.Size = UDim2.new(1, -SIDEBAR_INSET_X * 2, 0, 0)
        local listPad = tabList:FindFirstChildOfClass("UIPadding")
        if listPad then
            listPad.PaddingTop = UDim.new(0, 0)
            listPad.PaddingBottom = UDim.new(0, 0)
            listPad.PaddingLeft = UDim.new(0, 0)
            listPad.PaddingRight = UDim.new(0, 0)
        end
        local listLayout = tabList:FindFirstChildOfClass("UIListLayout")
        if listLayout then
            listLayout.Padding = UDim.new(0, TAB_GAP)
            listLayout.FillDirection = Enum.FillDirection.Vertical
            listLayout.HorizontalAlignment = Enum.HorizontalAlignment.Left
            listLayout.VerticalAlignment = Enum.VerticalAlignment.Top
        end
        for _, tab in ipairs({ Tab, DefenseTab, BlockTab }) do
            local pill = tab and tab.UIElements and tab.UIElements.Main
            if pill then
                pill.Size = UDim2.new(1, 0, 0, 0)
            end
        end
    end
    layoutSidebar()
    mainFrame:GetPropertyChangedSignal("Size"):Connect(layoutSidebar)

    local function setEnabled(enabled)
        if enabled then
            api.Resume()
        else
            api.Pause()
        end
        record("TOGGLE", if enabled then "AutoGreen enabled" else "AutoGreen disabled")
    end

    local Toggle = Tab:Toggle({
        Title = "Enable AutoGreen",
        Desc = "Hold E shoot | Space dunk | varied timing near the green, rests",
        Icon = "zap",
        Value = true,
        Callback = function(enabled)
            setEnabled(enabled)
            if WindUI and WindUI.Notify then
                WindUI:Notify({
                    Title = "larp.cc",
                    Content = if enabled then "AutoGreen enabled" else "AutoGreen disabled",
                    Icon = if enabled then "circle-check" else "circle-x",
                    Duration = 2,
                })
            end
        end,
    })

    local GuardToggle = DefenseTab:Toggle({
        Title = "Enable AutoGuard",
        Desc = "Hold G: steering assist toward closest opponent (WASD still yours)",
        Icon = "shield",
        Value = true,
        Callback = function(enabled)
            api.SetGuard(enabled)
            record("TOGGLE", if enabled then "AutoGuard enabled" else "AutoGuard disabled")
            if WindUI and WindUI.Notify then
                WindUI:Notify({
                    Title = "larp.cc",
                    Content = if enabled then "AutoGuard enabled (hold G)" else "AutoGuard disabled",
                    Icon = if enabled then "circle-check" else "circle-x",
                    Duration = 2,
                })
            end
        end,
    })

    local BlockToggle = BlockTab:Toggle({
        Title = "Enable AutoBlock",
        Desc = "Hold G near a shooter: block attempt timed to their release",
        Icon = "hand",
        Value = true,
        Callback = function(enabled)
            api.SetBlock(enabled)
            record("TOGGLE", if enabled then "AutoBlock enabled" else "AutoBlock disabled")
            if WindUI and WindUI.Notify then
                WindUI:Notify({
                    Title = "larp.cc",
                    Content = if enabled then "AutoBlock enabled" else "AutoBlock disabled",
                    Icon = if enabled then "circle-check" else "circle-x",
                    Duration = 2,
                })
            end
        end,
    })

    -- Card surface: solid #191526 fill with a #292238 hairline border. The
    -- WindUI card background is a 9-sliced squircle asset whose corners render
    -- as large blobs with the current library build, so clear that image and
    -- draw the surface with a plain rounded frame instead.
    local function styleCard(toggle)
        local card = toggle and toggle.ElementFrame
        if not card then
            return
        end
        if card:IsA("ImageLabel") or card:IsA("ImageButton") then
            card.Image = ""
            card.ImageTransparency = 1
        end
        card.BackgroundColor3 = Color3.fromHex("#191526")
        card.BackgroundTransparency = 0
        local existingCorner = card:FindFirstChildOfClass("UICorner")
        if not existingCorner then
            local corner = Instance.new("UICorner")
            corner.CornerRadius = UDim.new(0, 16)
            corner.Parent = card
        end
        local existingStroke = card:FindFirstChildOfClass("UIStroke")
        if not existingStroke then
            local stroke = Instance.new("UIStroke")
            stroke.Color = Color3.fromHex("#292238")
            stroke.Thickness = 1
            stroke.Transparency = 0
            stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
            stroke.Parent = card
        end
    end
    styleCard(Toggle)
    styleCard(GuardToggle)
    styleCard(BlockToggle)

    -- Make the engine state match the toggles' initial true values.
    setEnabled(true)
    api.SetGuard(true)
    api.SetBlock(true)

    -- WindUI adds the tab but does not auto-select it when elements are created
    -- in the same synchronous pass; without this the content pane stays blank.
    Window:SelectTab(1)

    -- Decorations: a sparse twinkling starfield rendered inside the window
    -- itself. A clipped overlay sits between WindUI's window background
    -- (ZIndex 1) and its content (ZIndex 97), so stars stay inside the frame,
    -- move with it, and never draw over the controls.
    local fxLayer = nil
    local fxConnection = nil
    local function destroyFx()
        if fxConnection then
            fxConnection:Disconnect()
            fxConnection = nil
        end
        if fxLayer then
            fxLayer:Destroy()
            fxLayer = nil
        end
    end

    local function unload()
        if unloaded then
            return
        end
        unloaded = true
        pcall(destroyFx)
        pcall(api.Stop)
        pcall(function()
            Window:Destroy()
        end)
        if getgenv().LarpCC and getgenv().LarpCC.Window == Window then
            getgenv().LarpCC = nil
        end
    end

    getgenv().LarpCC = {
        Window = Window,
        Tab = Tab,
        GreenTab = Tab,
        DefenseTab = DefenseTab,
        BlockTab = BlockTab,
        Toggle = Toggle,
        GuardToggle = GuardToggle,
        BlockToggle = BlockToggle,
        Engine = api,
        Unload = unload,
    }

    local okFx, fxError = pcall(function()
        local mainFrame = Window.UIElements.Main
        local rng = Random.new()

        local layer = Instance.new("Frame")
        layer.Name = "larp.cc.Decor"
        layer.BackgroundTransparency = 1
        layer.BorderSizePixel = 0
        layer.Size = UDim2.fromScale(1, 1)
        layer.Position = UDim2.fromScale(0, 0)
        layer.ClipsDescendants = true
        layer.Active = false
        layer.ZIndex = 2 -- above Window Background (1), below Main content (97)
        layer.Parent = mainFrame
        fxLayer = layer

        local function makeSparkle(parent, baseSize, color)
            local frame = Instance.new("Frame")
            frame.Name = "Sparkle"
            frame.BackgroundTransparency = 1
            frame.AnchorPoint = Vector2.new(0.5, 0.5)
            frame.Active = false
            frame.Size = UDim2.fromOffset(baseSize, baseSize)

            local halo = Instance.new("Frame")
            halo.Name = "Halo"
            halo.AnchorPoint = Vector2.new(0.5, 0.5)
            halo.Position = UDim2.fromScale(0.5, 0.5)
            halo.Size = UDim2.fromScale(1.4, 1.4)
            halo.BackgroundColor3 = color
            halo.BackgroundTransparency = 0.82
            halo.BorderSizePixel = 0
            halo.Active = false
            local haloCorner = Instance.new("UICorner")
            haloCorner.CornerRadius = UDim.new(1, 0)
            haloCorner.Parent = halo
            halo.Parent = frame

            local rayH = Instance.new("Frame")
            rayH.Name = "RayH"
            rayH.AnchorPoint = Vector2.new(0.5, 0.5)
            rayH.Position = UDim2.fromScale(0.5, 0.5)
            rayH.Size = UDim2.fromScale(1, 0.09)
            rayH.BackgroundColor3 = color
            rayH.BackgroundTransparency = 0.35
            rayH.BorderSizePixel = 0
            rayH.Active = false
            local rayHCorner = Instance.new("UICorner")
            rayHCorner.CornerRadius = UDim.new(1, 0)
            rayHCorner.Parent = rayH
            rayH.Parent = frame

            local rayV = rayH:Clone()
            rayV.Name = "RayV"
            rayV.Size = UDim2.fromScale(0.09, 1)
            rayV.Parent = frame

            local core = Instance.new("Frame")
            core.Name = "Core"
            core.AnchorPoint = Vector2.new(0.5, 0.5)
            core.Position = UDim2.fromScale(0.5, 0.5)
            core.Size = UDim2.fromScale(0.36, 0.36)
            core.Rotation = 45
            core.BackgroundColor3 = color
            core.BackgroundTransparency = 0.05
            core.BorderSizePixel = 0
            core.Active = false
            local coreCorner = Instance.new("UICorner")
            coreCorner.CornerRadius = UDim.new(0, 2)
            coreCorner.Parent = core
            core.Parent = frame

            frame.Parent = parent
            return frame, halo, core, rayH, rayV
        end

        -- Sparse starfield: a jittered 4x4 grid of small twinkling sparkles and
        -- 5 tiny slow drifting motes, white and purple only and dim enough to
        -- sit behind the controls without competing with them.
        local starPalette = {
            Color3.fromHex("#EDE9F5"),
            Color3.fromHex("#C4B5FD"),
            Color3.fromHex("#A855F7"),
        }
        local stars = {}
        local COLS, ROWS = 4, 4
        for row = 0, ROWS - 1 do
            for col = 0, COLS - 1 do
                local baseSize = 4.2 + rng:NextNumber() * 3.2
                local color = starPalette[rng:NextInteger(1, #starPalette)]
                local frame, halo, core, rayH, rayV = makeSparkle(layer, baseSize, color)
                stars[#stars + 1] = {
                    frame = frame,
                    halo = halo,
                    core = core,
                    rayH = rayH,
                    rayV = rayV,
                    fx = (col + 0.2 + rng:NextNumber() * 0.6) / COLS,
                    fy = (row + 0.2 + rng:NextNumber() * 0.6) / ROWS,
                    baseSize = baseSize,
                    baseRot = rng:NextNumber() * 90 - 45,
                    alpha = 0.5 + rng:NextNumber() * 0.42,
                    phase = rng:NextNumber() * math.pi * 2,
                    speed = 0.5 + rng:NextNumber() * 0.9,
                    sway = rng:NextNumber() * math.pi * 2,
                    swaySpeed = 0.25 + rng:NextNumber() * 0.3,
                    amp = 1.0 + rng:NextNumber() * 1.6,
                }
            end
        end

        -- A few slow dust motes drifting down through the starfield.
        local motes = {}
        for i = 1, 5 do
            local size = 1.2 + rng:NextNumber() * 1.1
            local frame = Instance.new("Frame")
            frame.Name = "Mote"
            frame.AnchorPoint = Vector2.new(0.5, 0.5)
            frame.Size = UDim2.fromOffset(size, size)
            frame.BackgroundColor3 = starPalette[rng:NextInteger(1, #starPalette)]
            frame.BackgroundTransparency = 0.4
            frame.BorderSizePixel = 0
            frame.Active = false
            local corner = Instance.new("UICorner")
            corner.CornerRadius = UDim.new(1, 0)
            corner.Parent = frame
            frame.Parent = layer
            motes[#motes + 1] = {
                frame = frame,
                rx = 0.06 + rng:NextNumber() * 0.88,
                y0 = rng:NextNumber(),
                speed = 5 + rng:NextNumber() * 6,
                drift = 3 + rng:NextNumber() * 5,
                freq = 0.25 + rng:NextNumber() * 0.35,
                phase = rng:NextNumber() * math.pi * 2,
                alpha = 0.35 + rng:NextNumber() * 0.3,
            }
        end

        local elapsed = 0
        fxConnection = RunService.RenderStepped:Connect(function(dt)
            elapsed += dt
            local size = layer.AbsoluteSize
            if not mainFrame.Visible or size.X < 2 or size.Y < 2 then
                return
            end
            local w, h = size.X, size.Y
            local halfW, halfH = w / 2, h / 2
            for _, s in ipairs(stars) do
                local x = halfW + (s.fx - 0.5) * (w - 28)
                    + math.sin(elapsed * s.swaySpeed + s.sway) * s.amp
                local y = halfH + (s.fy - 0.5) * (h - 28)
                    + math.cos(elapsed * s.swaySpeed * 0.8 + s.sway * 1.3) * s.amp
                local wave = 0.5 + 0.5 * math.sin(elapsed * s.speed + s.phase)
                local pulse = 0.3 + 0.7 * wave * wave
                local alpha = s.alpha * pulse
                local d = s.baseSize * (0.72 + 0.28 * pulse)
                s.frame.Position = UDim2.fromOffset(x, y)
                s.frame.Size = UDim2.fromOffset(d, d)
                s.frame.Rotation = s.baseRot + math.sin(elapsed * s.speed * 0.4 + s.phase) * 14
                s.halo.BackgroundTransparency = math.clamp(1 - 0.2 * alpha, 0, 1)
                s.core.BackgroundTransparency = math.clamp(1 - alpha, 0, 1)
                local rayT = math.clamp(1 - 0.7 * alpha, 0, 1)
                s.rayH.BackgroundTransparency = rayT
                s.rayV.BackgroundTransparency = rayT
            end
            local fallH = h + 12
            for _, m in ipairs(motes) do
                local progress = (m.y0 + elapsed * m.speed / fallH) % 1
                local x = 10 + m.rx * (w - 20) + math.sin(elapsed * m.freq + m.phase) * m.drift
                local y = progress * fallH - 6
                m.frame.Position = UDim2.fromOffset(x, y)
                m.frame.BackgroundTransparency = math.clamp(1 - m.alpha, 0, 1)
            end
        end)
    end)
    if not okFx then
        pcall(destroyFx)
        warn("[larp.cc] UI decoration error: " .. tostring(fxError))
    end

    WindUI:Notify({
        Title = "larp.cc",
        Content = "Loaded. E shoot, Space dunk, hold G for guard assist + AutoBlock.",
        Icon = "circle-check",
        Duration = 3,
    })
end)

if not okUI then
    warn("[larp.cc] UI error: " .. tostring(uiError))
end
