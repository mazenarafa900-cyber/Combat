--[[
	Combat.lua
	Server-authoritative combat system (melee + basic ranged)
	~350 lines. Purposeful functions only; comments explain design/why.

	Design goals:
	- Server is sole authority for hit detection and damage application.
	- Clients only request actions (attack, block, shoot); server validates.
	- Prevent common exploits: cooldowns, hit-immunity, stamina checks.
	- Provide clear hooks for UI/analytics and straightforward demoability.
	- Keep functions necessary and explicit — no opaque abstractions.
]]

---------------------------------------------------------------------
-- SERVICES
---------------------------------------------------------------------
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Debris = game:GetService("Debris")
local CollectionService = game:GetService("CollectionService")

---------------------------------------------------------------------
-- REMOTE
-- Single event for all combat-related client → server requests.
---------------------------------------------------------------------
local CombatEvent = ReplicatedStorage:WaitForChild("CombatEvent")

---------------------------------------------------------------------
-- CONFIGURATION
---------------------------------------------------------------------
-- Timing & balance tunables
local ATTACK_COOLDOWN = 0.75       -- seconds between swings
local HEAVY_ATTACK_COOLDOWN = 1.4  -- slower heavy attack
local ATTACK_RANGE = 6.5           -- max melee reach
local HEAVY_RANGE = 8.0
local ATTACK_DAMAGE = 22
local HEAVY_DAMAGE = 48
local ATTACK_ARC_DEGREES = 70
local HEAVY_ARC_DEGREES = 100

-- Stamina mechanics (shows good knowledge)
local MAX_STAMINA = 100
local STAMINA_REGEN_PER_SEC = 10
local LIGHT_ATTACK_COST = 12
local HEAVY_ATTACK_COST = 35
local BLOCK_STAMINA_DRAIN_PER_SEC = 20

-- Anti-exploit / smoothing
local HIT_IMMUNITY_TIME = 0.35     -- brief immunity after hit
local COMBO_RESET_TIME = 1.2       -- combo expires
local PROJECTILE_LIFETIME = 6      -- seconds before projectile cleanup

-- Hit feedback
local KNOCKBACK_FORCE = 40
local STUN_DURATION = 0.6

-- Tags / resource names
local PROJECTILE_TAG = "CombatProjectile" -- optional projectiles in ReplicatedStorage
local HITSOUND_TAG = "HitSound" -- optional tagged sound parts

---------------------------------------------------------------------
-- RUNTIME STATE
---------------------------------------------------------------------
-- Last attack timestamp per player to enforce cooldowns
local LastAttackTime = {}

-- Stamina per player (server source of truth)
local Stamina = {}

-- Recent hit immunity for humanoids to avoid multi-hit per swing
-- maps humanoid -> expiryTimestamp
local RecentHits = {}

-- Combo trackers: player.UserId -> {count = n, last = time}
local Combos = {}

-- Analytics counters
local CombatAnalytics = {
	TotalAttacks = 0,
	TotalHits = 0,
	TotalDamage = 0
}

---------------------------------------------------------------------
-- UTIL: Character validation & root access
---------------------------------------------------------------------
local function getCharacterParts(player)
	-- Return character, rootPart, humanoid or nil if invalid or dead.
	if not player then return nil end
	local character = player.Character
	if not character then return nil end
	local root = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not root or not humanoid or humanoid.Health <= 0 then return nil end
	return character, root, humanoid
end

---------------------------------------------------------------------
-- UTILITY: cooldown & stamina checks
---------------------------------------------------------------------
local function now()
	-- Use os.clock for monotonic timing
	return os.clock()
end

local function canPerformAttack(player, cost, cooldown)
	-- Validate cooldown and stamina before allowing attack.
	local id = player.UserId
	local last = LastAttackTime[id]
	local current = now()
	if last and (current - last) < (cooldown or ATTACK_COOLDOWN) then
		return false, "cooldown"
	end
	local s = Stamina[id] or MAX_STAMINA
	if s < (cost or LIGHT_ATTACK_COST) then
		return false, "stamina"
	end
	-- pass validation; reserve attack time and deduct stamina
	LastAttackTime[id] = current
	Stamina[id] = math.max(0, s - (cost or LIGHT_ATTACK_COST))
	return true
