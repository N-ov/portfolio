local MotionDecorator = {}

local PathfindingService = game:GetService("PathfindingService")
local RunService = game:GetService("RunService")
local flyingController = require(script:WaitForChild('FlyingController'))
local miscellaneous = require(script:WaitForChild('Miscellaneous'))
local replicatedStorage = game:GetService('ReplicatedStorage')
local utilities = replicatedStorage:WaitForChild('Utilities')
local mathHelper = require(utilities:WaitForChild('MathHelper'))

local AGENT_PATHFINDING_CONFIG = { AgentCanJump = true }
local STEP_UPDATE_TIME = 0.5

local ACTION_PRIORITY_LIST = {
	"Dying",
	"Attacking",
	"Panicking",
	"Wandering",
	"Idling",
}

local ACTION_BEHAVIOR_DEADLOCK = {
	Dying = true
}

local function isAgentNearbyTargetPoint(self, targetPosition, radius)
	local distance = (self.rootPart.Position - targetPosition).Magnitude
	return distance < (radius or 5)
end

local function waitForAgentToReachPoint(self, targetPosition, timeout)
	if not self.rootPart then
		return false
	end

	local speed = self.config.FlySpeed or self.config.RunSpeed or 10
	local distance = (self.rootPart.Position - targetPosition).Magnitude
	local maxTime = timeout or (distance / speed) + 0.5
	local startTime = tick()

	while tick() - startTime < maxTime do
		if isAgentNearbyTargetPoint(self, targetPosition) then
			return true
		end

		task.wait(.1)
	end

	return false
end

local function walkAgent(self, targetPosition)
	if not self.humanoid then return false end
	if not self.rootPart then return false end

	if self.config.Movement == "Fly" then
		flyingController.agentMovingStep(self, targetPosition)
	end

	if self.config.Movement == "Walk" then
		self.humanoid:MoveTo(targetPosition)
	end

	return waitForAgentToReachPoint(self, targetPosition)
end

function MotionDecorator.GeneratePathFromPosition(self, targetWorldPosition)
	if not self.rootPart then return nil end

	local path = PathfindingService:CreatePath(AGENT_PATHFINDING_CONFIG)
	path:ComputeAsync(self.rootPart.Position, targetWorldPosition)

	if path.Status ~= Enum.PathStatus.Success then return nil end
	return path
end

function MotionDecorator.GenerateStraightPositionLine(self, worldPosition)
	if self.config.Movement == 'Fly' then
		return flyingController.GenerateFlyingPathFromPosition(self, worldPosition)
	end

	return self:GeneratePathFromPosition(worldPosition)
end

