local MotionDecorator = {}

-- \\ Loading file dependencies
local PathfindingService = game:GetService("PathfindingService")
local RunService = game:GetService("RunService")
local replicatedStorage = game:GetService('ReplicatedStorage')
local utilities = replicatedStorage:WaitForChild('Utilities')
--[[
    * Flying controller:
        * Has essential functions for handling the movement for flying mobs:
            - expandFlyingCells: expands available air cells around base island cells
            - GenerateFlyingPathFromPosition: builds direct flying path if line is not blocked
            - prewarmFlyConstraints: creates and preconfigures fly constraints before movement
            - agentMovingStep: updates flying target position every movement step
            - _stopFacingUpdater: stops orientation heartbeat updater for flying mode
            - generateCircleAroundPositionPath: builds ring-like movement around target position

    * Math helper:
        * Has utility functions for cell sorting and coordinate conversions:
            - pickTopCellsSorted: selects top weighted cells with custom scoring callback
            - localToWorldPosition / worldToLocalPosition: converts between grid and world coordinates
            - getSurfaceYAtXZ: finds ground Y level by raycast at given X/Z
            - getSubcellCenterOnSurface: returns subcell center adjusted to surface height
]]
local flyingController = require(script:WaitForChild('FlyingController'))
local mathHelper = require(utilities:WaitForChild('MathHelper'))

-- \\ Constants
local AGENT_PATHFINDING_CONFIG = { AgentCanJump = true }
local STEP_UPDATE_TIME = 0.5

--[[
	* Priority list of actions
        * Each action is selected via mob current state
        * For example, a dying mob will never attack or panic
]]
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

-- \\ Checks if the mob near the point
local function isAgentNearbyTargetPoint(self, targetPosition, radius)
	-- \\ Calculate current distance to target point in studs
	local distance = (self.rootPart.Position - targetPosition).Magnitude
	-- \\ Default radius is 5 if caller did not pass custom value
	return distance < (radius or 5)
end

-- \\ Yielding function which waits until a mob reaches the desired point
local function waitForAgentToReachPoint(self, targetPosition, timeout)
	-- \\ Cannot track movement without root part position
	if not self.rootPart then
		return false
	end

    -- \\ Get the mob's speed and distance, and then calculate abortion time via it
	local speed = self.config.FlySpeed or self.config.RunSpeed or 10
	local distance = (self.rootPart.Position - targetPosition).Magnitude
	local maxTime = timeout or (distance / speed) + 0.5
	local startTime = tick()

    -- \\ Yielding part of the function which waits until a mob reaches the desired point
	while tick() - startTime < maxTime do
        -- \\ Return true if the mob reached the point
		if isAgentNearbyTargetPoint(self, targetPosition) then
			return true
		end

		task.wait(.1)
	end

    -- \\ Return false if the mob could not reach the point
	return false
end

-- \\ Begin the walking to the position
local function walkAgent(self, targetPosition)
	if not self.humanoid then return false end
	if not self.rootPart then return false end

	-- \\ Flying uses constraints from FlyingController instead of Humanoid:MoveTo
	if self.config.Movement == "Fly" then
		flyingController.agentMovingStep(self, targetPosition)
	end

	-- \\ Walking uses default humanoid navigation
	if self.config.Movement == "Walk" then
		self.humanoid:MoveTo(targetPosition)
	end

	return waitForAgentToReachPoint(self, targetPosition)
end

-- \\ Generate a path using pathfinding service
function MotionDecorator.GeneratePathFromPosition(self, targetWorldPosition)
	-- \\ Pathfinding start point is current root part position
	if not self.rootPart then return nil end

	-- \\ Build path object with agent config and compute route
	local path = PathfindingService:CreatePath(AGENT_PATHFINDING_CONFIG)
	path:ComputeAsync(self.rootPart.Position, targetWorldPosition)

	-- \\ Return nil when pathfinder cannot build a valid route
	if path.Status ~= Enum.PathStatus.Success then return nil end
	return path
end

-- \\ Use simple straight line to generate path (for flying mobs only)
function MotionDecorator.GenerateStraightPositionLine(self, worldPosition)
	-- \\ Flying can use direct line movement instead of waypoint path
	if self.config.Movement == 'Fly' then
		return flyingController.GenerateFlyingPathFromPosition(self, worldPosition)
	end

	-- \\ Walking uses pathfinding with waypoints
	return self:GeneratePathFromPosition(worldPosition)
end