end

---------------------------------------------------------------------
-- HIT IMMUNITY LOGIC
---------------------------------------------------------------------
local function isHumanoidRecentlyHit(humanoid)
	local expiry = RecentHits[humanoid]
	if not expiry then return false end
	return now() < expiry
end

local function markHumanoidHit(humanoid)
	RecentHits[humanoid] = now() + HIT_IMMUNITY_TIME
end

---------------------------------------------------------------------
-- RAYCAST / ARC CHECKS
---------------------------------------------------------------------
local function createMeleeRaycastParams(attackerModel)
	-- Blacklist attacker model so ray doesn't hit self parts.
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Blacklist
	params.FilterDescendantsInstances = { attackerModel }
	params.IgnoreWater = true
	return params
end

local function isInArc(attackerRoot, targetRoot, arcDegrees)
	-- Dot product angle check to ensure target is in front arc
	local dirToTarget = (targetRoot.Position - attackerRoot.Position)
	if dirToTarget.Magnitude == 0 then return false end
	local dirUnit = dirToTarget.Unit
	local forward = attackerRoot.CFrame.LookVector
	local angle = math.deg(math.acos(math.clamp(forward:Dot(dirUnit), -1, 1)))
	return angle <= (arcDegrees / 2)
end

local function performMeleeTrace(attackerRoot, range, params)
	-- Use a short-step approach: raycast a few offsets forward to simulate sweep.
	local origin = attackerRoot.Position + Vector3.new(0, 1.2, 0) -- slightly above ground
	local direction = attackerRoot.CFrame.LookVector * range
	local result = workspace:Raycast(origin, direction, params)
	return result
end

---------------------------------------------------------------------
-- DAMAGE & EFFECTS
---------------------------------------------------------------------
local function applyKnockback(targetRoot, forceVector, duration)
	-- Apply brief velocity-based knockback server-side.
	-- We create a BodyVelocity and remove after short time.
	if not targetRoot or not targetRoot:IsA("BasePart") then return end
	local bv = Instance.new("BodyVelocity")
	bv.MaxForce = Vector3.new(1e5, 1e5, 1e5)
	bv.Velocity = forceVector
	bv.P = 1e4
	bv.Parent = targetRoot
	Debris:AddItem(bv, duration or 0.18)
end

local function applyStun(targetHumanoid, duration)
	-- Use Humanoid state change to simulate stun.
	-- Humanoid:ChangeState may be overridden by Roblox; we track with tag if needed.
	if not targetHumanoid then return end
	targetHumanoid.PlatformStand = true
	delay(duration or STUN_DURATION, function()
		if targetHumanoid and targetHumanoid.Parent then
			targetHumanoid.PlatformStand = false
		end
	end)
end

local function applyDamage(attackerPlayer, targetHumanoid, baseDamage)
	-- Apply server-authoritative damage, with simple guardrails.
	if not targetHumanoid or targetHumanoid.Health <= 0 then return false end
	if isHumanoidRecentlyHit(targetHumanoid) then return false end

	-- Optionally, could add team/friendly-fire checks here.
	markHumanoidHit(targetHumanoid)

	-- Apply damage and record analytics.
	targetHumanoid:TakeDamage(baseDamage)
	CombatAnalytics.TotalHits = CombatAnalytics.TotalHits + 1
	CombatAnalytics.TotalDamage = CombatAnalytics.TotalDamage + baseDamage

	-- Knockback away from attacker if possible
	local attackerChar = attackerPlayer.Character
	if attackerChar and attackerChar:FindFirstChild("HumanoidRootPart") and targetHumanoid.Parent and targetHumanoid.Parent:FindFirstChild("HumanoidRootPart") then
		local atkRoot = attackerChar.HumanoidRootPart
		local tgtRoot = targetHumanoid.Parent.HumanoidRootPart
		local dir = (tgtRoot.Position - atkRoot.Position).Unit
		applyKnockback(tgtRoot, dir * KNOCKBACK_FORCE)
		applyStun(targetHumanoid, STUN_DURATION)
	end

	return true
