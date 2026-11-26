--!strict
--[[
	scene/entities/light.luau - the (single, directional) light of a World.

	Fields: direction (vector, towards the light; default (0.35, 0.6, 0.72)), cameraFixed (default true: the direction is relative to
	the camera, like ModelView; false = world space). Light.from(value) accepts a Light or a plain table.
]]

const CFrame = require("@core/cframe")

const LightClass = {}
LightClass.__index = LightClass

export type LightData = {
	direction: vector,
	cameraFixed: boolean,
}

export type Light = typeof(setmetatable({} :: LightData, LightClass))

export type LightOptions = {
	direction: vector?,
	cameraFixed: boolean?,
}

const DEFAULT_DIRECTION = vector.create(0.35, 0.6, 0.72)

function LightClass.new(options: LightOptions?): Light
	const o: LightOptions = options or {}
	const data: LightData = {
		direction = o.direction or DEFAULT_DIRECTION,
		cameraFixed = o.cameraFixed ~= false,
	}
	return setmetatable(data, LightClass)
end

function LightClass.isLight(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == LightClass
end

function LightClass.from(value: any): Light
	if LightClass.isLight(value) then
		return value :: Light
	end
	const t: { [string]: any } = if type(value) == "table" then value else {}
	local direction: vector? = nil
	if typeof(t.direction) == "vector" then
		direction = t.direction :: vector
	end
	return LightClass.new({ direction = direction, cameraFixed = t.cameraFixed ~= false })
end

-- The unit direction in world space (follows the camera when cameraFixed).
function LightClass.worldDirection(self: Light, camera: CFrame.CFrame): vector
	local d = self.direction
	if vector.magnitude(d) < 1e-9 then
		d = DEFAULT_DIRECTION
	end
	d = vector.normalize(d)
	if self.cameraFixed then
		d = camera:VectorToWorldSpace(d)
	end
	return d
end

return LightClass
