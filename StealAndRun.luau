--!nocheck
-- larp.cc - Steal And Run (RobRun) legit soft aim + ESP + loot/objective ESP.
-- Place 111313198658501, observed placeVersions 1637-1777 (probed live 2027-01-01/02).
--
-- Runtime facts this script is built on (all observed on that build):
--   * Characters carry a "RobRunBody" model with an animated bone rig that
--     the game's own hit test uses (ReplicatedFirst.RobRunShared.RobRunBodyShots):
--       head sphere   M_head_1_jnt (+0.16 along its X axis), squared radius 0.17682
--       body capsule  M_spine_1_jnt .. lerp(M_spine_3_jnt, M_neck_jnt, 0.25), radius 0.754
--       leg capsules  L/R_leg_1_jnt -> L/R_leg_2_jnt -> L/R_foot_1_jnt, radius 0.3625
--     The standard R15 parts are still present but can stretch far away from
--     that rig in some poses (a live probe saw the R15 Head 5 studs above the
--     root), so ESP boxes and aim points follow the RobRunBody bones instead.
--     The R15 parts are only a fallback when a character has no RobRunBody.
--   * Targets are led by their tracked root velocity in collectTargets. The
--     soft aim pull is a proportional controller and trails a moving target
--     by about (smoothness - 1) / 60 seconds; the lead cancels that lag plus
--     about one frame of input latency (predictionLead), so the camera
--     settles on the real hit point instead of behind fast players and cars.
--     Extra lead beyond that points ahead of a hitscan target, so the default
--     stays at one frame.
--   * The game locks the mouse to the centre (MouseBehavior.LockCenter) while
--     in play; a mousemoverel(80, 0) nudge rotated the camera yaw by about
--     1.11 degrees (signed slope ~ -0.0139 deg/px at hip fire, sensitivity 1),
--     so the camera follows real mouse movement and mousemoverel is the right
--     input path. Direct CFrame writes are overridden by the camera rig.
--   * ADS / aim state is LocalPlayer:GetAttribute("RobRunAiming") == true,
--     driven by the game's own right-mouse input (RobRunCombatClient).
--   * Shots use workspace.CurrentCamera.CFrame.LookVector as their direction
--     (RobRunCombatClient), so pointing the camera at the aim point is the
--     whole job; there is no separate aim remote to touch.
--   * Relation attributes used by the game's own crosshair tint logic
--     (RobRunCombatClient look()):
--       RobRunParty (number, equal parties are teammates)
--       RobRunRole  ("Cop" / "Robber", opposite roles are hostile)
--       RobRunSurrender (set on a surrendered player)
--   * Pitch and ADS degrees-per-pixel are NOT hardcoded: the script measures
--     both live with two small mousemoverel nudges per input mode and caches
--     the result. Numbers depend on the user's Roblox mouse sensitivity and
--     the game's ADS multiplier, so a constant would go stale.
--   * Loot / objective markers (live recon on placeVersion 1661, Looty Bay /
--     City zone). Interactables are tagged "RobRunUse" in CollectionService,
--     but the useful data is in attributes on invisible prompt parts:
--     UseAction / UseObject / UseNeedRole / UsePlayerAttr / UseLocked /
--     UseRarity / UseHold. Several prompts can share one position (Safe +
--     Mini Drill, Alarm + repair, Display + exhibit item, door Key + Open),
--     so markers are grouped per position. Real folders observed:
--       RobRunLootBags        Bag models with Owner; some models stream in empty
--       RobRunLootPrompts     Bag Search/Confiscate + salary / confiscated goods
--       RobRunCargo           Cargo_* MeshParts with CargoTake / CargoSeize
--                             prompts ~1.3 studs away, plus Smuggler's Van prompts
--       RobRunWorldLoot       Containers (safes, cashboxes, cabinets, alarms,
--                             terminals, displays) and Doors (locked ones have
--                             Break / Unlock / Lockpick Quietly prompts)
--       RobRunPlay.<Zone>     Loot / Showcase prompt parts; direct zone parts
--                             Secured Computer / ATM / Cash Pile; Npc_Fence_* Use parts
--       RobRunRefill          Armory / Refill Ammo
--       RobRunFenceCash       fence cash piles
--     No "Keypad" or "Extraction" objects exist on this build; the closest
--     equivalents are locked doors and the Fence / Smuggler's Van / salary /
--     Confiscated Goods drop-off markers. The scan only reads the folders
--     above, every 0.7 s: never workspace:GetDescendants() (60k+ instances).
--   * The game's client side RobRunAntiCheat folder is only a toggle table
--     (Bypass RemoteFunction, SetEnabled/Whitelist RemoteEvents); real checks
--     are server side. Nothing here touches those remotes. The aim is a slow
--     mouse pull that only runs while the user holds the aim key / ADS, with
--     no snap, no silent aim, no shot redirection and no remote calls.
--   * Optional extras (Extras tab, all off by default; v1777 module layout):
--       Infinite range / Wallbang (toggles) - hook RobRunBushes.cast (extend
--         the cast direction to 4000 studs / return nil so world geometry is
--         skipped) and RobRunBodyShots.cast (extend the max hit distance).
--       Car speed modifier (toggle + slider) - RobRunCarPhysics.step wrapper
--         scales a per-car clone of st.spec (maxFwd, maxBack, drive) without
--         mutating the shared RobRunCarSpec.Cars / with() tables.
--       Menu show/hide - RightShift toggles the window (Window:SetToggleKey).
--     Hooks are NOT installed at load: syncRuntimeHooks() patches only while
--     at least one extra toggle is on and restores the module tables when all
--     extras are off or Stop() is called. Server-side validation of range,
--     wallbang and car speed is not known from client scripts; these hooks
--     only change what the client sends.
--     Silent aim (SightView.shot camera spoof + spread override) was tried on
--     2027-01-02 and removed: the game kicked the test account on the first
--     shot fired with it on (error 267 "Kicked by our anticheat"; an earlier
--     build that patched at load got a 24h ban).

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local genv = getgenv()

-- Replace any previous copy of this engine/menu first.
local previous = genv.SR_ESP
if previous and type(previous.Stop) == "function" then
    pcall(previous.Stop)
end

local LocalPlayer = Players.LocalPlayer

-- Tunables --------------------------------------------------------------------
-- These are the only fixed performance constants; every camera sensitivity
-- value is measured at runtime (see "Mouse calibration" below).
local AIM_DEADZONE_DEG = 0.02  -- residual angular error treated as on target
local AIM_MAX_STEP_PX = 100    -- hard cap on pixels pushed in one frame
local AIM_PREDICT_MIN_SPEED = 1.5 -- studs/s below which the target counts as still
local AIM_PREDICT_MAX_SHIFT = 14 -- studs cap on how far the lead may move the aim point
local VEL_SMOOTH = 0.06        -- seconds; smoothing time constant for target velocity
local VEL_MAX_SPEED = 200      -- studs/s; larger jumps count as a teleport and reset velocity
local VEL_STALE = 0.35         -- seconds without a sample before a track restarts
local BOUNDS_MAX_OFFSET = 5.0  -- studs; bone farther than this from the root is ignored (live rig stays within ~4.1)
local BOUNDS_MIN_DY = -4.2     -- studs; lowest plausible bone offset below the root
local BOUNDS_MAX_DY = 2.8      -- studs; highest plausible bone offset above the root
local BOUNDS_MIN_Z = 0.35      -- view-space depth below which a point is not projected
local BOX_PAD_RADIUS = 0.42    -- studs; padding around the bone centre line for the ESP box
local CAL_HIP_NUDGE = 60       -- px for the calibration nudge at hip fire
local CAL_ADS_NUDGE = 18       -- px for the calibration nudge while ADS
local CAL_SETTLE = 0.10        -- seconds the camera must hold still
local CAL_TIMEOUT = 1.4        -- give up waiting for the camera to settle
local ESP_FADE = 0.75          -- seconds a lost target's drawings stay hidden
local LOOT_SCAN_INTERVAL = 0.7 -- seconds between world marker rescans
local LOOT_FADE = 0.75         -- seconds an unseen marker's drawings stay hidden
local LOOT_MAX_DRAWN = 120     -- nearest on-screen markers drawn per frame (frame-cost cap)
local LOOT_MIN_Z = 0.35        -- view-space depth below which a marker is not projected
local LOOT_MAX_ACTIONS = 4     -- action names appended to one marker label
local INFINITE_RANGE_STUDS = 4000 -- studs; shot distance while infinite range is on
local CAR_SPEED_MAX_MULT = 5.0 -- highest car speed multiplier the slider allows

local state = {
    running = true,
    -- aim
    aimEnabled = true,
    aimKey = "MouseRight",
    assistOnAds = true,
    fovRadius = 90,
    smoothness = 4,
    -- The proportional pull trails a moving target by roughly
    -- (smoothness - 1) / 60 s; the default extra lead adds about one frame of
    -- input latency on top. Kept small on purpose: the shot ray is hitscan
    -- against the target's current bone positions, so a large lead would make
    -- the camera sit ahead of the body.
    maxDist = 180,
    onlyVisible = false,
    aimIgnoreTeammates = true,
    aimIgnoreSurrendered = true,
    hostileOnly = false,
    preferHead = true,
    prediction = true,
    predictionLead = 0.02,
    -- esp
    espEnabled = true,
    espDistance = 300,
    showBox = true,
    showSkeleton = true,
    showName = true,
    showDistance = true,
    showHealth = true,
    showTeammates = false,
    showSurrendered = true,
    -- loot / objective esp
    lootEnabled = true,
    lootDistance = 160,
    lootShowBags = true,
    lootShowCargo = true,
    lootShowContainers = true,
    lootShowStreet = true,
    lootShowShowcases = true,
    lootShowObjectives = true,
    lootShowDoors = false,
    lootShowActions = true,
    lootShowDistance = true,
    -- combat / vehicle extras
    infiniteRange = false,
    wallbang = false,
    carSpeedEnabled = false,
    carSpeedMultiplier = 1.5,
    -- status
    lastAimErrYaw = 0,
    lastAimErrPitch = 0,
    lastTrueErrYaw = 0,
    lastTrueErrPitch = 0,
    lastTargetSpeed = 0,
    lastLead = 0,
    aimTarget = nil,
}

-- Palette
local COLOR_HOSTILE = Color3.fromRGB(255, 84, 96)
local COLOR_NEUTRAL = Color3.fromRGB(232, 226, 255)
local COLOR_TEAMMATE = Color3.fromRGB(88, 214, 132)
local COLOR_SKELETON = Color3.fromRGB(190, 170, 255)
local COLOR_DISTANCE = Color3.fromRGB(200, 190, 220)
local COLOR_HEALTH = Color3.fromRGB(88, 214, 132)
local COLOR_FOV = Color3.fromRGB(168, 85, 247)
local COLOR_LOOT_BAG = Color3.fromRGB(255, 202, 87)
local COLOR_LOOT_CARGO = Color3.fromRGB(255, 138, 76)
local COLOR_LOOT_CONTAINER = Color3.fromRGB(96, 200, 255)
local COLOR_LOOT_SHOP = Color3.fromRGB(255, 128, 196)
local COLOR_LOOT_OBJECTIVE = Color3.fromRGB(190, 150, 255)
local COLOR_LOOT_DOOR = Color3.fromRGB(160, 176, 220)