-- \\ Selects the possible cell for a mob to walk to
function MotionDecorator.DecideMovingPath(self, callbackWeight)
	local cells = self:getPlayerIslandCells()
	if #cells == 0 then return {} end

	-- \\ If the mob is flying - get cells and expand them by 1 cell around the perimeter
	if self.config.Movement == 'Fly' then
		-- \\ Save original cells to isolate only newly added fly cells later
		local oldCells = table.create(#cells)
		for i, cell in cells do
			oldCells[i] = cell
		end

		-- \\ Expand candidate cells in air around island perimeter
		flyingController.expandFlyingCells(cells)

		-- \\ Get the old map cells
		local oldMap = {}

		for _, cell in oldCells do
			local pos = cell.worldPos
			-- \\ Use xyz key for quick membership lookup
			oldMap[pos.X .. "|" .. pos.Y .. "|" .. pos.Z] = true
		end

		-- \\ Expanding the cells
		local newCells = {}

		for _, cell in cells do
			local pos = cell.worldPos
			local key = pos.X .. "|" .. pos.Y .. "|" .. pos.Z

			-- \\ Keep only cells that appeared after expansion
			if not oldMap[key] then
				newCells[#newCells + 1] = cell
			end
		end

		cells = newCells
	end

	-- \\ If callback is missing we still continue with default equal weight
	if not callbackWeight then
		warn("CallbackWeight is nil")
	end

	-- \\ Weight function callback to get the weight of each cell to pick the best one
	local weightFn = callbackWeight or function() return 1 end

	-- \\ Use custom sorting algorithm as cells have custom data structure
	cells = mathHelper.pickTopCellsSorted(cells, weightFn, 120)
	
	-- \\ No valid cells after scoring/sorting
	if #cells == 0 then
		return nil
	end

	-- \\ Attempt to iterate each possible cells and get the path. If success - return the path
	for i, cell in cells do
		-- \\ Support several cell formats: full object, worldPos-only object, or direct Vector3
		local path = self:GenerateStraightPositionLine(cell.Position or cell.worldPos or cell)
		-- \\ Accept both pathfinding object and simple flying point array
		if path and ((path.Status and path.Status == Enum.PathStatus.Success) or #path > 0) then
			return path
		end
	end

	print("Could not generate")

	return nil
end

-- \\ Simple formating array from one structure to another
local function formatPath(arrayInput)
	local output = {}

	-- \\ Pathfinding path has GetWaypoints, flying path is already a simple array
	if arrayInput.GetWaypoints then
		for index, value in arrayInput:GetWaypoints() do
			output[index] = { Action = value.Action, Position = value.Position }
		end
	else
		for index, value in arrayInput do
			-- \\ Accept raw Vector3 or table with Position field
			output[index] = { Position = typeof(value) == 'Vector3' and value or value.Position }
		end
	end
	return output
end

-- \\ Function for a mob to walk to having a moving path (which contains points generated by pathfinding)
function MotionDecorator.WalkTo(self, movingPath)
	local reached = false

	-- \\ Iterate every path point one by one and stop if one point fails
	for i, point in formatPath(movingPath) do
		-- \\ Keep jump support for pathfinding waypoints
		if point.Action == Enum.PathWaypointAction.Jump then
			self.humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
		end

		-- \\ Move to one point and wait until point is reached or timed out
		reached = walkAgent(self, point.Position)
		if not reached then break end
	end

	return reached
end

-- \\ Function to set running state
function MotionDecorator.SetRunnningState(self, isRunning)
	-- \\ Save state so FSM can use it on next tick
	self.running = isRunning
	local flatSpeed = isRunning and self.config.RunSpeed or self.config.WalkSpeed

	-- \\ If the player has any effect - slow it down (or boost)
	self.humanoid.WalkSpeed = self:getWalkspeedEffectInfluence(flatSpeed)
end

-- \\ Make the mob wander around
function MotionDecorator.SetWanderingState(self, wanderingState)
	self.CurrentActions.Wandering = wanderingState
end

-- \\ Make the mob panic, run around (only for passive mob when hit)
function MotionDecorator.SetPanicState(self, panicState)
	self.CurrentActions.Panicking = panicState
end

-- \\ Dead lock function to stop the FSM
function MotionDecorator.EnableDyingState(self)
	self.CurrentActions.Dying = true
end

-- \\ Get the currently active action
local function getCurrentAction(actionList)
	-- \\ Pick first active action by priority order
	for _, priority in ACTION_PRIORITY_LIST do
		if actionList[priority] then
			return priority
		end
	end
end

-- \\ Cancel the existing path and stop the mob
function MotionDecorator.StopMoving(self)
	-- \\ Clear all movement runtime fields before we stop thread/updater
	self.MovingConfig.CurrentPath = nil
	self.MovingConfig.StartMovingTime = nil
	self.MovingConfig.HasReachedPoint = false
	if self.MovingConfig.MovingThread then
		-- \\ Stop old movement coroutine to avoid duplicated movement
		task.cancel(self.MovingConfig.MovingThread)
	end
	self.MovingConfig.MovingThread = nil
	-- \\ Stop fly orientation updater heartbeat too
	self:_stopFacingUpdater()
end

-- \\ Safety plug function to make some security checks
local function defaultMovingSafetyCheck(self)
	-- \\ Fill defaults to avoid nil errors in movement code
	self.MovingConfig.StartMovingTime = self.MovingConfig.StartMovingTime or 0
	self.WanderingConfig.MaxWalkingTime = self.WanderingConfig.MaxWalkingTime or 3
	self.WanderingConfig.WalkingDistance = self.WanderingConfig.WalkingDistance or { a = 10, b = 30 }
	-- \\ Root part is required for distance checks and movement targeting
	if not self.rootPart then return end

	return true
end

local safetyChecks = {
	Wandering = defaultMovingSafetyCheck,
	Panicking = defaultMovingSafetyCheck,
}

-- \\ Another stub which will be finished in the future (TBD)
local function stubSafetyCallback()
	return true
end

-- \\ Iterate all safety check and make sure they work (TBD)
local function ensureSafetyChecks()
	-- \\ Replace nil safety callback with a safe stub
	for index, callback in safetyChecks do
		if not callback then
			safetyChecks[index] = stubSafetyCallback
		end
	end
end

-- \\ Once the mob stops, delay the next walking time to imitate staying
local function processStopping(self)
	-- \\ Get action that is active right now
	local currentAction = getCurrentAction(self.CurrentActions)
	if not currentAction then return end
	
	if currentAction == 'Wandering' then
		-- \\ After wandering, add small random pause before next movement
		local randomWaitingTime = math.random(self.WanderingConfig.IdleTime.a, self.WanderingConfig.IdleTime.b)
		self.MovingConfig.StoppingTime = tick() + randomWaitingTime
		return
	end
	
	-- \\ Other actions do not use waiting delay
	self.MovingConfig.StoppingTime = nil
end

-- \\ If the mob is walking for too long, has finished the path or is stuck - cancel the walking path
local function timeoutWalking(self)
	-- \\ If we are in waiting time after last movement, do not move now
	if (self.MovingConfig.StoppingTime or 0) >= tick() then
		self:StopMoving()
		return true
	end
	
	if not self.MovingConfig.MovingThread then
		-- \\ There is no active moving thread, caller can generate new path
		return false
	end
	
	if self.MovingConfig.HasReachedPoint then
		-- \\ Movement finished successfully, process idle delay and stop
		processStopping(self)
		self:StopMoving()
		return true
	end
	
	local movingTime = tick() - (self.MovingConfig.StartMovingTime or 0)
	
	-- \\ Hard timeout to avoid infinite move loop
	if movingTime > (self.MovingConfig.MaxMovingTime or 3) then
		-- \\ Small jump can help if humanoid got stuck on geometry
		self.humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
		self:StopMoving()
		return false
	end

	return true
end

-- \\ Callback function which gets cells and returns weight for each cell
local function generateWalkingPath(self, pivotPart)
	if not self.MovingConfig.CurrentPath then
		-- \\ Build a weighted path where further valid cells are usually better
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

			-- \\ Keep only points inside movement radius range
			if distance < walkMin then return 0 end
			if distance > walkMax then return 0 end

			-- \\ Base preference: farther points are usually better for wandering
			local base = distance / walkMax
			-- \\ Add small random factor so mobs do not always choose same points
			local randomCoef = (math.random() * 2 - 1) * 0.1 * base
			local heightFactor = 0

			-- \\ If the mob is flying - prioritize the high cells
			if self.config.Movement == "Fly" then
				if distance > 0 then
					-- \\ Normalize vertical preference to range [0..1]
					heightFactor = (dy / distance + 1) * 0.5
				end

				heightFactor = heightFactor * 0.6
			elseif self.config.Movement == "Walk" and cell.blockType == 'Water' then
				-- \\ Walking mobs should not choose water cells
				heightFactor = 0
				randomCoef = 0
				base = 0
			end

			return math.clamp(base + randomCoef + heightFactor, 0, 1)
		end)
	end
end

-- \\ Create a new thread for walking (or flying)
local function createMovingPathThread(self)
	if self.MovingConfig.CurrentPath then
		-- \\ Save start time for timeout control
		self.MovingConfig.StartMovingTime = tick()
		--miscellaneous.visualizeWalkingPath(self.rootPart.Position, formatPath(self.MovingConfig.CurrentPath))

		-- \\ Run movement async and remember if final point was reached
		self.MovingConfig.MovingThread = task.spawn(function()
			local reached = self:WalkTo(self.MovingConfig.CurrentPath)
			self.MovingConfig.CurrentPath = nil
			self.MovingConfig.HasReachedPoint = reached
		end)
	end
end

-- \\ Constant container which indicates the moving behaviour
local TARGET_PATH_GENERATION_CALLBACK = {
	-- \\ Direct chase to current target position
	MoveTowards = function(self)
		return self:GenerateStraightPositionLine(self.AttackingConfig.Target.Position)
	end,
	-- \\ Circle mode picks points on a ring around target (for flying)
	CircleAround = function(self)
		return flyingController.generateCircleAroundPositionPath(
			self,
			self.AttackingConfig.Target.Position
		)
	end,
}


-- \\ Attempt to generate path by the moving behaviour from config
local function generateTargetPath(self)
	-- \\ Choose path builder by chasing style from config
	if not TARGET_PATH_GENERATION_CALLBACK[self.config.ChasingStyle] then
		return warn("Unknown path generation callback for movement type: " .. self.config.ChasingStyle)
	end

	return TARGET_PATH_GENERATION_CALLBACK[self.config.ChasingStyle](self)
end

-- \\ FSM action priority order (higher index = higher priority)
local BEHAVIOR_CALLBACK_STEP = {
	-- \\ Mob is dying, nothing below can be done, the mob is dead
	Dying = function(self)
		self:StopMoving()
	end,

	-- \\ Mob is attacking, selecting the best path and navigates to the target
	Attacking = function(self)
		-- \\ Attack movement always uses running speed
		self.running = true

		local walkingTime = tick() - (self.MovingConfig.StartMovingTime or 0)
		-- \\ Timeout old attacking path to rebuild a fresh one
		if walkingTime > (self.MovingConfig.MaxMovingTime or 3) then
			self:StopMoving()
		end

		-- \\ Cleanup dead coroutine before creating new move task
		if self.MovingConfig.MovingThread and coroutine.status(self.MovingConfig.MovingThread) == 'dead' then
			self:StopMoving()
		end

		-- \\ Recalculate path each step to follow moving target
		self.MovingConfig.CurrentPath = generateTargetPath(self)

		if self.MovingConfig.CurrentPath then
			--miscellaneous.visualizeWalkingPath(self.rootPart.Position, formatPath(self.MovingConfig.CurrentPath))
			self.MovingConfig.StartMovingTime = tick()
			self.MovingConfig.MovingThread = task.spawn(self.WalkTo, self, self.MovingConfig.CurrentPath)
		end
	end,

	-- \\ Mob is panicking, choosing random points and running to them
	Panicking = function(self)
		self.running = true
		-- \\ If currently moving/waiting, skip creating another path now
		if timeoutWalking(self) then return end
		generateWalkingPath(self, self.rootPart)
		createMovingPathThread(self)
	end,

	-- \\ Mob is walking around, doesn't panic nor attack, simply walk around
	Wandering = function(self)
		self.running = false
		-- \\ Reuse same timeout logic as panic
		if timeoutWalking(self) then return end
		generateWalkingPath(self, self.rootPart)
		createMovingPathThread(self)
	end,

	-- \\ Mob is idling, no action is required, always active, the last action that is done
	Idling = function(self)
		self.running = false
		self:StopMoving()
	end
}

-- \\ Based on the states and current actions select the intended state and launch callback
local function processCurrentAction(self)
	local currentAction = getCurrentAction(self.CurrentActions)
	-- \\ No action is active now
	if not currentAction then return end

	-- \\ Cancel previous action task before creating a new one
	if self.currentTask then
		task.cancel(self.currentTask)
		self.currentTask = nil
	end
	
	self:SetRunnningState(self.running)
	
	-- \\ Find function that handles selected state
	local callback = BEHAVIOR_CALLBACK_STEP[currentAction]
	if not callback then return end

	-- \\ Deadlock action runs directly and ignores safety checks
	if ACTION_BEHAVIOR_DEADLOCK[currentAction] then return callback(self) end

	local check = safetyChecks[currentAction]
	-- \\ If safety check fails, skip this FSM step
	if check and not check(self) then return end

	-- \\ Run selected action in separate thread
	self.currentTask = task.spawn(callback, self)
end

-- \\ Action iterator
function MotionDecorator.InitMotionBehaviour(self)
	local timeNow = 0
	
	-- \\ FSM tick: process active action every STEP_UPDATE_TIME seconds
	self:newConnection(RunService.PreSimulation:Connect(function()
		if tick() - timeNow < STEP_UPDATE_TIME then return end
		timeNow = tick()
		processCurrentAction(self)
	end))
end

function MotionDecorator.expand(self)
	-- \\ Prepare safety callbacks before FSM starts
	ensureSafetyChecks()

	-- \\ Attach public API methods to mob instance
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

	-- \\ Start movement FSM
	task.spawn(self.InitMotionBehaviour, self)

	-- \\ Prepare root part and warm up fly constraints for flying mobs
	task.spawn(function()
		if not self.rootPart and self.rig then
			self.rootPart = self.rig:WaitForChild("HumanoidRootPart", 5)
		end
		flyingController.prewarmFlyConstraints(self)
	end)
end

return MotionDecorator
