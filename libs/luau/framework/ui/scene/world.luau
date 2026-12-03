--!strict
--[[
	scene/world.luau - the World: a camera, a light and a list of models.

	const world = World.new()
	world.camera.cframe = CFrame.new(vector.create(0, 2, 8), vector.create(0, 0, 0))
	const ship = world:addModel(model, 1, CFrame.new(0, 0, 0))       -- model, size (number | vector), cframe, options
	world:add(Model.new(model, 2))                                    -- add a Model you built yourself
	world:remove(ship) / ship:destroy() / world:clear() / world:findFirstChild("name")

	Sun, environment and shadows (see entities/sun.luau, entities/environment.luau and shadows.luau):
	world:setEnvironment({ ambient = { 0.3, 0.34, 0.42 }, shadowSize = 2048, ambientOcclusion = { radius = 0.6 } })   -- or world.environment.ambientOcclusion = true
	world:setSun({ yaw = math.rad(40), pitch = math.rad(45) })     -- or world.sun = Sun.new{...}; world.sun = nil goes back to the plain Light
	world:addModel(ground, 20, CFrame.new(0, -1, 0), { static = true })
	world:bake(renderer, { resolution = 4096 })                    -- bakes the shadows of the static models once (returns ok, message)
	world:unbake() / world:isBaked() / world:releaseShadows()

	Lightmaps (scene/lightmap.luau: baked sun + sky + bounces for the static models, in an atlas):
	world.skybox = Skybox.fromBob(zune.fs.readFile("sky.bob", true))     -- optional: drawn behind the models, and the sky light of the lightmap bake (Skybox.fromHdr for HDR)
	const ok, info = world:bakeLightmaps(renderer, { texelsPerUnit = 4, bounces = 2 })        -- blocks until done
	const job = world:startLightmapBake(renderer, options); job:step(0.008) every frame until job.done     -- without freezing; job.progress, job.ok, job.message
	world:unbakeLightmaps() / world:isLightmapBaked()

	Rays (scene/raycast.luau):
	const params = Raycast.RaycastParams.new(); params.FilterDescendantsInstances = { ship }     -- "Exclude" (default) | "Include"
	const hit = world:raycast(origin, direction, params)    -- the length of `direction` is the range; nil on a miss; hit.Instance / Position / Normal / Distance
	world:prepareRaycast()                                  -- builds the acceleration structures now (otherwise at the first ray at each model)
]]

const CFrame = require("@core/cframe")
const Camera = require("./entities/camera")
const Light = require("./entities/light")
const Model = require("./entities/model")
const Sun = require("./entities/sun")
const Environment = require("./entities/environment")
const Shadows = require("./shadows")
const Raycast = require("./raycast")
const Lightmap = require("./lightmap")
const Skybox = require("./skybox")

const WorldClass = {}
WorldClass.__index = WorldClass

export type WorldData = {
	camera: Camera.Camera,
	light: Light.Light,
	sun: Sun.Sun?, -- nil = no sun: the scene is lit by `light` as before
	environment: Environment.Environment, -- ambient light, shadow quality, ambient occlusion (they apply when there is a sun)
	skybox: Skybox.Skybox?, -- the sky: drawn behind the models and the sky light of world:bakeLightmaps (see skybox.luau); nil = no sky, the environment's ambient colour as sky light
	objects: { Model.Model },
}

export type World = typeof(setmetatable({} :: WorldData, WorldClass))

function WorldClass.new(): World
	const data: WorldData = {
		camera = Camera.new(),
		light = Light.new(),
		environment = Environment.new(),
		objects = {},
	}
	return setmetatable(data, WorldClass)
end

function WorldClass.isWorld(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == WorldClass
end

-- Adds a Model you created with Model.new (moved from another world if it had one). Returns it.
function WorldClass.add(self: World, model: Model.Model): Model.Model
	const previous = model.world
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
function WorldClass.addModel(self: World, model: any, size: (vector | number)?, cframe: CFrame.CFrame?, options: Model.ModelOptions?): Model.Model
	return self:add(Model.new(model, size, cframe, options))
end

function WorldClass.remove(self: World, object: Model.Model)
	const index = table.find(self.objects, object)
	if index then
		table.remove(self.objects, index)
	end
	object.world = nil
end

-- Creates the sun (see entities/sun.luau for the options), puts it in the world and returns it.
function WorldClass.setSun(self: World, options: Sun.SunOptions?): Sun.Sun
	const sun = Sun.new(options)
	self.sun = sun
	return sun
end

-- Creates the environment (see entities/environment.luau for the options), puts it in the world and returns it.
function WorldClass.setEnvironment(self: World, options: Environment.EnvironmentOptions?): Environment.Environment
	const environment = Environment.new(options)
	self.environment = environment
	return environment
end

-- Bakes the shadows of the models with static = true into a shadow map of their own (once; see shadows.luau). options: resolution, texelsPerUnit, margin.
-- Returns (ok, message).
function WorldClass.bake(self: World, renderer: any, options: { resolution: number?, texelsPerUnit: number?, margin: number? }?): (boolean, string?)
	return Shadows.bake(renderer, self, options)
end

function WorldClass.unbake(self: World)
	Shadows.unbake(self)
end

function WorldClass.isBaked(self: World): boolean
	return Shadows.isBaked(self)
end

-- Frees the shadow maps of this world (otherwise they live as long as the renderer). Also drops the lightmap, which hangs on the shadow context.
function WorldClass.releaseShadows(self: World)
	Lightmap.release(self)
	Shadows.release(self)
end

-- Bakes the light (sun, sky, bounces) of the models with static = true into a lightmap atlas (see lightmap.luau for the options). Blocks until done. Returns (ok, message).
function WorldClass.bakeLightmaps(self: World, renderer: any, options: Lightmap.Options?): (boolean, string?)
	return Lightmap.bake(renderer, self, options)
end

-- The same as a job that you advance yourself: job:step(seconds) each frame until job.done (job.progress 0..1; job.ok, job.message at the end; job:cancel()).
function WorldClass.startLightmapBake(self: World, renderer: any, options: Lightmap.Options?): Lightmap.Job
	return Lightmap.start(renderer, self, options)
end

function WorldClass.unbakeLightmaps(self: World)
	Lightmap.release(self)
end

function WorldClass.isLightmapBaked(self: World): boolean
	return Lightmap.isBaked(self)
end

-- The nearest model hit by the ray from `position` to `position + direction` (see raycast.luau), or nil. raycastParams: a RaycastParams or a table with its fields.
function WorldClass.raycast(self: World, position: vector, direction: vector, raycastParams: Raycast.RaycastParams?): Raycast.RaycastResult?
	return Raycast.cast(self.objects, position, direction, raycastParams)
end

-- Builds what rays need for every model of the world now (a first ray at a big mesh takes a moment otherwise).
function WorldClass.prepareRaycast(self: World)
	Raycast.prepare(self.objects)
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