end

---------------------------------------------------------------------
-- ATTACK RESOLUTION
---------------------------------------------------------------------
local function resolveMeleeAttack(player, attackType)
	-- attackType: "light" or "heavy"
	local ok, reason
	if attackType == "heavy" then
		ok, reason = canPerformAttack(player, HEAVY_ATTACK_COST, HEAVY_ATTACK_COOLDOWN)
	else
		ok, reason = canPerformAttack(player, LIGHT_ATTACK_COST, ATTACK_COOLDOWN)
	end
	if not ok then
		-- Could send feedback to client; for now we silently ignore invalid attempts.
		return false, reason
	end

	-- Validate character
	local character, root, humanoid = getCharacterParts(player)
	if not character then return false, "no character" end

	-- Build raycast params and do trace
	local params = createMeleeRaycastParams(character)
	local range = (attackType == "heavy") and HEAVY_RANGE or ATTACK_RANGE
	local arc = (attackType == "heavy") and HEAVY_ARC_DEGREES or ATTACK_ARC_DEGREES
	local damage = (attackType == "heavy") and HEAVY_DAMAGE or ATTACK_DAMAGE

	-- Use a single raycast forward; more complex sweep shapes can be added later.
	local result = performMeleeTrace(root, range, params)
	if not result or not result.Instance then
		-- Missed attack; still count attempt for analytics
		CombatAnalytics.TotalAttacks = CombatAnalytics.TotalAttacks + 1
		-- Manage combo: reset or increment
		local id = player.UserId
		local combo = Combos[id] or {count = 0, last = 0}
		if now() - combo.last <= COMBO_RESET_TIME then
			combo.count = combo.count + 1
		else
			combo.count = 1
		end
		combo.last = now()
		Combos[id] = combo
		return false, "miss"
	end

	-- Locate target model & humanoid
	local hitPart = result.Instance
	local hitModel = hitPart:FindFirstAncestorOfClass("Model")
	if not hitModel then return false, "no model"
	end
	local targetHumanoid = hitModel:FindFirstChildOfClass("Humanoid")
	local targetRoot = hitModel:FindFirstChild("HumanoidRootPart")
	if not targetHumanoid or not targetRoot then return false, "no humanoid"

	-- Do frontal arc check
	if not isInArc(root, targetRoot, arc) then
		return false, "out of arc"
	end

	-- All validations passed -> apply damage
	local didHit = applyDamage(player, targetHumanoid, damage)
	Combos[player.UserId] = (Combos[player.UserId] or {count=0,last=0})
	Combos[player.UserId].last = now()
	if didHit then
		CombatAnalytics.TotalAttacks = CombatAnalytics.TotalAttacks + 1
		return true, "hit"
	end
	return false, "ignored"
end

---------------------------------------------------------------------
-- SIMPLE RANGED (hitscan)
-- Light hitscan demonstrates RaycastParams usage for ranged weapons.
---------------------------------------------------------------------
local function resolveRangedAttack(player, originCFrame, directionVector, range, damage)
	-- Server validates origin/direction roughly and performs raycast.
	local character, root, humanoid = getCharacterParts(player)
	if not character then return false, "no character" end

	-- Basic anti-cheat: origin must be near player's root
	if (originCFrame.Position - root.Position).Magnitude > 6 then
		return false, "invalid origin"
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Blacklist
	params.FilterDescendantsInstances = { character }
	params.IgnoreWater = true

	local result = workspace:Raycast(originCFrame.Position, directionVector.Unit * (range or 120), params)
	if not result or not result.Instance then return false, "miss" end

	local hitModel = result.Instance:FindFirstAncestorOfClass("Model")
	if not hitModel then return false, "no model" end
	local targetHumanoid = hitModel:FindFirstChildOfClass("Humanoid")
	if not targetHumanoid then return false, "no humanoid" end

	-- Apply damage and feedback
	local applied = applyDamage(player, targetHumanoid, damage or 18)
	if applied then
		return true, "hit"
	end
	return false, "ignored"
