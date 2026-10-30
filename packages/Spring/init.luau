-- Constants

local ITERATIONS = 8

-- Module

local SPRING = {}
SPRING.__index = SPRING

-- Functions

function SPRING.new(mass, force, damping, speed)
	local spring = setmetatable({
		Target = vector.create(0, 0, 0),
		Position = vector.create(0, 0, 0),
		Velocity = vector.create(0, 0, 0),

		Mass = mass or 5,
		Force = force or 50,
		Damping = damping or 4,
		Speed = speed or 4,
	}, SPRING)

	return spring
end

function SPRING:getstats()
	return self.Mass, self.Force, self.Damping, self.Speed
end

function SPRING:changestats(mass, force, damping, speed)
	self.Mass = mass or self.Mass
	self.Force = force or self.Force
	self.Damping = damping or self.Damping
	self.Speed = speed or self.Speed
end

function SPRING:shove(force: vector)
	local x, y, z = force.x, force.y, force.z or 0
	if x ~= x or x == math.huge or x == -math.huge then
		x = 0
	end
	if y ~= y or y == math.huge or y == -math.huge then
		y = 0
	end
	if z ~= z or z == math.huge or z == -math.huge then
		z = 0
	end
	self.Velocity = self.Velocity + vector.create(x, y, z)
end

function SPRING:update(dt)
	local scaledDeltaTime = dt * self.Speed / ITERATIONS
	for i = 1, ITERATIONS do
		local iterationForce = self.Target - self.Position
		local acceleration = (iterationForce * self.Force) / self.Mass

		acceleration = acceleration - self.Velocity * self.Damping

		self.Velocity = self.Velocity + acceleration * scaledDeltaTime
		self.Position = self.Position + self.Velocity * scaledDeltaTime
	end

	return self.Position
end

-- Return

return SPRING