function MotionDecorator.DecideMovingPath(self, callbackWeight)
	local cells = self:getPlayerIslandCells()
	if #cells == 0 then return {} end

	if self.config.Movement == 'Fly' then
		local oldCells = table.create(#cells)
		for i, cell in cells do
			oldCells[i] = cell
		end

		flyingController.expandFlyingCells(cells)

		local oldMap = {}

		for _, cell in oldCells do
			local pos = cell.worldPos
			oldMap[pos.X .. "|" .. pos.Y .. "|" .. pos.Z] = true
		end

		local newCells = {}

		for _, cell in cells do
			local pos = cell.worldPos
			local key = pos.X .. "|" .. pos.Y .. "|" .. pos.Z

			if not oldMap[key] then
				newCells[#newCells + 1] = cell
			end
		end

		cells = newCells
	end

	if not callbackWeight then
		warn("CallbackWeight is nil")
	end
	
	local weightFn = callbackWeight or function() return 1 end
	cells = mathHelper.pickTopCellsSorted(cells, weightFn, 120)
	
	if #cells == 0 then
		return nil
	end

	for i, cell in cells do
		local path = self:GenerateStraightPositionLine(cell.Position or cell.worldPos or cell)
		if path and ((path.Status and path.Status == Enum.PathStatus.Success) or #path > 0) then
			return path
		end
	end

	print("Could not generate")

	return nil
end

local function formatPath(arrayInput)
	local output = {}
	if arrayInput.GetWaypoints then
		for index, value in arrayInput:GetWaypoints() do
			output[index] = { Action = value.Action, Position = value.Position }
		end
	else
		for index, value in arrayInput do
			output[index] = { Position = typeof(value) == 'Vector3' and value or value.Position }
		end
	end
	return output
end

function MotionDecorator.WalkTo(self, movingPath)
	local reached = false

	for i, point in formatPath(movingPath) do
		if point.Action == Enum.PathWaypointAction.Jump then
			self.humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
		end

		reached = walkAgent(self, point.Position)
		if not reached then break end
	end

	return reached
end

function MotionDecorator.SetRunnningState(self, isRunning)
	self.running = isRunning
	local flatSpeed = isRunning and self.config.RunSpeed or self.config.WalkSpeed
	self.humanoid.WalkSpeed = self:getWalkspeedEffectInfluence(flatSpeed)
end

function MotionDecorator.SetWanderingState(self, wanderingState)
	self.CurrentActions.Wandering = wanderingState
end

function MotionDecorator.SetPanicState(self, panicState)
	self.CurrentActions.Panicking = panicState
end

function MotionDecorator.EnableDyingState(self)
	self.CurrentActions.Dying = true
end

local function getCurrentAction(actionList)
	for _, priority in ACTION_PRIORITY_LIST do
		if actionList[priority] then
			return priority
		end
	end
end

function MotionDecorator.StopMoving(self)
	self.MovingConfig.CurrentPath = nil
	self.MovingConfig.StartMovingTime = nil
	self.MovingConfig.HasReachedPoint = false
	if self.MovingConfig.MovingThread then
		task.cancel(self.MovingConfig.MovingThread)
	end
	self.MovingConfig.MovingThread = nil
	self:_stopFacingUpdater()
end

local function defaultMovingSafetyCheck(self)
	self.MovingConfig.StartMovingTime = self.MovingConfig.StartMovingTime or 0
	self.WanderingConfig.MaxWalkingTime = self.WanderingConfig.MaxWalkingTime or 3
	self.WanderingConfig.WalkingDistance = self.WanderingConfig.WalkingDistance or { a = 10, b = 30 }
	if not self.rootPart then return end

	return true
end

local safetyChecks = {
	Wandering = defaultMovingSafetyCheck,
	Panicking = defaultMovingSafetyCheck,
}

local function stubSafetyCallback()
	return true
end

local function ensureSafetyChecks()
	for index, callback in safetyChecks do
		if not callback then
			safetyChecks[index] = stubSafetyCallback
		end
	end
end

local function processStopping(self)
	local currentAction = getCurrentAction(self.CurrentActions)
	if not currentAction then return end
	
	if currentAction == 'Wandering' then
		local randomWaitingTime = math.random(self.WanderingConfig.IdleTime.a, self.WanderingConfig.IdleTime.b)
		self.MovingConfig.StoppingTime = tick() + randomWaitingTime
		return
	end
	
	self.MovingConfig.StoppingTime = nil
end

local function timeoutWalking(self)
	if (self.MovingConfig.StoppingTime or 0) >= tick() then
		self:StopMoving()
		return true
	end
	
	if not self.MovingConfig.MovingThread then
		return false
	end
	
	if self.MovingConfig.HasReachedPoint then
		processStopping(self)
		self:StopMoving()
		return true
	end
	
	local movingTime = tick() - (self.MovingConfig.StartMovingTime or 0)
	
	if movingTime > (self.MovingConfig.MaxMovingTime or 3) then
		self.humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
		self:StopMoving()
		return false
	end

	return true
end

local function generateWalkingPath(self, pivotPart)
	if not self.MovingConfig.CurrentPath then
		self.MovingConfig.CurrentPath = self:DecideMovingPath(function(cell)
			if not cell or not cell.worldPos then
				return 0
			end

			if not pivotPart or not pivotPart.Position then
				return 0
			end

			local walkMin = self.WanderingConfig.WalkingDistance.a
			local walkMax = self.WanderingConfig.WalkingDistance.b
			if not walkMin or not walkMax then
				return 0
			end

			local pos = cell.worldPos
			local pivot = pivotPart.Position

			local dx = pos.X - pivot.X
			local dy = pos.Y - pivot.Y
			local dz = pos.Z - pivot.Z
			local distance = math.sqrt(dx*dx + dy*dy + dz*dz)

			if distance < walkMin then return 0 end
			if distance > walkMax then return 0 end

			local base = distance / walkMax
			local randomCoef = (math.random() * 2 - 1) * 0.1 * base
			local heightFactor = 0

			if self.config.Movement == "Fly" then
				if distance > 0 then
					heightFactor = (dy / distance + 1) * 0.5
				end

				heightFactor = heightFactor * 0.6
			elseif self.config.Movement == "Walk" and cell.blockType == 'Water' then
				heightFactor = 0
				randomCoef = 0
				base = 0
			end

			return math.clamp(base + randomCoef + heightFactor, 0, 1)
		end)
	end
end

local function createMovingPathThread(self)
	if self.MovingConfig.CurrentPath then
		self.MovingConfig.StartMovingTime = tick()
		--miscellaneous.visualizeWalkingPath(self.rootPart.Position, formatPath(self.MovingConfig.CurrentPath))

		self.MovingConfig.MovingThread = task.spawn(function()
			local reached = self:WalkTo(self.MovingConfig.CurrentPath)
			self.MovingConfig.CurrentPath = nil
			self.MovingConfig.HasReachedPoint = reached
		end)
	end
end

local TARGET_PATH_GENERATION_CALLBACK = {
	MoveTowards = function(self)
		return self:GenerateStraightPositionLine(self.AttackingConfig.Target.Position)
	end,
	CircleAround = function(self)
		return flyingController.generateCircleAroundPositionPath(
			self,
			self.AttackingConfig.Target.Position
		)
	end,
}


local function generateTargetPath(self)
	if not TARGET_PATH_GENERATION_CALLBACK[self.config.ChasingStyle] then
		return warn("Unknown path generation callback for movement type: " .. self.config.ChasingStyle)
	end

	return TARGET_PATH_GENERATION_CALLBACK[self.config.ChasingStyle](self)
end

local BEHAVIOR_CALLBACK_STEP = {
	Dying = function(self)
		self:StopMoving()
	end,

	Attacking = function(self)
		self.running = true

		local walkingTime = tick() - (self.MovingConfig.StartMovingTime or 0)
		if walkingTime > (self.MovingConfig.MaxMovingTime or 3) then
			self:StopMoving()
		end

		if self.MovingConfig.MovingThread and coroutine.status(self.MovingConfig.MovingThread) == 'dead' then
			self:StopMoving()
		end

		self.MovingConfig.CurrentPath = generateTargetPath(self)

		if self.MovingConfig.CurrentPath then
			--miscellaneous.visualizeWalkingPath(self.rootPart.Position, formatPath(self.MovingConfig.CurrentPath))
			self.MovingConfig.StartMovingTime = tick()
			self.MovingConfig.MovingThread = task.spawn(self.WalkTo, self, self.MovingConfig.CurrentPath)
		end
	end,

	Panicking = function(self)
		self.running = true
		if timeoutWalking(self) then return end
		generateWalkingPath(self, self.rootPart)
		createMovingPathThread(self)
	end,

	Wandering = function(self)
		self.running = false
		if timeoutWalking(self) then return end
		generateWalkingPath(self, self.rootPart)
		createMovingPathThread(self)
	end,

	Idling = function(self)
		self.running = false
		self:StopMoving()
	end
}

local function processCurrentAction(self)
	local currentAction = getCurrentAction(self.CurrentActions)
	if not currentAction then return end

	if self.currentTask then
		task.cancel(self.currentTask)
		self.currentTask = nil
	end
	
	self:SetRunnningState(self.running)
	
	local callback = BEHAVIOR_CALLBACK_STEP[currentAction]
	if not callback then return end

	if ACTION_BEHAVIOR_DEADLOCK[currentAction] then return callback(self) end

	local check = safetyChecks[currentAction]
	if check and not check(self) then return end

	self.currentTask = task.spawn(callback, self)
end

function MotionDecorator.InitMotionBehaviour(self)
	local timeNow = 0
	
	self:newConnection(RunService.PreSimulation:Connect(function()
		if tick() - timeNow < STEP_UPDATE_TIME then return end
		timeNow = tick()
		processCurrentAction(self)
	end))
end

function MotionDecorator.expand(self)
	ensureSafetyChecks()

	self.GenerateStraightPositionLine = MotionDecorator.GenerateStraightPositionLine
	self.GeneratePathFromPosition = MotionDecorator.GeneratePathFromPosition
	self.InitMotionBehaviour = MotionDecorator.InitMotionBehaviour
	self.DecideMovingPath = MotionDecorator.DecideMovingPath
	self.WalkTo = MotionDecorator.WalkTo
	self.SetRunnningState = MotionDecorator.SetRunnningState
	self.SetWanderingState = MotionDecorator.SetWanderingState
	self.StopMoving = MotionDecorator.StopMoving
	self.SetPanicState = MotionDecorator.SetPanicState
	self.EnableDyingState = MotionDecorator.EnableDyingState
	self._stopFacingUpdater = flyingController._stopFacingUpdater

	task.spawn(self.InitMotionBehaviour, self)
	task.spawn(function()
		if not self.rootPart and self.rig then
			self.rootPart = self.rig:WaitForChild("HumanoidRootPart", 5)
		end
		flyingController.prewarmFlyConstraints(self)
	end)
end

return MotionDecorator
