--!strict
--[[
	scene/world.luau - the World: a camera, a light and a list of models.

	local world = World.new()
	world.camera.cframe = CFrame.new(vector.create(0, 2, 8), vector.create(0, 0, 0))
	local ship = world:addModel(model, 1, CFrame.new(0, 0, 0))       -- model, size (number | vector), cframe, options
	world:add(Model.new(model, 2))                                    -- add a Model you built yourself
	world:remove(ship) / ship:destroy() / world:clear() / world:findFirstChild("name")
]]

local CFrame = require("@applibs/cframe")
local Camera = require("./entities/camera")
local Light = require("./entities/light")
local Model = require("./entities/model")

local WorldClass = {}
WorldClass.__index = WorldClass

export type WorldData = {
	camera: Camera.Camera,
	light: Light.Light,
	objects: { Model.Model },
}

export type World = typeof(setmetatable({} :: WorldData, WorldClass))

function WorldClass.new(): World
	local data: WorldData = {
		camera = Camera.new(),
		light = Light.new(),
		objects = {},
	}
	return setmetatable(data, WorldClass)
end

function WorldClass.isWorld(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == WorldClass
end

-- Adds a Model you created with Model.new (moved from another world if it had one). Returns it.
function WorldClass.add(self: World, model: Model.Model): Model.Model
	local previous = model.world
	if previous ~= nil and previous ~= (self :: any) then
		previous:remove(model)
	end
	if table.find(self.objects, model) == nil then
		table.insert(self.objects, model)
	end
	model.world = self :: any
	return model
end

-- model: a Renderer model (renderer:createModel(...)); size: number (uniform) or vector; cframe: where it is (default: the origin).
function WorldClass.addModel(
	self: World,
	model: any,
	size: (vector | number)?,
	cframe: CFrame.CFrame?,
	options: Model.ModelOptions?
): Model.Model
	return self:add(Model.new(model, size, cframe, options))
end

function WorldClass.remove(self: World, object: Model.Model)
	local index = table.find(self.objects, object)
	if index then
		table.remove(self.objects, index)
	end
	object.world = nil
end

function WorldClass.clear(self: World)
	for _, object in self.objects do
		object.world = nil
	end
	table.clear(self.objects)
end

function WorldClass.findFirstChild(self: World, name: string): Model.Model?
	for _, object in self.objects do
		if object.name == name then
			return object
		end
	end
	return nil
end

return WorldClass