-- Rig data --------------------------------------------------------------------
-- RobRunBody bone rig (what the game's own hit test uses).
local BODY_BONES = {
    "mainRigBody",
    "M_spine_1_jnt", "M_spine_2_jnt", "M_spine_3_jnt", "M_neck_jnt", "M_head_1_jnt",
    "L_arm_1_jnt", "L_arm_2_jnt", "L_arm_3_jnt",
    "R_arm_1_jnt", "R_arm_2_jnt", "R_arm_3_jnt",
    "L_leg_1_jnt", "L_leg_2_jnt", "L_leg_3_jnt", "L_foot_1_jnt",
    "R_leg_1_jnt", "R_leg_2_jnt", "R_leg_3_jnt", "R_foot_1_jnt",
}
local BODY_SEGMENTS = {
    { "mainRigBody", "M_spine_1_jnt" },
    { "M_spine_1_jnt", "M_spine_2_jnt" },
    { "M_spine_2_jnt", "M_spine_3_jnt" },
    { "M_spine_3_jnt", "M_neck_jnt" },
    { "M_neck_jnt", "M_head_1_jnt" },
    { "M_spine_3_jnt", "L_arm_1_jnt" },
    { "L_arm_1_jnt", "L_arm_2_jnt" },
    { "L_arm_2_jnt", "L_arm_3_jnt" },
    { "M_spine_3_jnt", "R_arm_1_jnt" },
    { "R_arm_1_jnt", "R_arm_2_jnt" },
    { "R_arm_2_jnt", "R_arm_3_jnt" },
    { "mainRigBody", "L_leg_1_jnt" },
    { "L_leg_1_jnt", "L_leg_2_jnt" },
    { "L_leg_2_jnt", "L_leg_3_jnt" },
    { "L_leg_3_jnt", "L_foot_1_jnt" },
    { "mainRigBody", "R_leg_1_jnt" },
    { "R_leg_1_jnt", "R_leg_2_jnt" },
    { "R_leg_2_jnt", "R_leg_3_jnt" },
    { "R_leg_3_jnt", "R_foot_1_jnt" },
}
-- Standard R15 / R6 parts, used only when a character has no usable RobRunBody.
local R15_PARTS = {
    "Head", "UpperTorso", "LowerTorso",
    "LeftUpperArm", "LeftLowerArm", "LeftHand",
    "RightUpperArm", "RightLowerArm", "RightHand",
    "LeftUpperLeg", "LeftLowerLeg", "LeftFoot",
    "RightUpperLeg", "RightLowerLeg", "RightFoot",
}
local R15_SEGMENTS = {
    { "UpperTorso", "Head" },
    { "UpperTorso", "LowerTorso" },
    { "LowerTorso", "LeftUpperLeg" },
    { "LowerTorso", "RightUpperLeg" },
    { "LeftUpperLeg", "LeftLowerLeg" },
    { "LeftLowerLeg", "LeftFoot" },
    { "RightUpperLeg", "RightLowerLeg" },
    { "RightLowerLeg", "RightFoot" },
    { "UpperTorso", "LeftUpperArm" },
    { "LeftUpperArm", "LeftLowerArm" },
    { "LeftLowerArm", "LeftHand" },
    { "UpperTorso", "RightUpperArm" },
    { "RightUpperArm", "RightLowerArm" },
    { "RightLowerArm", "RightHand" },
}
local R6_PARTS = { "Head", "Torso", "Left Arm", "Right Arm", "Left Leg", "Right Leg" }
local R6_SEGMENTS = {
    { "Torso", "Head" },
    { "Torso", "Left Arm" },
    { "Torso", "Right Arm" },
    { "Torso", "Left Leg" },
    { "Torso", "Right Leg" },
}
local SKELETON_LINE_COUNT = #BODY_SEGMENTS

-- Rig lookup is cached per character; the cache is weak so respawned
-- characters are collected normally.
local rigCache = setmetatable({}, { __mode = "k" })

local function resolveRig(char)
    local cached = rigCache[char]
    if cached then
        if cached.kind == "bones" then
            if cached.anchor and cached.anchor.Parent then
                return cached
            end
        elseif char:FindFirstChild("RobRunBody") == nil and cached.anchor and cached.anchor.Parent then
            return cached
        end
        rigCache[char] = nil
    end

    local body = char:FindFirstChild("RobRunBody")
    if body then
        local parts = {}
        local found = 0
        for _, name in ipairs(BODY_BONES) do
            local bone = body:FindFirstChild(name, true)
            if bone and bone:IsA("Bone") then
                parts[name] = bone
                found += 1
            end
        end
        if found >= 8 and parts.M_head_1_jnt and parts.M_spine_1_jnt and parts.M_spine_3_jnt then
            local rig = {
                kind = "bones",
                parts = parts,
                list = BODY_BONES,
                segments = BODY_SEGMENTS,
                anchor = parts.M_head_1_jnt,
            }
            rigCache[char] = rig
            return rig
        end
    end

    local list, segments
    if char:FindFirstChild("UpperTorso") then
        list, segments = R15_PARTS, R15_SEGMENTS
    else
        list, segments = R6_PARTS, R6_SEGMENTS
    end
    local parts = {}
    local found = 0
    for _, name in ipairs(list) do
        local part = char:FindFirstChild(name)
        if part and part:IsA("BasePart") then
            parts[name] = part
            found += 1
        end
    end
    -- Streaming can leave a character with only a couple of limb parts and
    -- no Head/Torso; that is not a usable rig, and caching it would leave the
    -- anchor nil.
    local anchor = parts.Head or parts.Torso
    if found < 2 or not anchor then
        return nil
    end
    local rig = {
        kind = "parts",
        parts = parts,
        list = list,
        segments = segments,
        anchor = anchor,
    }
    rigCache[char] = rig
    return rig
end

local function rigPoint(rig, name)
    local inst = rig.parts[name]
    if not inst or not inst.Parent then
        return nil
    end
    if rig.kind == "bones" then
        return inst.TransformedWorldCFrame.Position
    end
    return inst.Position
end

local function finite(v)
    return v == v and v ~= math.huge and v ~= -math.huge
end

-- Projects every rig point and returns the screen-space box (bones padded by
-- BOX_PAD_RADIUS at their own depth) plus the projected joint positions for
-- the skeleton. Bones too far from the root and points on or behind the near
-- plane are skipped, so a stretched pose or a point next to the camera cannot
-- blow the box up.
local function projectRig(cam, rig, rootPos)
    local vp = cam.ViewportSize
    local rootSp = cam:WorldToViewportPoint(rootPos)
    if rootSp.Z <= BOUNDS_MIN_Z then
        return nil
    end
    local fov = math.rad(math.clamp(cam.FieldOfView, 5, 120))
    local focal = (vp.Y * 0.5) / math.tan(fov * 0.5)
    local left, top, right, bottom = math.huge, math.huge, -math.huge, -math.huge
    local screen = {}
    local count = 0
    for _, name in ipairs(rig.list) do
        local wp = rigPoint(rig, name)
        if wp then
            local dx, dy, dz = wp.X - rootPos.X, wp.Y - rootPos.Y, wp.Z - rootPos.Z
            if dy >= BOUNDS_MIN_DY and dy <= BOUNDS_MAX_DY
                and dx * dx + dy * dy + dz * dz <= BOUNDS_MAX_OFFSET * BOUNDS_MAX_OFFSET
            then
                local sp = cam:WorldToViewportPoint(wp)
                if sp.Z > BOUNDS_MIN_Z and finite(sp.X) and finite(sp.Y) then
                    screen[name] = Vector2.new(sp.X, sp.Y)
                    count += 1
                    local pad = math.min(BOX_PAD_RADIUS * focal / sp.Z, vp.Y * 0.75)
                    local l, r = sp.X - pad, sp.X + pad
                    local t, b = sp.Y - pad, sp.Y + pad
                    if l < left then left = l end
                    if r > right then right = r end
                    if t < top then top = t end
                    if b > bottom then bottom = b end
                end
            end
        end
    end
    if count < 2 then
        return nil
    end
    if (right - left) > vp.X * 1.5 or (bottom - top) > vp.Y * 1.5 then
        return nil
    end
    return { left = left, top = top, right = right, bottom = bottom, screen = screen }
end

-- Relations (same rules as the game's crosshair colour logic)
local function isTeammateOf(player, localParty)
    if localParty == nil then
        return false
    end
    local party = player:GetAttribute("RobRunParty")
    return party ~= nil and party == localParty
end

local function isHostileTo(player, localRole)
    local role = player:GetAttribute("RobRunRole")
    if localRole == "Cop" then
        return role == "Robber"
    elseif localRole == "Robber" then
        return role == "Cop"
    end
    return false
end

local function aimAllowed(t)
    if t.health <= 0 then
        return false
    end
    if t.teammate and state.aimIgnoreTeammates then
        return false
    end
    if t.surrendered and state.aimIgnoreSurrendered then
        return false
    end
    if state.hostileOnly and not t.hostile then
        return false
    end
    return true
end

local function espAllowed(t)
    if t.health <= 0 then
        return false
    end
    if t.teammate and not state.showTeammates then
        return false
    end
    if t.surrendered and not state.showSurrendered then
        return false
    end
    return true
end

local function targetColor(t)
    if t.teammate then
        return COLOR_TEAMMATE
    elseif t.hostile then
        return COLOR_HOSTILE
    end
    return COLOR_NEUTRAL
end

-- Target collection ------------------------------------------------------------
-- Per-player smoothed velocity, based on HumanoidRootPart position. The track
-- restarts on a different character, a stale gap or a jump too fast to be
-- movement (teleport / respawn / vehicle swap).
local velocityTrack = {} -- userId -> { char, pos, time, vx, vy, vz, speed }

local function updateVelocity(userId, char, pos, now)
    local rec = velocityTrack[userId]
    if not rec or rec.char ~= char or now < rec.time or now - rec.time > VEL_STALE then
        rec = { char = char, pos = pos, time = now, vx = 0, vy = 0, vz = 0, speed = 0 }
        velocityTrack[userId] = rec
        return 0, 0, 0, 0
    end
    local delta = now - rec.time
    if delta >= 0.008 then
        local vx = (pos.X - rec.pos.X) / delta
        local vy = (pos.Y - rec.pos.Y) / delta
        local vz = (pos.Z - rec.pos.Z) / delta
        local instSpeed = math.sqrt(vx * vx + vy * vy + vz * vz)
        if instSpeed > VEL_MAX_SPEED then
            rec.vx, rec.vy, rec.vz, rec.speed = 0, 0, 0, 0
        else
            local alpha = 1 - math.exp(-delta / VEL_SMOOTH)
            rec.vx += (vx - rec.vx) * alpha
            rec.vy += (vy - rec.vy) * alpha
            rec.vz += (vz - rec.vz) * alpha
            rec.speed = math.sqrt(rec.vx * rec.vx + rec.vy * rec.vy + rec.vz * rec.vz)
        end
        rec.pos = pos
        rec.time = now
    end
    return rec.vx, rec.vy, rec.vz, rec.speed
end

local function collectTargets(cam, localParty, localRole, now)
    local camPos = cam.CFrame.Position
    local maxDistance = math.max(state.espDistance, state.maxDist) + 20
    local list = {}
    for _, player in ipairs(Players:GetPlayers()) do
        if player ~= LocalPlayer then
            local char = player.Character
            local humanoid = char and char:FindFirstChildOfClass("Humanoid")
            local root = char and char:FindFirstChild("HumanoidRootPart")
            if char and humanoid and root and humanoid.Health > 0 then
                local rootPos = root.Position
                local distance = (rootPos - camPos).Magnitude
                if distance <= maxDistance then
                    local rig = resolveRig(char)
                    if rig then
                        -- Aim points match the game's hit geometry: the head
                        -- hit sphere on M_head_1_jnt, or the centre of the
                        -- body capsule (M_spine_1_jnt .. spine_3/neck lerp).
                        local headPos, torsoPos
                        if rig.kind == "bones" then
                            local hcf = rig.parts.M_head_1_jnt.TransformedWorldCFrame
                            headPos = hcf.Position + hcf.XVector * 0.16
                            local spine1 = rigPoint(rig, "M_spine_1_jnt")
                            local spine3 = rigPoint(rig, "M_spine_3_jnt")
                            local neck = rigPoint(rig, "M_neck_jnt")
                            if spine1 and spine3 and neck then
                                torsoPos = (spine1 + spine3:Lerp(neck, 0.25)) * 0.5
                            else
                                torsoPos = spine3 or spine1 or rootPos
                            end
                        else
                            local head = rig.parts.Head
                            local torso = rig.parts.UpperTorso or rig.parts.Torso or root
                            headPos = head and head.Position or (torso.Position + Vector3.new(0, 1.5, 0))
                            torsoPos = torso.Position
                        end
                        local aimWorld = state.preferHead and headPos or torsoPos
                        local surrendered = player:GetAttribute("RobRunSurrender") == true
                        local vx, vy, vz, speed = updateVelocity(player.UserId, char, rootPos, now)

                        -- Velocity lead. The proportional pull trails a moving
                        -- target by about (smoothness - 1) / 60 seconds; aiming
                        -- at the point the target will occupy after that lag
                        -- (plus the extra lead) cancels it, so the camera
                        -- settles on the target's current hit point instead of
                        -- behind it. The shift is capped in studs.
                        local aimPoint = aimWorld
                        local leadTime = 0
                        if state.prediction and speed >= AIM_PREDICT_MIN_SPEED then
                            local smooth = math.clamp(tonumber(state.smoothness) or 4, 2, 12)
                            local extraLead = math.clamp(tonumber(state.predictionLead) or 0, 0, 0.5)
                            leadTime = math.clamp((smooth - 1) / 60, 0, 0.25) + extraLead
                            local shift = math.min(speed * leadTime, AIM_PREDICT_MAX_SHIFT)
                            local scale = shift / speed
                            aimPoint = aimPoint + Vector3.new(vx * scale, vy * scale, vz * scale)
                            leadTime = scale
                        end

                        local sp, onScreen = cam:WorldToViewportPoint(aimPoint)
                        list[#list + 1] = {
                            userId = player.UserId,
                            player = player,
                            char = char,
                            humanoid = humanoid,
                            root = root,
                            rig = rig,
                            name = player.Name,
                            distance = distance,
                            health = humanoid.Health,
                            maxHealth = math.max(humanoid.MaxHealth, 1),
                            teammate = isTeammateOf(player, localParty),
                            surrendered = surrendered,
                            hostile = isHostileTo(player, localRole),
                            aimWorld = aimWorld,
                            aimPoint = aimPoint,
                            aimScreen = Vector2.new(sp.X, sp.Y),
                            aimOnScreen = onScreen and sp.Z > BOUNDS_MIN_Z,
                            rootPosition = rootPos,
                            velX = vx,
                            velY = vy,
                            velZ = vz,
                            speed = speed,
                            lead = leadTime,
                        }
                    end
                end
            end
        end
    end
    for id, rec in pairs(velocityTrack) do
        if now - rec.time > 1.5 then
            velocityTrack[id] = nil
        end
    end
    return list
end

-- ESP drawing ------------------------------------------------------------------
local canDraw = type(Drawing) == "table" and type(Drawing.new) == "function"
local espPools = {} -- userId -> pool entry
local fovCircle = nil

local function newLine()
    local line = Drawing.new("Line")
    line.Visible = false
    line.Thickness = 1
    line.Transparency = 1
    line.Color = COLOR_SKELETON
    return line
end

local function newSquare()
    local square = Drawing.new("Square")
    square.Visible = false
    square.Thickness = 1
    square.Transparency = 1
    return square
end

local function newText(size)
    local text = Drawing.new("Text")
    text.Visible = false
    text.Size = size
    text.Center = true
    text.Outline = true
    text.OutlineColor = Color3.new(0, 0, 0)
    text.Color = COLOR_NEUTRAL
    return text
end

local function createPool()
    local entry = {
        skel = {},
        box = { newLine(), newLine(), newLine(), newLine() },
        nameText = newText(14),
        distText = newText(13),
        healthBg = newSquare(),
        healthBar = newSquare(),
        lastSeen = 0,
    }
    for i = 1, SKELETON_LINE_COUNT do
        entry.skel[i] = newLine()
    end
    entry.healthBg.Filled = true
    entry.healthBg.Color = Color3.fromRGB(20, 16, 32)
    entry.healthBg.Transparency = 0.45
    entry.healthBar.Filled = true
    entry.healthBar.Color = COLOR_HEALTH
    entry.healthBar.Transparency = 1
    return entry
end

local function removePool(entry)
    for _, line in ipairs(entry.skel) do
        pcall(function() line:Remove() end)
    end
    for _, line in ipairs(entry.box) do
        pcall(function() line:Remove() end)
    end
    pcall(function() entry.nameText:Remove() end)
    pcall(function() entry.distText:Remove() end)
    pcall(function() entry.healthBg:Remove() end)
    pcall(function() entry.healthBar:Remove() end)
end

local function hidePool(entry)
    for _, line in ipairs(entry.skel) do
        line.Visible = false
    end
    for _, line in ipairs(entry.box) do
        line.Visible = false
    end
    entry.nameText.Visible = false
    entry.distText.Visible = false
    entry.healthBg.Visible = false
    entry.healthBar.Visible = false
    entry.rect = nil
end

local function clearAllEsp()
    for id, entry in pairs(espPools) do
        removePool(entry)
        espPools[id] = nil
    end
end

local function drawTarget(cam, target, now)
    if not canDraw then
        return
    end
    local entry = espPools[target.userId]
    if not entry then
        entry = createPool()
        espPools[target.userId] = entry
    end
    entry.lastSeen = now

    local snap = projectRig(cam, target.rig, target.rootPosition)
    if not snap then
        hidePool(entry)
        return
    end
    local left, top, right, bottom = snap.left, snap.top, snap.right, snap.bottom
    local vp = cam.ViewportSize
    if right < 0 or left > vp.X or bottom < 0 or top > vp.Y then
        hidePool(entry)
        return
    end
    entry.rect = { left = left, top = top, right = right, bottom = bottom }

    local color = targetColor(target)

    -- Box
    local box = entry.box
    if state.showBox then
        local corners = {
            Vector2.new(left, top),
            Vector2.new(right, top),
            Vector2.new(right, bottom),
            Vector2.new(left, bottom),
        }
        for i = 1, 4 do
            local from = corners[i]
            local to = corners[(i % 4) + 1]
            box[i].From = from
            box[i].To = to
            box[i].Color = color
            box[i].Thickness = 1
            box[i].Transparency = 0.88
            box[i].Visible = true
        end
    else
        for i = 1, 4 do
            box[i].Visible = false
        end
    end

    -- Skeleton
    local skel = entry.skel
    local segments = target.rig.segments
    for i = 1, SKELETON_LINE_COUNT do
        local line = skel[i]
        local seg = segments[i]
        local shown = false
        if state.showSkeleton and seg then
            local pa = snap.screen[seg[1]]
            local pb = snap.screen[seg[2]]
            if pa and pb then
                line.From = pa
                line.To = pb
                line.Color = COLOR_SKELETON
                line.Thickness = 1.6
                line.Transparency = 0.9
                line.Visible = true
                shown = true
            end
        end
        if not shown then
            line.Visible = false
        end
    end

    -- Name / distance
    local midX = (left + right) * 0.5
    local nameText, distText = entry.nameText, entry.distText
    if state.showName then
        nameText.Text = target.name
        nameText.Position = Vector2.new(midX, top - 17)
        nameText.Color = color
        nameText.Visible = true
    else
        nameText.Visible = false
    end
    if state.showDistance then
        distText.Text = string.format("%d studs", math.floor(target.distance + 0.5))
        distText.Position = Vector2.new(midX, bottom + 4)
        distText.Color = COLOR_DISTANCE
        distText.Visible = true
    else
        distText.Visible = false
    end

    -- Health bar on the left edge
    if state.showHealth then
        local boxH = math.max(bottom - top, 8)
        local barW = 3
        local barX = left - 7
        local frac = math.clamp(target.health / target.maxHealth, 0, 1)
        entry.healthBg.Position = Vector2.new(barX - 1, top - 1)
        entry.healthBg.Size = Vector2.new(barW + 2, boxH + 2)
        entry.healthBg.Visible = true
        entry.healthBar.Position = Vector2.new(barX, top + boxH * (1 - frac))
        entry.healthBar.Size = Vector2.new(barW, math.max(boxH * frac, 1))
        entry.healthBar.Color = COLOR_HEALTH
        entry.healthBar.Visible = true
    else
        entry.healthBg.Visible = false
        entry.healthBar.Visible = false
    end
end


-- Loot / objective ESP ----------------------------------------------------------
-- Markers are derived from the game's Use* prompt attributes and live folder
-- contents; no object names or positions are hardcoded as game data. Scans are
-- throttled and limited to the folders listed at the top of the file.
local lootMarkers = {}
local lootScan = {
    nextScan = 0,
    lastScan = 0,
    lastScanMs = 0,
    lastCount = 0,
    scans = 0,
    role = nil,
    error = nil,
}
local lootPools = {} -- marker key -> { dot, text, lastSeen }

local LOOT_CATEGORY = {
    bags = { stateKey = "lootShowBags", color = COLOR_LOOT_BAG },
    cargo = { stateKey = "lootShowCargo", color = COLOR_LOOT_CARGO },
    containers = { stateKey = "lootShowContainers", color = COLOR_LOOT_CONTAINER },
    street = { stateKey = "lootShowStreet", color = COLOR_LOOT_SHOP },
    showcases = { stateKey = "lootShowShowcases", color = COLOR_LOOT_SHOP },
    objectives = { stateKey = "lootShowObjectives", color = COLOR_LOOT_OBJECTIVE },
    doors = { stateKey = "lootShowDoors", color = COLOR_LOOT_DOOR },
}

-- Tool prompts that live at the same position as the container they operate on
-- (Mini Drill on a Safe, Glass Cutter on a Display, Jammer on a Security System).
local ACCESSORY_OBJECTS = {
    ["Mini Drill"] = true,
    ["Glass Cutter"] = true,
    ["Jammer"] = true,
}

local DIRECT_OBJECTIVES = {
    ["Secured Computer"] = true,
    ["ATM"] = true,
    ["Cash Pile"] = true,
}

local ACTION_RANK = {
    ["Get Salary"] = 1,
    ["Take Cash"] = 2,
    ["Take"] = 3,
    ["Search"] = 4,
    ["Put"] = 5,
    ["Talk"] = 6,
    ["Open"] = 7,
    ["Refill Ammo"] = 8,
    ["Take Cargo"] = 9,
    ["Confiscate Cargo"] = 10,
    ["Unlock"] = 11,
    ["Hack"] = 12,
    ["Withdraw Cash"] = 13,
    ["Lockpick Quietly"] = 14,
    ["Break"] = 15,
    ["Confiscate"] = 16,
    ["Place Mini Drill"] = 17,
    ["Place Cargo"] = 18,
    ["Breach Console"] = 19,
    ["Repair"] = 20,
    ["Disable"] = 21,
    ["Enable"] = 22,
    ["Steal"] = 23,
    ["Close"] = 30,
}

local function trimText(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local text = raw:match("^%s*(.-)%s*$")
    if text == "" then
        return nil
    end
    return text
end

local function validToken(text)
    return text ~= nil and text ~= "" and text ~= "-" and text ~= "Empty"
end

local function cleanActionName(raw)
    local text = trimText(raw)
    if not text then
        return nil
    end
    local stripped = text:gsub("%s*%(%d+%)%s*$", "")
    local cleaned = trimText(stripped)
    return cleaned or text
end

-- Which role a prompt belongs to. UseNeedRole is explicit; RobRunCop is the
-- cop-only player attribute seen on Confiscate/Enable/Repair prompts, and
-- RobRunCanTakeLoot is the loot-carrying side of Search prompts. Unknown
-- attributes stay unrestricted so the marker still shows for everyone.
local function promptRole(needRole, playerAttr)
    local need = trimText(needRole)
    if need == "Cop" or need == "Robber" then
        return need
    end
    local attr = trimText(playerAttr)
    if attr == "RobRunCop" then
        return "Cop"
    end
    if attr == "RobRunCanTakeLoot" then
        return "Robber"
    end
    return nil
end

local function promptInfo(inst)
    if not inst:IsA("BasePart") then
        return nil
    end
    local action = trimText(inst:GetAttribute("UseAction"))
    local object = trimText(inst:GetAttribute("UseObject"))
    if not action and not object then
        return nil
    end
    return {
        inst = inst,
        pos = inst.Position,
        action = action,
        actionDisplay = cleanActionName(action),
        object = object,
        role = promptRole(inst:GetAttribute("UseNeedRole"), inst:GetAttribute("UsePlayerAttr")),
        locked = inst:GetAttribute("UseLocked") == true,
        rarity = trimText(inst:GetAttribute("UseRarity")),
    }
end

local function actionAllowed(info, localRole)
    if not info.actionDisplay then
        return false
    end
    if info.role ~= nil and localRole ~= nil and info.role ~= localRole then
        return false
    end
    return true
end

local function addAction(list, seen, info, localRole)
    if not actionAllowed(info, localRole) then
        return
    end
    local name = info.actionDisplay
    if seen[name] then
        return
    end
    seen[name] = true
    list[#list + 1] = name
end

local function finishActions(list)
    table.sort(list, function(a, b)
        local ra = ACTION_RANK[a] or 50
        local rb = ACTION_RANK[b] or 50
        if ra ~= rb then
            return ra < rb
        end
        return a < b
    end)
    while #list > LOOT_MAX_ACTIONS do
        list[#list] = nil
    end
    return list
end

local function posKey(prefix, pos)
    return string.format("%s:%.2f:%.2f:%.2f", prefix, pos.X, pos.Y, pos.Z)
end

local function findCluster(clusters, pos, maxDist)
    local best, bestDist = nil, maxDist
    for _, cl in ipairs(clusters) do
        local d = (cl.pos - pos).Magnitude
        if d <= bestDist then
            best, bestDist = cl, d
        end
    end
    return best
end

local function firstBasePart(root)
    if root:IsA("BasePart") then
        return root
    end
    if root:IsA("Model") then
        return root:FindFirstChildWhichIsA("BasePart", true)
    end
    return nil
end

local function addMarker(out, key, category, position, name, status, actions)
    local cfg = LOOT_CATEGORY[category]
    if not cfg or not name or name == "" then
        return
    end
    out[#out + 1] = {
        key = key,
        category = category,
        color = cfg.color,
        position = position,
        name = name,
        status = status,
        actions = actions or {},
    }
end

local function collectBagMarkers(out, localRole)
    local entries = {}
    local bagsFolder = workspace:FindFirstChild("RobRunLootBags")
    if bagsFolder then
        for _, model in ipairs(bagsFolder:GetChildren()) do
            local part = firstBasePart(model)
            if part then
                entries[#entries + 1] = {
                    pos = part.Position,
                    owner = trimText(model:GetAttribute("Owner")),
                    actions = {},
                    seen = {},
                }
            end
        end
    end
    local promptsFolder = workspace:FindFirstChild("RobRunLootPrompts")
    if promptsFolder then
        for _, inst in ipairs(promptsFolder:GetChildren()) do
            local info = promptInfo(inst)
            if info and info.object == "Bag" then
                local entry = findCluster(entries, info.pos, 2.5)
                if not entry then
                    entry = { pos = info.pos, owner = nil, actions = {}, seen = {} }
                    entries[#entries + 1] = entry
                end
                addAction(entry.actions, entry.seen, info, localRole)
            end
        end
    end
    for _, entry in ipairs(entries) do
        addMarker(out, posKey("bag", entry.pos), "bags", entry.pos, "Loot Bag",
            entry.owner, finishActions(entry.actions))
    end
end

local function collectCargoMarkers(out, localRole)
    local folder = workspace:FindFirstChild("RobRunCargo")
    if not folder then
        return
    end
    local clusters = {}
    local children = folder:GetChildren()
    -- Physical Cargo_* MeshParts first, so markers stay anchored to the item
    -- itself; CargoTake / CargoSeize prompt parts are ~1.3 studs away.
    for _, c in ipairs(children) do
        if c:IsA("BasePart") and c.Name:match("^Cargo_%d+$") then
            clusters[#clusters + 1] = {
                pos = c.Position,
                itemName = nil,
                rarity = nil,
                actions = {},
                seen = {},
            }
        end
    end
    for _, c in ipairs(children) do
        if c:IsA("BasePart") then
            local info = promptInfo(c)
            if info and info.object ~= "Smuggler's Van"
                and (info.action == "Take Cargo" or info.action == "Confiscate Cargo")
            then
                local cl = findCluster(clusters, info.pos, 2.0)
                if not cl then
                    cl = { pos = info.pos, itemName = nil, rarity = nil, actions = {}, seen = {} }
                    clusters[#clusters + 1] = cl
                end
                if info.action == "Take Cargo" then
                    if validToken(info.object) then
                        cl.itemName = info.object
                    end
                    if info.rarity then
                        cl.rarity = info.rarity
                    end
                end
                addAction(cl.actions, cl.seen, info, localRole)
            end
        end
    end
    for _, cl in ipairs(clusters) do
        addMarker(out, posKey("cargo", cl.pos), "cargo", cl.pos,
            cl.itemName or "Cargo", cl.rarity, finishActions(cl.actions))
    end
end

local function collectContainerMarkers(out, localRole)
    local wl = workspace:FindFirstChild("RobRunWorldLoot")
    local folder = wl and wl:FindFirstChild("Containers")
    if not folder then
        return
    end
    -- Same-position prompts (Safe + Mini Drill, Alarm + repair, Display +
    -- exhibit item) share one physical container; cluster by position (all
    -- observed groups have zero spread and sit > 1 stud apart).
    local clusters = {}
    for _, c in ipairs(folder:GetChildren()) do
        local info = promptInfo(c)
        if info and validToken(info.action) and info.actionDisplay then
            local cl = findCluster(clusters, info.pos, 0.75)
            if not cl then
                cl = { pos = info.pos, infos = {} }
                clusters[#clusters + 1] = cl
            end
            cl.infos[#cl.infos + 1] = {
                info = info,
                object = if validToken(info.object) then info.object else "Container",
            }
        end
    end
    for _, cl in ipairs(clusters) do
        local primarySeen, primary = {}, {}
        local accessorySeen, accessory = {}, {}
        for _, entry in ipairs(cl.infos) do
            local obj = entry.object
            local seen, list = primarySeen, primary
            if ACCESSORY_OBJECTS[obj] then
                seen, list = accessorySeen, accessory
            end
            if not seen[obj] then
                seen[obj] = true
                list[#list + 1] = obj
            end
        end
        local objects = if #primary > 0 then primary else accessory
        table.sort(objects)
        local primarySet = {}
        for _, obj in ipairs(objects) do
            primarySet[obj] = true
        end
        local actions, actionSeen = {}, {}
        for _, entry in ipairs(cl.infos) do
            if primarySet[entry.object] then
                addAction(actions, actionSeen, entry.info, localRole)
            end
        end
        addMarker(out, posKey("wl", cl.pos), "containers", cl.pos,
            table.concat(objects, " / "), nil, finishActions(actions))
    end
end

local function collectZoneMarkers(out, localRole)
    local play = workspace:FindFirstChild("RobRunPlay")
    if not play then
        return
    end
    for _, zone in ipairs(play:GetChildren()) do
        local loot = zone:FindFirstChild("Loot")
        if loot then
            for _, c in ipairs(loot:GetChildren()) do
                if c:IsA("BasePart") then
                    local a = c:GetAttributes()
                    local action = trimText(a.UseAction)
                    local object = trimText(a.UseObject)
                    if action and action ~= "Empty" and action ~= "-" and object ~= "Trash" then
                        local name = if validToken(object) then object else "Loot"
                        addMarker(out, c, "street", c.Position, name,
                            if a.UseLocked == true then "Locked" else nil, {})
                    end
                end
            end
        end
        local showcase = zone:FindFirstChild("Showcase")
        if showcase then
            for _, c in ipairs(showcase:GetChildren()) do
                if c:IsA("BasePart") then
                    local a = c:GetAttributes()
                    local action = trimText(a.UseAction)
                    local object = trimText(a.UseObject)
                    if action == "Steal" and validToken(object) then
                        addMarker(out, c, "showcases", c.Position, object,
                            if a.UseLocked == true then "Locked" else nil, {})
                    end
                end
            end
        end
        for _, c in ipairs(zone:GetChildren()) do
            if c:IsA("BasePart") then
                local info = promptInfo(c)
                if info and info.object and DIRECT_OBJECTIVES[info.object] and validToken(info.action) then
                    local actions, seen = {}, {}
                    addAction(actions, seen, info, localRole)
                    addMarker(out, c, "objectives", c.Position, info.object, nil, finishActions(actions))
                end
            elseif c.Name:sub(1, 4) == "Npc_" or c.Name:find("Fence", 1, true) then
                for _, d in ipairs(c:GetDescendants()) do
                    if d:IsA("BasePart") then
                        local info = promptInfo(d)
                        if info and info.object == "Fence" and validToken(info.action) then
                            local actions, seen = {}, {}
                            addAction(actions, seen, info, localRole)
                            addMarker(out, d, "objectives", d.Position, "Fence", nil, finishActions(actions))
                        end
                    end
                end
            end
        end
    end
end

local function collectDoorMarkers(out, localRole)
    local wl = workspace:FindFirstChild("RobRunWorldLoot")
    local folder = wl and wl:FindFirstChild("Doors")
    if not folder then
        return
    end
    local clusters = {}
    for _, c in ipairs(folder:GetChildren()) do
        local info = promptInfo(c)
        if info and validToken(info.action)
            and info.action ~= "Open" and info.action ~= "Close"
        then
            local cl = findCluster(clusters, info.pos, 0.75)
            if not cl then
                cl = { pos = info.pos, infos = {} }
                clusters[#clusters + 1] = cl
            end
            cl.infos[#cl.infos + 1] = info
        end
    end
    for _, cl in ipairs(clusters) do
        local actions, seen = {}, {}
        for _, info in ipairs(cl.infos) do
            addAction(actions, seen, info, localRole)
        end
        addMarker(out, posKey("door", cl.pos), "doors", cl.pos,
            "Locked Door", nil, finishActions(actions))
    end
end

local function collectObjectiveMarkers(out, localRole)
    local refill = workspace:FindFirstChild("RobRunRefill")
    if refill then
        for _, c in ipairs(refill:GetChildren()) do
            local info = promptInfo(c)
            if info and validToken(info.object) and validToken(info.action) then
                local actions, seen = {}, {}
                addAction(actions, seen, info, localRole)
                addMarker(out, info.inst, "objectives", info.pos, info.object, nil, finishActions(actions))
            end
        end
    end

    -- Confiscated Goods (Get Salary / Put) share a desk; bags are handled above.
    local lootPrompts = workspace:FindFirstChild("RobRunLootPrompts")
    if lootPrompts then
        local clusters = {}
        for _, c in ipairs(lootPrompts:GetChildren()) do
            local info = promptInfo(c)
            if info and info.object and info.object ~= "Bag"
                and validToken(info.action) and validToken(info.object)
            then
                local cl = findCluster(clusters, info.pos, 0.75)
                if not cl then
                    cl = { pos = info.pos, object = info.object, actions = {}, seen = {} }
                    clusters[#clusters + 1] = cl
                end
                addAction(cl.actions, cl.seen, info, localRole)
            end
        end
        for _, cl in ipairs(clusters) do
            addMarker(out, posKey("lootprompt", cl.pos), "objectives", cl.pos,
                cl.object, nil, finishActions(cl.actions))
        end
    end

    local fenceCash = workspace:FindFirstChild("RobRunFenceCash")
    if fenceCash then
        for _, c in ipairs(fenceCash:GetChildren()) do
            local part = firstBasePart(c)
            if part then
                addMarker(out, c, "objectives", part.Position, "Fence Cash Pile", nil, {})
            end
        end
    end

    local cargo = workspace:FindFirstChild("RobRunCargo")
    if cargo then
        local clusters = {}
        for _, c in ipairs(cargo:GetChildren()) do
            if c:IsA("BasePart") then
                local info = promptInfo(c)
                if info and info.object == "Smuggler's Van" and validToken(info.action) then
                    local cl = findCluster(clusters, info.pos, 0.75)
                    if not cl then
                        cl = { pos = info.pos, actions = {}, seen = {} }
                        clusters[#clusters + 1] = cl
                    end
                    addAction(cl.actions, cl.seen, info, localRole)
                end
            end
        end
        for _, cl in ipairs(clusters) do
            addMarker(out, posKey("van", cl.pos), "objectives", cl.pos,
                "Smuggler's Van", nil, finishActions(cl.actions))
        end
    end
end

local function scanLootWorld(now)
    local started = os.clock()
    local localRole = LocalPlayer:GetAttribute("RobRunRole")
    local markers = {}
    collectBagMarkers(markers, localRole)
    collectCargoMarkers(markers, localRole)
    collectContainerMarkers(markers, localRole)
    collectZoneMarkers(markers, localRole)
    collectDoorMarkers(markers, localRole)
    collectObjectiveMarkers(markers, localRole)
    lootMarkers = markers
    lootScan.role = localRole
    lootScan.lastScan = now
    lootScan.lastScanMs = (os.clock() - started) * 1000
    lootScan.lastCount = #markers
    lootScan.scans += 1
    lootScan.nextScan = now + LOOT_SCAN_INTERVAL
end

local function createLootPool()
    local dot = newSquare()
    dot.Filled = true
    dot.Transparency = 1
    dot.Thickness = 1
    local text = newText(12)
    return { dot = dot, text = text, lastSeen = 0 }
end

local function hideLootPool(entry)
    entry.dot.Visible = false
    entry.text.Visible = false
end

local function removeLootPool(entry)
    pcall(function() entry.dot:Remove() end)
    pcall(function() entry.text:Remove() end)
end

local function clearAllLootEsp()
    for key, entry in pairs(lootPools) do
        removeLootPool(entry)
        lootPools[key] = nil
    end
end

local function hideAllLootPools()
    for _, entry in pairs(lootPools) do
        hideLootPool(entry)
    end
end

local function lootPoolCount()
    local count = 0
    for _ in pairs(lootPools) do
        count += 1
    end
    return count
end

local function markerLabel(marker, distance)
    local parts = { marker.name }
    if marker.status then
        parts[#parts + 1] = marker.status
    end
    if state.lootShowActions and marker.actions and #marker.actions > 0 then
        parts[#parts + 1] = table.concat(marker.actions, ", ")
    end
    if state.lootShowDistance then
        parts[#parts + 1] = string.format("%d studs", math.floor(distance + 0.5))
    end
    return table.concat(parts, " · ")
end

local function drawLootMarkers(cam, now)
    if not canDraw then
        return
    end
    if not state.lootEnabled then
        clearAllLootEsp()
        return
    end
    local role = LocalPlayer:GetAttribute("RobRunRole")
    if now >= lootScan.nextScan or role ~= lootScan.role then
        local ok, err = pcall(scanLootWorld, now)
        if ok then
            lootScan.error = nil
        else
            lootScan.error = tostring(err)
            lootScan.nextScan = now + 2
        end
    end
    if #lootMarkers == 0 then
        clearAllLootEsp()
        return
    end

    local camPos = cam.CFrame.Position
    local vp = cam.ViewportSize
    local maxDistance = math.max(tonumber(state.lootDistance) or 160, 1)
    local maxDistanceSq = maxDistance * maxDistance
    local candidates = {}
    for _, marker in ipairs(lootMarkers) do
        local cfg = LOOT_CATEGORY[marker.category]
        if cfg and state[cfg.stateKey] then
            local dx = marker.position.X - camPos.X
            local dy = marker.position.Y - camPos.Y
            local dz = marker.position.Z - camPos.Z
            local distSq = dx * dx + dy * dy + dz * dz
            if distSq <= maxDistanceSq then
                local sp, onScreen = cam:WorldToViewportPoint(marker.position)
                if onScreen and sp.Z > LOOT_MIN_Z and finite(sp.X) and finite(sp.Y) then
                    candidates[#candidates + 1] = {
                        marker = marker,
                        x = sp.X,
                        y = sp.Y,
                        dist = math.sqrt(distSq),
                    }
                end
            end
        end
    end
    if #candidates > 1 and #candidates > LOOT_MAX_DRAWN then
        table.sort(candidates, function(a, b)
            return a.dist < b.dist
        end)
    end
    local drawnCount = math.min(#candidates, LOOT_MAX_DRAWN)

    local seen = {}
    for i = 1, drawnCount do
        local cand = candidates[i]
        local marker = cand.marker
        local entry = lootPools[marker.key]
        if not entry then
            entry = createLootPool()
            lootPools[marker.key] = entry
        end
        seen[marker.key] = true
        entry.lastSeen = now
        local color = marker.color
        local dot = entry.dot
        dot.Position = Vector2.new(cand.x - 3, cand.y - 3)
        dot.Size = Vector2.new(6, 6)
        dot.Color = color
        dot.Transparency = 1
        dot.Visible = true
        local text = entry.text
        local textY = cand.y - 18
        if textY < 8 then
            textY = cand.y + 8
        end
        text.Text = markerLabel(marker, cand.dist)
        text.Position = Vector2.new(cand.x, textY)
        text.Color = color
        text.Size = 12
        text.Visible = true
    end

    local stale = nil
    for key, entry in pairs(lootPools) do
        if not seen[key] then
            if now - (entry.lastSeen or 0) > LOOT_FADE then
                stale = stale or {}
                stale[#stale + 1] = key
            else
                hideLootPool(entry)
            end
        end
    end
    if stale then
        for _, key in ipairs(stale) do
            removeLootPool(lootPools[key])
            lootPools[key] = nil
        end
    end
end

-- Mouse calibration ------------------------------------------------------------
-- The camera follows real mouse deltas; the degrees turned per pixel depend on
-- the user's Roblox mouse sensitivity, the current look mode and the game's
-- ADS multiplier, so they are not hardcoded as truth:
--   * FALLBACK below is the one clean hip-fire probe from this build
--     (mousemoverel(80, 0) turned the camera 1.11 deg -> -0.01386 deg/px yaw;
--     the pitch probe was noisier -> -0.01050 deg/px, same session, sens 1.0).
--   * The ADS fallback is twice the hip value (the camera-input module applies
--     the ADS multiplier that way); it has NOT been probed live yet.
--   * A self-calibration nudges the mouse right/back and down/back once per
--     input mode (hip / ADS) while the user is idle, waits for the camera to
--     settle, checks the reverse nudge returns it, and only then locks the
--     measured values in ("calibrated"). It runs at most once per mode and
--     only while the mouse is locked and still; the fallback is used until
--     then so the aim never waits on it.
--   * A passive estimator was tried during testing and removed: sampling
--     GetMouseDelta() once per frame against the camera's rotation gave
--     slopes ~2.8x too steep (sampling misalignment with the camera step),
--     which made the pull just slower. The controlled nudge is the source
--     of truth.
local FALLBACK_SLOPES = {
    hip = { yaw = -0.01386, pitch = -0.01050 },
    ads = { yaw = -0.02772, pitch = -0.02100 },
}

local function freshSlope(mode)
    local base = FALLBACK_SLOPES[mode]
    return { yaw = base.yaw, pitch = base.pitch, source = "fallback", samples = 0 }
end

local calibration = {
    slopes = { hip = freshSlope("hip"), ads = freshSlope("ads") },
    calibrated = { hip = false, ads = false },
    active = false,
    fails = 0,
    error = nil,
    nextAttempt = 0,
    mode = nil,
}

local function cameraAngles()
    local lv = workspace.CurrentCamera.CFrame.LookVector
    return math.deg(math.atan2(-lv.X, -lv.Z)), math.deg(math.asin(math.clamp(lv.Y, -1, 1)))
end

local function wrapDeg(a)
    return (a + 180) % 360 - 180
end

-- isrbxactive() is exposed by Real; fall back to true when absent.
local function activeWindow()
    if type(isrbxactive) == "function" then
        local ok, res = pcall(isrbxactive)
        if ok then
            return res == true
        end
    end
    return true
end

local function waitCameraStable(settle, timeout)
    local y, p = cameraAngles()
    local since = os.clock()
    local deadline = since + timeout
    while os.clock() < deadline do
        RunService.RenderStepped:Wait()
        if not state.running then
            return y, p, false
        end
        local ny, np = cameraAngles()
        if math.abs(wrapDeg(ny - y)) > 0.002 or math.abs(np - p) > 0.002 then
            y, p = ny, np
            since = os.clock()
        elseif os.clock() - since >= settle then
            return y, p, true
        end
    end
    return y, p, false
end

local function mouseLocked()
    return UserInputService.MouseBehavior == Enum.MouseBehavior.LockCenter and activeWindow()
end

-- The camera's deg/px differs between hip fire and ADS, so a calibration only
-- counts for the input mode it was measured in.
local function currentMode()
    return if LocalPlayer:GetAttribute("RobRunAiming") == true then "ads" else "hip"
end

-- Runs in its own thread. Returns (true, message) on success.
local function calibrateOnce(mode)
    if not mouseLocked() then
        return false, "mouse not locked"
    end
    if currentMode() ~= mode then
        return false, "input mode changed"
    end
    local nudge = if mode == "ads" then CAL_ADS_NUDGE else CAL_HIP_NUDGE

    -- Let the camera settle first (ADS zooms/lerps into place for a moment).
    local y0, p0, stable = waitCameraStable(CAL_SETTLE, CAL_TIMEOUT)
    if not stable then
        return false, "camera did not settle"
    end
    if not state.running then
        return false, "stopped"
    end
    if not mouseLocked() then
        return false, "mouse unlocked during calibration"
    end
    if currentMode() ~= mode then
        return false, "input mode changed during calibration"
    end

    -- Yaw nudge: mouse right, settle, mouse back, settle.
    mousemoverel(nudge, 0)
    local y1, _, stableY1 = waitCameraStable(CAL_SETTLE, CAL_TIMEOUT)
    if not stableY1 then
        return false, "no yaw response"
    end
    if state.running and mouseLocked() then
        mousemoverel(-nudge, 0)
    end
    local y2, p2, stableY2 = waitCameraStable(CAL_SETTLE, CAL_TIMEOUT)
    if not stableY2 then
        return false, "yaw nudge did not settle back"
    end
    if not state.running then
        return false, "stopped"
    end
    if not mouseLocked() then
        return false, "mouse unlocked during calibration"
    end
    if currentMode() ~= mode then
        return false, "input mode changed during calibration"
    end

    -- Pitch nudge: mouse down, settle, mouse back, settle.
    mousemoverel(0, nudge)
    local _, p4, stableP4 = waitCameraStable(CAL_SETTLE, CAL_TIMEOUT)
    if not stableP4 then
        return false, "no pitch response"
    end
    if state.running and mouseLocked() then
        mousemoverel(0, -nudge)
    end
    local _, p5, stableP5 = waitCameraStable(CAL_SETTLE, CAL_TIMEOUT)
    if not stableP5 then
        return false, "pitch nudge did not settle back"
    end
    if not state.running then
        return false, "stopped"
    end
    if currentMode() ~= mode then
        return false, "input mode changed during calibration"
    end

    local dyaw = wrapDeg(y1 - y0)
    local dpitch = p4 - p2
    local yawSlope = dyaw / nudge
    local pitchSlope = dpitch / nudge
    if math.abs(yawSlope) < 1e-4 or math.abs(yawSlope) > 0.6 then
        return false, string.format("yaw slope out of range (%.5f deg/px)", yawSlope)
    end
    if math.abs(pitchSlope) < 1e-4 or math.abs(pitchSlope) > 0.6 then
        return false, string.format("pitch slope out of range (%.5f deg/px)", pitchSlope)
    end
    -- Reverse nudge must bring the camera back; a large leftover means
    -- something besides our nudge was moving the camera.
    local yawResidual = wrapDeg(y2 - y0)
    local pitchResidual = p5 - p2
    if math.abs(yawResidual) > math.abs(dyaw) * 0.35 + 0.05 then
        return false, string.format("yaw nudge did not return (residual %.3f deg)", yawResidual)
    end
    if math.abs(pitchResidual) > math.abs(dpitch) * 0.35 + 0.05 then
        return false, string.format("pitch nudge did not return (residual %.3f deg)", pitchResidual)
    end

    calibration.slopes[mode] = {
        yaw = yawSlope,
        pitch = pitchSlope,
        source = "calibrated",
        samples = 0,
    }
    calibration.calibrated[mode] = true
    return true, string.format("%s yaw=%.5f pitch=%.5f deg/px", mode, yawSlope, pitchSlope)
end

local function requestCalibration(mode)
    if calibration.active then
        return
    end
    calibration.active = true
    calibration.mode = mode
    task.spawn(function()
        local ok, success, message = pcall(calibrateOnce, mode)
        calibration.active = false
        if ok and success then
            calibration.fails = 0
            calibration.error = nil
            calibration.nextAttempt = os.clock() + 0.3
        else
            calibration.fails += 1
            calibration.error = tostring(if ok then message else success)
            -- Back off while the camera isn't responding (menu open, alt-tabbed,
            -- knocked out, cutscene); retries stay automatic but get rarer.
            calibration.nextAttempt = os.clock() + math.min(1.0 + calibration.fails * 0.5, 6.0)
        end
    end)
end

local function resetCalibration()
    calibration.slopes = { hip = freshSlope("hip"), ads = freshSlope("ads") }
    calibration.calibrated = { hip = false, ads = false }
    calibration.fails = 0
    calibration.error = nil
    calibration.nextAttempt = 0
end

-- Idle detection for the nudge calibration: track user mouse motion only while
-- the mouse is locked, so opening the map or sitting in a menu never triggers
-- a calibration nudge.
local lastMouseActivity = 0

local function trackMouseActivity(now, locked)
    if not locked then
        return
    end
    local delta = UserInputService:GetMouseDelta()
    if math.abs(delta.X) >= 0.5 or math.abs(delta.Y) >= 0.5 then
        lastMouseActivity = now
    end
end

-- Aim ---------------------------------------------------------------------------
local aimLockId = nil
local aimAccumX, aimAccumY = 0, 0

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = true

local function aimPointVisible(origin, aimPoint, targetChar, localChar)
    rayParams.FilterDescendantsInstances = { targetChar, localChar }
    local result = workspace:Raycast(origin, aimPoint - origin, rayParams)
    return result == nil
end

local function keyIsDown(name)
    if type(name) ~= "string" or name == "" then
        return false
    end
    if name == "MouseLeft" then
        return UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton1)
    elseif name == "MouseRight" then
        return UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)
    elseif name:sub(1, 5) == "Mouse" then
        return false
    end
    local ok, keyCode = pcall(function()
        return Enum.KeyCode[name]
    end)
    return ok and keyCode ~= nil and UserInputService:IsKeyDown(keyCode)
end

local function updateFovCircle(cam)
    if not canDraw or not fovCircle then
        return
    end
    local show = state.running and state.aimEnabled and mouseLocked()
    if not show then
        if fovCircle.Visible then
            fovCircle.Visible = false
        end
        return
    end
    local vp = cam.ViewportSize
    fovCircle.Position = Vector2.new(vp.X * 0.5, vp.Y * 0.5)
    fovCircle.Radius = state.fovRadius
    fovCircle.Visible = true
end

local function updateAim(cam, targets, localChar, dt, now)
    local locked = UserInputService.MouseBehavior == Enum.MouseBehavior.LockCenter
    local ads = LocalPlayer:GetAttribute("RobRunAiming") == true
    local mode = if ads then "ads" else "hip"

    -- Measure the current mode's deg/px once while the mouse is locked and
    -- still (and the player is not firing); never block the aim on it, the
    -- fallback slope is already active.
    local idle = now - lastMouseActivity > 0.35
        and not UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton1)
        and not UserInputService:GetFocusedTextBox()
        and not calibration.active
    if state.aimEnabled and locked and idle and (now - lastMouseActivity > 0.35)
        and not calibration.calibrated[mode] and now >= calibration.nextAttempt then
        requestCalibration(mode)
    end

    local want = state.aimEnabled and locked and activeWindow() and state.running
        and (keyIsDown(state.aimKey) or (state.assistOnAds and ads))
    if not want then
        aimLockId = nil
        aimAccumX, aimAccumY = 0, 0
        state.aimTarget = nil
        state.lastTargetSpeed = 0
        state.lastLead = 0
        state.lastTrueErrYaw = 0
        state.lastTrueErrPitch = 0
        return
    end
    if calibration.active then
        return
    end
    local slope = calibration.slopes[mode]
    if not slope then
        return
    end

    local vp = cam.ViewportSize
    local center = Vector2.new(vp.X * 0.5, vp.Y * 0.5)

    -- Keep the locked target while it is still valid and inside the circle;
    -- otherwise pick the closest allowed target to the crosshair.
    local target = nil
    if aimLockId then
        for _, t in ipairs(targets) do
            if t.userId == aimLockId then
                if aimAllowed(t) and t.distance <= state.maxDist and t.aimOnScreen
                    and (t.aimScreen - center).Magnitude <= state.fovRadius then
                    target = t
                end
                break
            end
        end
        if not target then
            aimLockId = nil
        end
    end
    if not target then
        local best = math.huge
        for _, t in ipairs(targets) do
            if t.aimOnScreen and t.distance <= state.maxDist and aimAllowed(t) then
                local d = (t.aimScreen - center).Magnitude
                if d <= state.fovRadius and d < best then
                    if (not state.onlyVisible)
                        or aimPointVisible(cam.CFrame.Position, t.aimWorld, t.char, localChar) then
                        best = d
                        target = t
                    end
                end
            end
        end
        if target then
            aimLockId = target.userId
            aimAccumX, aimAccumY = 0, 0
        end
    end
    state.aimTarget = if target then target.name else nil
    if not target then
        state.lastTargetSpeed = 0
        state.lastLead = 0
        state.lastTrueErrYaw = 0
        state.lastTrueErrPitch = 0
        return
    end

    -- Angular error between the camera look vector and the lead-adjusted aim
    -- point (what the pull drives to zero), plus true error to the target's
    -- current hit point for diagnostics.
    state.lastTargetSpeed = target.speed or 0
    state.lastLead = target.lead or 0
    local camCF = cam.CFrame
    local toTarget = target.aimPoint - camCF.Position
    if toTarget.Magnitude < 1 then
        return
    end
    local unit = toTarget.Unit
    local x = unit:Dot(camCF.RightVector)
    local y = unit:Dot(camCF.UpVector)
    local z = unit:Dot(camCF.LookVector)
    if z <= 0.05 then
        return
    end
    local yawErr = math.deg(math.atan2(x, z))
    local pitchErr = math.deg(math.atan2(y, z))
    local trueVec = target.aimWorld - camCF.Position
    local trueUnit = trueVec.Unit
    local trueX = trueUnit:Dot(camCF.RightVector)
    local trueY = trueUnit:Dot(camCF.UpVector)
    local trueZ = trueUnit:Dot(camCF.LookVector)
    if trueZ > 0.05 then
        state.lastTrueErrYaw = math.deg(math.atan2(trueX, trueZ))
        state.lastTrueErrPitch = math.deg(math.atan2(trueY, trueZ))
    else
        state.lastTrueErrYaw = 0
        state.lastTrueErrPitch = 0
    end
    state.lastAimErrYaw = yawErr
    state.lastAimErrPitch = pitchErr
    if math.abs(yawErr) < AIM_DEADZONE_DEG then
        yawErr = 0
    end
    if math.abs(pitchErr) < AIM_DEADZONE_DEG then
        pitchErr = 0
    end
    if yawErr == 0 and pitchErr == 0 then
        aimAccumX, aimAccumY = 0, 0
        return
    end

    -- Proportional pull with a per-frame cap. Moving the mouse right lowers the
    -- yaw angle (measured slope is negative), so to turn toward a positive yaw
    -- error the mouse delta is (-yawErr) / slope.yaw. The measured pitch slope
    -- is also negative (mouse down lowers the look vector), and a target above
    -- the crosshair gives a positive pitch error, so the delta is
    -- pitchErr / slope.pitch with the same sign convention.
    local gain = math.clamp(dt * 60, 0.25, 2.5) / math.clamp(tonumber(state.smoothness) or 4, 2, 12)
    local dx = (-yawErr / slope.yaw) * gain
    local dy = (pitchErr / slope.pitch) * gain
    dx = math.clamp(dx, -AIM_MAX_STEP_PX, AIM_MAX_STEP_PX)
    dy = math.clamp(dy, -AIM_MAX_STEP_PX, AIM_MAX_STEP_PX)

    -- Whole pixels only; carry the fractional part to the next frame so tiny
    -- corrections near the target still converge.
    aimAccumX += dx
    aimAccumY += dy
    local stepX = math.floor(aimAccumX + 0.5)
    local stepY = math.floor(aimAccumY + 0.5)
    if stepX ~= 0 or stepY ~= 0 then
        aimAccumX -= stepX
        aimAccumY -= stepY
        mousemoverel(stepX, stepY)
    end
end

-- Runtime hooks: infinite range, wallbang, car speed ----------------------------
-- Every module table below is looked up on ReplicatedFirst.RobRunShared (v1777
-- layout). Patches are plain table assignments on the module tables the game
-- requires, saved before changing and restored in uninstallRuntimeHooks().
local runtimeHooks = {
    installed = false,
    errors = {},
    wrappers = {},
    carStepCalls = 0,
    carSpecSwaps = 0,
    carBase = setmetatable({}, { __mode = "k" }),
}

local function installRuntimeHooks()
    if runtimeHooks.installed then
        return
    end
    table.clear(runtimeHooks.errors)
    local shared = game:GetService("ReplicatedFirst"):FindFirstChild("RobRunShared")
    if not shared then
        runtimeHooks.errors[#runtimeHooks.errors + 1] = "RobRunShared not found"
        return
    end
    local function req(name)
        local inst = shared:FindFirstChild(name)
        if not inst then
            error("missing " .. name, 0)
        end
        return require(inst)
    end

    -- Range / wallbang: RobRunBushes.cast and RobRunBodyShots.cast
    local okBushes, Bushes = pcall(req, "RobRunBushes")
    if okBushes and type(Bushes.cast) == "function" then
        local origCast = Bushes.cast
        local function hookedBushCast(origin, direction, raycastParams)
            if state.running and state.wallbang then
                return nil
            end
            if state.running and state.infiniteRange and typeof(direction) == "Vector3" then
                local mag = direction.Magnitude
                if mag > 0 and mag < INFINITE_RANGE_STUDS then
                    direction = direction * (INFINITE_RANGE_STUDS / mag)
                end
            end
            return origCast(origin, direction, raycastParams)
        end
        Bushes.cast = hookedBushCast
        runtimeHooks.Bushes = Bushes
        runtimeHooks.origBushCast = origCast
        runtimeHooks.wrappers.bushCast = hookedBushCast
    else
        runtimeHooks.errors[#runtimeHooks.errors + 1] = "RobRunBushes unavailable"
    end

    local okBody, BodyShots = pcall(req, "RobRunBodyShots")
    if okBody and type(BodyShots.cast) == "function" then
        local origCast = BodyShots.cast
        local function hookedBodyCast(characters, origin, direction, maxDistance)
            if state.running and state.infiniteRange and type(maxDistance) == "number"
                and maxDistance < INFINITE_RANGE_STUDS then
                maxDistance = INFINITE_RANGE_STUDS
            end
            return origCast(characters, origin, direction, maxDistance)
        end
        BodyShots.cast = hookedBodyCast
        runtimeHooks.BodyShots = BodyShots
        runtimeHooks.origBodyCast = origCast
        runtimeHooks.wrappers.bodyCast = hookedBodyCast
    else
        runtimeHooks.errors[#runtimeHooks.errors + 1] = "RobRunBodyShots unavailable"
    end

    -- Car speed: scale a private clone of the spec right before the step reads it.
    local okPhys, CarPhysics = pcall(req, "RobRunCarPhysics")
    if okPhys and type(CarPhysics.step) == "function" and type(CarPhysics.state) == "function" then
        local origStep = CarPhysics.step
        local origState = CarPhysics.state
        local function hookedStep(instance, flipTAmount, controls)
            runtimeHooks.carStepCalls = runtimeHooks.carStepCalls + 1
            local okSt, st = pcall(origState, instance)
            if okSt and type(st) == "table" and type(st.spec) == "table" then
                local entry = runtimeHooks.carBase[instance]
                local cur = st.spec
                if not entry or (cur ~= entry.base and cur ~= entry.scaled) then
                    entry = { base = cur, scaled = nil, mult = nil }
                    runtimeHooks.carBase[instance] = entry
                end
                local mult = 1
                if state.running and state.carSpeedEnabled then
                    local raw = tonumber(state.carSpeedMultiplier) or 1
                    if raw == raw and raw ~= math.huge and raw > -math.huge then
                        mult = math.clamp(raw, 1, CAR_SPEED_MAX_MULT)
                    end
                end
                if mult <= 1.0001 then
                    if st.spec ~= entry.base then
                        st.spec = entry.base
                        runtimeHooks.carSpecSwaps = runtimeHooks.carSpecSwaps + 1
                    end
                else
                    if not entry.scaled or entry.mult ~= mult then
                        local base = entry.base
                        local scaled = table.clone(base)
                        scaled.maxFwd = base.maxFwd * mult
                        scaled.maxBack = base.maxBack * mult
                        scaled.drive = base.drive * mult
                        entry.scaled = scaled
                        entry.mult = mult
                        runtimeHooks.carSpecSwaps = runtimeHooks.carSpecSwaps + 1
                    end
                    if st.spec ~= entry.scaled then
                        st.spec = entry.scaled
                        runtimeHooks.carSpecSwaps = runtimeHooks.carSpecSwaps + 1
                    end
                end
            end
            return origStep(instance, flipTAmount, controls)
        end
        CarPhysics.step = hookedStep
        runtimeHooks.CarPhysics = CarPhysics
        runtimeHooks.origCarStep = origStep
        runtimeHooks.origCarState = origState
        runtimeHooks.wrappers.carStep = hookedStep
    else
        runtimeHooks.errors[#runtimeHooks.errors + 1] = "RobRunCarPhysics unavailable"
    end

    runtimeHooks.installed = true
end

local function uninstallRuntimeHooks()
    -- Put the base car spec back on any car whose state we swapped.
    if runtimeHooks.CarPhysics and runtimeHooks.origCarState then
        for car, entry in pairs(runtimeHooks.carBase) do
            local okSt, st = pcall(runtimeHooks.origCarState, car)
            if okSt and type(st) == "table" and entry.scaled and st.spec == entry.scaled then
                st.spec = entry.base
            end
        end
    end
    table.clear(runtimeHooks.carBase)
    local function unpatch(mod, key, wrapped, original)
        if mod and wrapped and original and mod[key] == wrapped then
            pcall(function()
                mod[key] = original
            end)
        end
    end
    unpatch(runtimeHooks.Bushes, "cast", runtimeHooks.wrappers.bushCast, runtimeHooks.origBushCast)
    unpatch(runtimeHooks.BodyShots, "cast", runtimeHooks.wrappers.bodyCast, runtimeHooks.origBodyCast)
    unpatch(runtimeHooks.CarPhysics, "step", runtimeHooks.wrappers.carStep, runtimeHooks.origCarStep)
    runtimeHooks.installed = false
end

-- Patch only the modules an enabled extra needs; with every extra off (and
-- right after load) the game's module tables are left exactly as shipped.
local function hooksNeeded()
    return state.running and (
        state.infiniteRange
        or state.wallbang
        or state.carSpeedEnabled
    )
end

local function syncRuntimeHooks()
    if hooksNeeded() then
        installRuntimeHooks()
    elseif runtimeHooks.installed then
        uninstallRuntimeHooks()
    end
end

-- Frame loop ---------------------------------------------------------------------
local connections = {}
local function track(conn)
    connections[#connections + 1] = conn
    return conn
end

local function onRender(dt)
    if not state.running then
        return
    end
    local now = os.clock()
    local cam = workspace.CurrentCamera
    if not cam then
        return
    end
    local locked = UserInputService.MouseBehavior == Enum.MouseBehavior.LockCenter
    trackMouseActivity(now, locked)
    local lch = LocalPlayer.Character
    local lhum = lch and lch:FindFirstChildOfClass("Humanoid")
    local lroot = lch and lch:FindFirstChild("HumanoidRootPart")

    if not lch or not lhum or not lroot or lhum.Health <= 0 then
        for _, entry in pairs(espPools) do
            hidePool(entry)
        end
        hideAllLootPools()
        aimLockId = nil
        state.aimTarget = nil
        state.lastTargetSpeed = 0
        state.lastLead = 0
        state.lastTrueErrYaw = 0
        state.lastTrueErrPitch = 0
        updateFovCircle(cam)
        return
    end

    local targets = collectTargets(cam, LocalPlayer:GetAttribute("RobRunParty"), LocalPlayer:GetAttribute("RobRunRole"), now)

    -- ESP
    local seen = {}
    if state.espEnabled and canDraw then
        for _, t in ipairs(targets) do
            if t.distance <= state.espDistance and espAllowed(t) then
                seen[t.userId] = true
                drawTarget(cam, t, now)
            end
        end
    end
    local stale = nil
    for id, entry in pairs(espPools) do
        if not seen[id] then
            if now - (entry.lastSeen or 0) > ESP_FADE then
                stale = stale or {}
                stale[#stale + 1] = id
            else
                hidePool(entry)
            end
        end
    end
    if stale then
        for _, id in ipairs(stale) do
            removePool(espPools[id])
            espPools[id] = nil
        end
    end

    drawLootMarkers(cam, now)

    updateFovCircle(cam)
    updateAim(cam, targets, lch, dt, now)
end

if canDraw then
    fovCircle = Drawing.new("Circle")
    fovCircle.Visible = false
    fovCircle.Thickness = 1.5
    fovCircle.Transparency = 0.85
    fovCircle.Color = COLOR_FOV
    fovCircle.Filled = false
end

track(RunService.RenderStepped:Connect(function(dt)
    onRender(dt)
end))

-- API / cleanup --------------------------------------------------------------------
local Window = nil

local function stop()
    if not state.running then
        return
    end
    state.running = false
    uninstallRuntimeHooks()
    for _, conn in ipairs(connections) do
        pcall(function() conn:Disconnect() end)
    end
    connections = {}
    clearAllEsp()
    clearAllLootEsp()
    if fovCircle then
        pcall(function() fovCircle:Remove() end)
        fovCircle = nil
    end
    aimLockId = nil
    if Window then
        if genv.SrUI and genv.SrUI.Window == Window then
            genv.SrUI = nil
        end
        pcall(function() Window:Destroy() end)
        Window = nil
    end
    if genv.SR_ESP and genv.SR_ESP.Stop == stop then
        genv.SR_ESP = nil
    end
end

local api = {
    Stop = stop,
    State = state,
    Calibration = calibration,
    Recalibrate = resetCalibration,
    Hooks = runtimeHooks,
    SyncHooks = syncRuntimeHooks,
    MenuVisible = function(v)
        if not Window then
            return false
        end
        if v == nil then
            Window:Toggle()
        elseif v then
            Window:Open()
        else
            Window:Close()
        end
        return true
    end,
    Debug = function()
        local yawSlope, pitchSlope, source, samples = "?", "?", "?", 0
        local s = calibration.slopes[if LocalPlayer:GetAttribute("RobRunAiming") == true then "ads" else "hip"]
        if s then
            yawSlope = string.format("%.5f", s.yaw)
            pitchSlope = string.format("%.5f", s.pitch)
            source = tostring(s.source)
            samples = s.samples or 0
        end
        return string.format(
            "running=%s aim=%s esp=%s target=%s err=%.2f/%.2f true=%.2f/%.2f speed=%.1f lead=%.3f yawSlope=%s pitchSlope=%s src=%s n=%d cal=%s fails=%d errCal=%s",
            tostring(state.running), tostring(state.aimEnabled), tostring(state.espEnabled),
            tostring(state.aimTarget), state.lastAimErrYaw, state.lastAimErrPitch,
            state.lastTrueErrYaw, state.lastTrueErrPitch, state.lastTargetSpeed, state.lastLead,
            yawSlope, pitchSlope, source, samples,
            tostring(calibration.active), calibration.fails, tostring(calibration.error)
        )
    end,
    Boxes = function()
        local out = {}
        for id, entry in pairs(espPools) do
            if entry.rect then
                out[#out + 1] = string.format("%d:(%.0f,%.0f %.0fx%.0f)", id,
                    entry.rect.left, entry.rect.top,
                    entry.rect.right - entry.rect.left, entry.rect.bottom - entry.rect.top)
            end
        end
        table.sort(out)
        return table.concat(out, " ")
    end,
    Loot = function()
        local counts = {}
        for _, marker in ipairs(lootMarkers) do
            counts[marker.category] = (counts[marker.category] or 0) + 1
        end
        local keys = {}
        for k, v in pairs(counts) do
            keys[#keys + 1] = k .. "=" .. v
        end
        table.sort(keys)
        return {
            enabled = state.lootEnabled,
            markers = lootMarkers,
            count = #lootMarkers,
            drawn = lootPoolCount(),
            categories = counts,
            summary = table.concat(keys, " "),
            role = lootScan.role,
            scans = lootScan.scans,
            lastCount = lootScan.lastCount,
            lastScanMs = lootScan.lastScanMs,
            nextScan = lootScan.nextScan,
            error = lootScan.error,
        }
    end,
    RescanLoot = function()
        lootScan.nextScan = 0
        lootScan.role = nil
    end,
    LootLabels = function()
        local out = {}
        for _, marker in ipairs(lootMarkers) do
            out[#out + 1] = string.format("%s | %s | %s | %s", marker.category, marker.name,
                marker.status or "", table.concat(marker.actions or {}, ", "))
        end
        return out
    end,
}
genv.SR_ESP = api
print("[larp.cc] Steal And Run loaded on place " .. tostring(game.PlaceId) .. " v" .. tostring(game.PlaceVersion)
    .. " extras=off hooks=lazy (installed on first extra toggle)")

-- Menu (WindUI, same Midnight Purple theme as the other larp.cc menus) -------------
local WINDUI_URL = "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"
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
        PanelBackgroundTransparency = 1,
        SliderIcon = Color3.fromHex("#C4B5FD"),
        Primary = Color3.fromHex("#A855F7"),
        LabelBackground = Color3.fromHex("#090711"),
        LabelBackgroundTransparency = 0.25,
        ElementBackground = Color3.fromHex("#191526"),
        ElementBackgroundTransparency = 0,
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
    -- Custom top-left logo: the same larp.cc logo PNG the Realistic Basketball
    -- menu uses, read from Real's workspace (the folder isfile/getcustomasset
    -- see). A Roblox asset ID can be set instead via LOGO_ASSET_ID, and if no
    -- file or asset exists the default lucide icon stays.
    local LOGO_ASSET_ID = nil -- e.g. "rbxassetid://1234567890"
    local LOGO_CANDIDATES = {
        "larp.cc/assets/logo.png",
        "larp.cc/logo.png",
        "larp_logo.png",
    }

    Window = WindUI:CreateWindow({
        Title = "larp.cc",
        Author = "Steal And Run | v" .. tostring(game.PlaceVersion),
        Icon = "crosshair",
        Folder = "larp.cc",
        Size = UDim2.fromOffset(WINDOW_W, 520),
        MinSize = Vector2.new(480, 360),
        SideBarWidth = SIDEBAR_W,
        Theme = "MidnightPurple",
        Resizable = false,
        ToggleKeybind = Enum.KeyCode.RightShift,
        ToggleKey = Enum.KeyCode.RightShift,
        IgnoreAlerts = true,
        User = { Enabled = false },
    })
    if type(Window.SetToggleKey) == "function" then
        pcall(function()
            Window:SetToggleKey(Enum.KeyCode.RightShift)
        end)
    else
        Window.ToggleKey = Enum.KeyCode.RightShift
    end

    local mainFrame = Window.UIElements.Main
    local topbar = Window.UIElements and mainFrame and mainFrame.Main and mainFrame.Main.Topbar
    local titleLabel = topbar and topbar.Left and topbar.Left.Title and topbar.Left.Title:FindFirstChild("Title")
    if titleLabel and titleLabel:IsA("TextLabel") then
        titleLabel.RichText = true
        titleLabel.Text = '<font color="#FFFFFF">larp</font><font color="#A855F7">.cc</font>'
    end

    -- Custom top-left logo: swaps WindUI's topbar icon for the larp.cc PNG.
    -- The file is looked up again while the menu is open, so dropping or
    -- replacing the PNG in Real's workspace shows up without a reload.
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
        if appliedLogoStamp == logoStamp and iconFrame:FindFirstChild("larp.cc.Logo") then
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
        print("[larp.cc] custom topbar logo loaded (" .. logoSource .. ")")
        return true
    end

    if not applyLogo() then
        -- WindUI creates the topbar icon frame in a task.spawn; retry once.
        task.defer(function()
            pcall(applyLogo)
        end)
    end

    task.spawn(function()
        while state.running and Window do
            pcall(applyLogo)
            task.wait(2)
        end
    end)

    -- Sidebar panel: #100D1C card with a #292238 hairline border (same chrome
    -- as the other larp.cc menus).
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

    local AimTab = Window:Tab({ Title = "Aimbot", Icon = "crosshair" })
    local EspTab = Window:Tab({ Title = "ESP", Icon = "eye" })
    local LootTab = Window:Tab({ Title = "Loot", Icon = "search" })
    local ExtrasTab = Window:Tab({ Title = "Extras", Icon = "zap" })

    -- Aimbot tab ----------------------------------------------------------------
    AimTab:Paragraph({
        Title = "Legit soft aim",
        Desc = "Pulls the real mouse toward the target with mousemoverel. Hold the aim key (right mouse, which is also the game's ADS). Movement prediction leads fast targets by their tracked velocity. Each mode (hip / ADS) calibrates itself once with two tiny mouse nudges; wait a moment on first use. Run Recalibrate after changing Roblox mouse sensitivity or camera settings.",
    })

    AimTab:Toggle({
        Title = "Enable soft aim",
        Desc = "Master switch for the aim assist and the FOV circle",
        Icon = "crosshair",
        Value = state.aimEnabled,
        Callback = function(enabled)
            state.aimEnabled = enabled
            if not enabled then
                aimLockId = nil
            end
        end,
    })

    AimTab:Keybind({
        Title = "Aim key (hold)",
        Desc = "Default MouseRight = the game's right-click ADS. Pick MouseLeft for hip aim without ADS.",
        Value = state.aimKey,
        Callback = function(key)
            state.aimKey = key
        end,
    })

    AimTab:Toggle({
        Title = "Assist while ADS",
        Desc = "Also assist whenever the game's own aiming state (RobRunAiming) is active",
        Icon = "zap",
        Value = state.assistOnAds,
        Callback = function(v)
            state.assistOnAds = v
        end,
    })

    AimTab:Slider({
        Title = "FOV radius",
        Desc = "Pixels around the crosshair where targets are picked",
        Value = { Min = 20, Max = 300, Default = state.fovRadius },
        Step = 5,
        Callback = function(v)
            state.fovRadius = v
        end,
    })

    AimTab:Slider({
        Title = "Smoothing",
        Desc = "Higher = slower, more human pull (2 fast .. 12 slow)",
        Value = { Min = 2, Max = 12, Default = state.smoothness },
        Step = 1,
        Callback = function(v)
            state.smoothness = v
        end,
    })

    AimTab:Slider({
        Title = "Max aim distance",
        Desc = "Studs; farther targets are ignored by the aim assist",
        Value = { Min = 30, Max = 400, Default = state.maxDist },
        Step = 10,
        Callback = function(v)
            state.maxDist = v
        end,
    })

    AimTab:Toggle({
        Title = "Prefer head",
        Desc = "Aim at the head hit sphere instead of the body capsule centre",
        Value = state.preferHead,
        Callback = function(v)
            state.preferHead = v
        end,
    })

    AimTab:Toggle({
        Title = "Movement prediction",
        Desc = "Tracks target velocity and leads the aim point, so fast players and cars don't outrun the soft-aim pull",
        Value = state.prediction,
        Callback = function(v)
            state.prediction = v
        end,
    })

    AimTab:Slider({
        Title = "Prediction lead",
        Desc = "Extra lead on top of the automatic pull-lag compensation. 0.02 cancels about one frame of input latency; raise it slightly for high ping, lower it to 0 if shots land ahead of fast targets",
        Value = { Min = 0, Max = 0.3, Default = state.predictionLead },
        Step = 0.01,
        Callback = function(v)
            state.predictionLead = v
        end,
    })

    AimTab:Toggle({
        Title = "Only when visible",
        Desc = "Skip targets whose aim point is behind geometry (camera raycast, checked when picking)",
        Value = state.onlyVisible,
        Callback = function(v)
            state.onlyVisible = v
        end,
    })

    AimTab:Toggle({
        Title = "Ignore teammates",
        Desc = "Skip players sharing your RobRunParty",
        Value = state.aimIgnoreTeammates,
        Callback = function(v)
            state.aimIgnoreTeammates = v
        end,
    })

    AimTab:Toggle({
        Title = "Ignore surrendered",
        Desc = "Skip players with RobRunSurrender set",
        Value = state.aimIgnoreSurrendered,
        Callback = function(v)
            state.aimIgnoreSurrendered = v
        end,
    })

    AimTab:Toggle({
        Title = "Only hostile roles",
        Desc = "Only aim at opposite RobRunRole pairs (Cop vs Robber); off = anyone not filtered above",
        Value = state.hostileOnly,
        Callback = function(v)
            state.hostileOnly = v
        end,
    })

    AimTab:Button({
        Title = "Recalibrate mouse",
        Desc = "Run after changing Roblox mouse sensitivity or camera/ADS settings",
        Icon = "hand",
        Callback = function()
            resetCalibration()
            if WindUI and WindUI.Notify then
                WindUI:Notify({
                    Title = "larp.cc",
                    Content = "Mouse calibration cleared; the next locked frame measures it again",
                    Icon = "circle-check",
                    Duration = 3,
                })
            end
        end,
    })

    -- ESP tab --------------------------------------------------------------------
    EspTab:Paragraph({
        Title = "ESP colours",
        Desc = "Red = hostile role, green = teammate / party, lavender = neutral. The health bar sits on the left edge of the box. Boxes and skeleton follow the game's RobRunBody bone rig (the joints its own hit detection uses), so stretched R15 parts cannot blow them up.",
    })

    EspTab:Toggle({
        Title = "Enable ESP",
        Desc = "Box, skeleton, name, distance and health",
        Icon = "eye",
        Value = state.espEnabled,
        Callback = function(enabled)
            state.espEnabled = enabled
        end,
    })

    EspTab:Slider({
        Title = "ESP distance",
        Desc = "Studs; farther players are not drawn",
        Value = { Min = 50, Max = 800, Default = state.espDistance },
        Step = 25,
        Callback = function(v)
            state.espDistance = v
        end,
    })

    EspTab:Toggle({
        Title = "Box",
        Value = state.showBox,
        Callback = function(v)
            state.showBox = v
        end,
    })

    EspTab:Toggle({
        Title = "Skeleton",
        Value = state.showSkeleton,
        Callback = function(v)
            state.showSkeleton = v
        end,
    })

    EspTab:Toggle({
        Title = "Name",
        Value = state.showName,
        Callback = function(v)
            state.showName = v
        end,
    })

    EspTab:Toggle({
        Title = "Distance",
        Value = state.showDistance,
        Callback = function(v)
            state.showDistance = v
        end,
    })

    EspTab:Toggle({
        Title = "Health bar",
        Value = state.showHealth,
        Callback = function(v)
            state.showHealth = v
        end,
    })

    EspTab:Toggle({
        Title = "Show teammates",
        Desc = "Draw party members too (green)",
        Value = state.showTeammates,
        Callback = function(v)
            state.showTeammates = v
        end,
    })

    EspTab:Toggle({
        Title = "Show surrendered",
        Value = state.showSurrendered,
        Callback = function(v)
            state.showSurrendered = v
        end,
    })

    -- Loot tab ------------------------------------------------------------------
    LootTab:Paragraph({
        Title = "Loot & objective ESP",
        Desc = "World markers built from the game's interactable prompt attributes (UseAction / UseObject / UseNeedRole). Same-spot prompts (Safe + Mini Drill, Alarm + repair) merge into one marker, only actions for your current RobRunRole are listed, and only the loot folders are rescanned every 0.7 s.",
    })

    LootTab:Toggle({
        Title = "Enable loot ESP",
        Desc = "Master switch for all world markers below",
        Icon = "search",
        Value = state.lootEnabled,
        Callback = function(enabled)
            state.lootEnabled = enabled
            if not enabled then
                clearAllLootEsp()
            else
                lootScan.nextScan = 0
                lootScan.role = nil
            end
        end,
    })

    LootTab:Slider({
        Title = "Loot distance",
        Desc = "Studs; farther markers are not drawn. The nearest 120 on-screen markers are drawn when the list is dense",
        Value = { Min = 40, Max = 400, Default = state.lootDistance },
        Step = 10,
        Callback = function(v)
            state.lootDistance = v
        end,
    })

    LootTab:Toggle({
        Title = "Loot bags",
        Desc = "Dropped bags (RobRunLootBags) with owner name and Search / Confiscate prompts",
        Value = state.lootShowBags,
        Callback = function(v)
            state.lootShowBags = v
        end,
    })

    LootTab:Toggle({
        Title = "Dropped cargo",
        Desc = "Cargo_* items with their Take Cargo / Confiscate Cargo prompts, item name and rarity",
        Value = state.lootShowCargo,
        Callback = function(v)
            state.lootShowCargo = v
        end,
    })

    LootTab:Toggle({
        Title = "Safes & containers",
        Desc = "World loot containers: safes, cashboxes, cabinets, alarms, terminals, displays and exhibits",
        Value = state.lootShowContainers,
        Callback = function(v)
            state.lootShowContainers = v
        end,
    })

    LootTab:Toggle({
        Title = "Street loot",
        Desc = "Stealable items in the zone Loot folders; locked ones are marked Locked",
        Value = state.lootShowStreet,
        Callback = function(v)
            state.lootShowStreet = v
        end,
    })

    LootTab:Toggle({
        Title = "Showcase loot",
        Desc = "Shop showcase items (weapons, jewelry and valuables) with locked state",
        Value = state.lootShowShowcases,
        Callback = function(v)
            state.lootShowShowcases = v
        end,
    })

    LootTab:Toggle({
        Title = "Objectives",
        Desc = "Fence, Smuggler's Van, Armory refill, salary / Confiscated Goods desk, fence cash piles, ATM, Secured Computer and dropped cash",
        Value = state.lootShowObjectives,
        Callback = function(v)
            state.lootShowObjectives = v
        end,
    })

    LootTab:Toggle({
        Title = "Locked doors",
        Desc = "Doors with Break / Unlock / Lockpick prompts (about 28 around the city). Off by default to keep the view clean",
        Value = state.lootShowDoors,
        Callback = function(v)
            state.lootShowDoors = v
        end,
    })

    LootTab:Toggle({
        Title = "Show actions",
        Desc = "Append the role-filtered prompt actions (Search, Take Cargo, ...) to each label",
        Value = state.lootShowActions,
        Callback = function(v)
            state.lootShowActions = v
        end,
    })

    LootTab:Toggle({
        Title = "Show loot distance",
        Desc = "Append rounded distance in studs to each label",
        Value = state.lootShowDistance,
        Callback = function(v)
            state.lootShowDistance = v
        end,
    })

    LootTab:Button({
        Title = "Rescan loot now",
        Desc = "Force a folder rescan on the next frame (also happens automatically every 0.7 s)",
        Icon = "search",
        Callback = function()
            lootScan.nextScan = 0
            lootScan.role = nil
            if WindUI and WindUI.Notify then
                WindUI:Notify({
                    Title = "larp.cc",
                    Content = "Loot folders will be rescanned on the next frame",
                    Icon = "circle-check",
                    Duration = 3,
                })
            end
        end,
    })

    -- Extras tab ----------------------------------------------------------------
    ExtrasTab:Paragraph({
        Title = "Combat & vehicle extras",
        Desc = "Off by default. Infinite range and wallbang change the client's shot casts (the server still receives the same Fire payload shape; server-side validation is unknown). Car speed scales the local physics spec of the car you are driving, so how far the speed replicates to other players is not verified.",
    })

    ExtrasTab:Toggle({
        Title = "Infinite shooting range",
        Desc = "Extends the client's bullet casts (RobRunBushes.cast and RobRunBodyShots.cast) to 4000 studs",
        Value = state.infiniteRange,
        Callback = function(v)
            state.infiniteRange = v
            syncRuntimeHooks()
        end,
    })

    ExtrasTab:Toggle({
        Title = "Shoot through walls (wallbang)",
        Desc = "Skips world-geometry blocking in RobRunBushes.cast so shots pass through walls and props (body hit capsules still work as normal)",
        Value = state.wallbang,
        Callback = function(v)
            state.wallbang = v
            syncRuntimeHooks()
        end,
    })

    ExtrasTab:Toggle({
        Title = "Car speed modifier",
        Desc = "Scales max forward/reverse speed and drive force of the car you are in",
        Icon = "zap",
        Value = state.carSpeedEnabled,
        Callback = function(v)
            state.carSpeedEnabled = v
            syncRuntimeHooks()
        end,
    })

    ExtrasTab:Slider({
        Title = "Car speed multiplier",
        Desc = "1x = stock. Applied to maxFwd, maxBack and drive on the car's local physics spec",
        Value = { Min = 1, Max = CAR_SPEED_MAX_MULT, Default = state.carSpeedMultiplier },
        Step = 0.1,
        Callback = function(v)
            state.carSpeedMultiplier = v
        end,
    })

    ExtrasTab:Paragraph({
        Title = "Menu show / hide",
        Desc = "Press RightShift to hide or show this menu. The menu also stays reachable from its open button / the RightShift key.",
    })

    ExtrasTab:Button({
        Title = "Hide menu now",
        Desc = "Press RightShift or click the open button to bring it back",
        Callback = function()
            if Window then
                Window:Close()
            end
        end,
    })

    -- Sidebar layout pass: WindUI sizes the tab list against the raw sidebar
    -- width even though the scroller is padded on both sides; recompute the
    -- sidebar width and lay the tab pills out inside the card.
    local TOPBAR_H = (Window.Topbar and Window.Topbar.Height) or 52
    local SIDEBAR_MIN, SIDEBAR_MAX = 164, 220
    local SIDEBAR_INSET_X = 14
    local SIDEBAR_PAD_TOP = 18
    local SIDEBAR_PAD_BOTTOM = 14
    local TAB_GAP = 8

    local sidebar = Window.UIElements.SideBar
    local sidebarContainer = Window.UIElements.SideBarContainer
    local mainBar = Window.UIElements.MainBar
    local tabList = sidebar and sidebar:FindFirstChild("Frame")

    local function layoutSidebar()
        if not (Window and mainFrame and mainFrame.Parent ~= nil
            and sidebar and sidebarContainer and mainBar and tabList) then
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
        for _, tab in ipairs({ AimTab, EspTab, LootTab, ExtrasTab }) do
            local pill = tab and tab.UIElements and tab.UIElements.Main
            if pill then
                pill.Size = UDim2.new(1, 0, 0, 0)
            end
        end
    end
    layoutSidebar()
    track(mainFrame:GetPropertyChangedSignal("Size"):Connect(function()
        if not state.running then
            return
        end
        layoutSidebar()
    end))

    -- WindUI restores the window position saved in the shared larp.cc config
    -- folder, and that saved spot can be off the bottom-right of this game's
    -- viewport. Clamp the window into the visible viewport every time its
    -- position or size changes (covers the deferred config restore, dragging
    -- past an edge and viewport resizes) instead of only a few timers.
    local clampingWindow = false
    local function clampWindowOnScreen()
        if clampingWindow or not (Window and mainFrame and mainFrame.Parent ~= nil) then
            return
        end
        local size = mainFrame.AbsoluteSize
        if size.X <= 0 or size.Y <= 0 then
            return
        end
        local cam = workspace.CurrentCamera
        local vp = if cam then cam.ViewportSize else Vector2.new(1920, 1080)
        local pos = mainFrame.AbsolutePosition
        local nx = math.clamp(pos.X, 0, math.max(0, vp.X - size.X))
        local ny = math.clamp(pos.Y, 0, math.max(0, vp.Y - size.Y))
        if math.abs(nx - pos.X) > 0.5 or math.abs(ny - pos.Y) > 0.5 then
            -- Shift by the pixel delta, keeping the scale part untouched:
            -- WindUI parents the frame under a Folder, so recomputing the
            -- absolute offset from AnchorPoint alone loses the GUI inset.
            local rel = mainFrame.Position
            local dx = nx - pos.X
            local dy = ny - pos.Y
            clampingWindow = true
            mainFrame.Position = UDim2.new(
                rel.X.Scale, math.floor(rel.X.Offset + dx + 0.5),
                rel.Y.Scale, math.floor(rel.Y.Offset + dy + 0.5)
            )
            task.defer(function()
                clampingWindow = false
            end)
        end
    end
    track(mainFrame:GetPropertyChangedSignal("Position"):Connect(clampWindowOnScreen))
    track(mainFrame:GetPropertyChangedSignal("AbsoluteSize"):Connect(clampWindowOnScreen))
    track(mainFrame.AncestryChanged:Connect(clampWindowOnScreen))
    for _, delay in ipairs({ 0.3, 1.0, 2.0, 3.5 }) do
        task.delay(delay, function()
            if state.running and Window then
                pcall(clampWindowOnScreen)
            end
        end)
    end

    Window:SelectTab(1)

    genv.SrUI = {
        Window = Window,
        AimTab = AimTab,
        EspTab = EspTab,
        LootTab = LootTab,
        ExtrasTab = ExtrasTab,
    }
    state.menuKey = Enum.KeyCode.RightShift.Name
end)

if not okUI then
    warn("[larp.cc] Steal And Run UI error (engine still active): " .. tostring(uiError))
end