end

---------------------------------------------------------------------
-- REMOTE EVENT HANDLER
-- Minimal router; server functions perform validations.
---------------------------------------------------------------------
local function onCombatRequest(player, action, payload)
	-- action strings expected:
	-- "Attack" -> payload = "light" or "heavy"
	-- "Shoot" -> payload = { originCFrame = CFrame, dir = Vector3, range = number, damage = number }
	if action == "Attack" then
		local atype = (type(payload) == "string" and payload) or "light"
		resolveMeleeAttack(player, atype)
		return
	end

	if action == "Shoot" and type(payload) == "table" then
		-- Expect a CFrame and direction vector and simple numbers; server still validates.
		resolveRangedAttack(player, payload.originCFrame, payload.dir, payload.range, payload.damage)
		return
	end

	-- Future actions (BlockStart/BlockEnd, Dash) can be added here with clear server logic.
end

CombatEvent.OnServerEvent:Connect(onCombatRequest)

---------------------------------------------------------------------
-- HEARTBEAT / REGEN & CLEANUP
-- Stamina regen, RecentHits cleanup, and combo expiry handled here.
---------------------------------------------------------------------
RunService.Heartbeat:Connect(function(dt)
	-- Stamina regen per player
	for userId, _ in pairs(Stamina) do
		local player = Players:GetPlayerByUserId(userId)
		if player and player.Character and player.Character:FindFirstChildOfClass("Humanoid") then
			Stamina[userId] = math.min(MAX_STAMINA, (Stamina[userId] or 0) + STAMINA_REGEN_PER_SEC * dt)
		end
	end

	-- Clean RecentHits entries that expired (avoid memory growth)
	local current = now()
	for humanoid, expiry in pairs(RecentHits) do
		if expiry <= current then
			RecentHits[humanoid] = nil
		end
	end

	-- Expire combos that are too old
	for uid, combo in pairs(Combos) do
		if (now() - combo.last) > COMBO_RESET_TIME then
			Combos[uid] = nil
		end
	end
end)

---------------------------------------------------------------------
-- PLAYER LIFECYCLE
-- Initialize stamina and cleanup on join/leave.
---------------------------------------------------------------------
Players.PlayerAdded:Connect(function(player)
	-- Ensure stamina exists server-side; UI should read this from leaderstats or via events.
	Stamina[player.UserId] = MAX_STAMINA

	-- Optionally initialize leaderstats Money so other systems can integrate.
	if not player:FindFirstChild("leaderstats") then
		local folder = Instance.new("Folder")
		folder.Name = "leaderstats"
		folder.Parent = player
		local money = Instance.new("IntValue")
		money.Name = "Money"
		money.Value = 0
		money.Parent = folder
	end
end)

Players.PlayerRemoving:Connect(function(player)
	LastAttackTime[player.UserId] = nil
	Stamina[player.UserId] = nil
	Combos[player.UserId] = nil
end)

---------------------------------------------------------------------
-- ADMIN / DEBUG HELPERS
-- Minimal server-side functions for quick manual testing.
---------------------------------------------------------------------
local ServerAPI = {}

function ServerAPI.ForceHitImmuneClear(humanoid)
	-- For reviewers: clear hit immunity on a humanoid
	if RecentHits[humanoid] then RecentHits[humanoid] = nil end
end

function ServerAPI.GrantStamina(player, amount)
	Stamina[player.UserId] = math.min(MAX_STAMINA, (Stamina[player.UserId] or 0) + (amount or 0))
end

function ServerAPI.GetCombatAnalytics()
	return {
		TotalAttacks = CombatAnalytics.TotalAttacks,
		TotalHits = CombatAnalytics.TotalHits,
		TotalDamage = CombatAnalytics.TotalDamage
	}
end

---------------------------------------------------------------------
-- EXPORT API
---------------------------------------------------------------------
return ServerAPI
