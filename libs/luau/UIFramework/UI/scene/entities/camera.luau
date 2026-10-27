--!strict
--[[
	scene/entities/camera.luau - the camera of a World.

	local camera = Camera.new({ cframe = CFrame.new(vector.create(0, 2, 8)), fov = 60 })
	camera:lookAt(vector.create(0, 2, 8), vector.create(0, 0, 0))     -- position, target (up defaults to +Y)
	camera.fov = 90                                                    -- vertical field of view in DEGREES

	Fields: cframe (default: at (0, 0, 10) looking down -Z), fov (default 70), near (0.05), far (1000).
	Camera.from(value) accepts a Camera or a plain table with those fields (all optional) and returns a Camera.
]]

local CFrame = require("@applibs/cframe")
local Matrix = require("../matrix")

local CameraClass = {}
CameraClass.__index = CameraClass

export type CameraData = {
	cframe: CFrame.CFrame,
	fov: number,
	near: number,
	far: number,
}

export type Camera = typeof(setmetatable({} :: CameraData, CameraClass))

export type CameraOptions = {
	cframe: CFrame.CFrame?,
	fov: number?,
	near: number?,
	far: number?,
}

function CameraClass.new(options: CameraOptions?): Camera
	local o: CameraOptions = options or {}
	local data: CameraData = {
		cframe = o.cframe or CFrame.new(vector.create(0, 0, 10)),
		fov = o.fov or 70,
		near = o.near or 0.05,
		far = o.far or 1000,
	}
	return setmetatable(data, CameraClass)
end

function CameraClass.isCamera(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == CameraClass
end

-- A Camera, or a plain table { cframe =, fov =, near =, far = } (any of them missing) -> a Camera.
function CameraClass.from(value: any): Camera
	if CameraClass.isCamera(value) then
		return value :: Camera
	end
	local t: { [string]: any } = if type(value) == "table" then value else {}
	local cframe: CFrame.CFrame? = nil
	if CFrame.isCFrame(t.cframe) then
		cframe = t.cframe :: CFrame.CFrame
	end
	return CameraClass.new({ cframe = cframe, fov = t.fov, near = t.near, far = t.far })
end

-- Puts the camera at `position` looking at `target`.
function CameraClass.lookAt(self: Camera, position: vector, target: vector, up: vector?)
	self.cframe = CFrame.lookAt(position, target, up)
end

function CameraClass.viewMatrix(self: Camera): Matrix.Matrix
	return Matrix.fromCFrame(self.cframe:Inverse())
end

function CameraClass.projectionMatrix(self: Camera, aspect: number): Matrix.Matrix
	return Matrix.perspective(math.rad(self.fov), math.max(aspect, 0.01), self.near, self.far)
end

function CameraClass.viewProjection(self: Camera, aspect: number): Matrix.Matrix
	return Matrix.mul(self:projectionMatrix(aspect), self:viewMatrix())
end

return CameraClass
