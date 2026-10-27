--!strict
--[[
	scene (folder, init.luau) - the "world" behind the ViewportFrame element (a `scene` prop).

	local scene = require("./scene")          -- the scene folder (its init.luau)
	local CFrame = require("./cframe")

	local world = scene.new()
	world.camera.cframe = CFrame.new(vector.create(0, 2, 8), vector.create(0, 0, 0))     -- at (0,2,8) looking at the origin
	world.camera.fov = 60                                                                  -- vertical field of view in DEGREES
	local ship = world:addModel(shipModel, 1, CFrame.new(0, 0, 0))                         -- model, size (number | vector), cframe
	ship.color = { 0.9, 0.6, 0.2, 1 }
	ship.texture = "ship.png"                                                              -- Texture or file path, like ModelView.texture
	ship.shaders = { ["chromatic.glsl"] = { offset = 3 } }                                 -- effect shaders on this object only (see README)
	ship.cframe = ship.cframe:ToWorldSpace(CFrame.Angles(0, dt, 0))                        -- CFrames are immutable: assign a new one
	                                                                                       -- (`cframe * cframe` works too but is typed CFrame | vector)
	ViewportFrame({ size = ..., scene = world })

	A scene may also be a plain table (same field names); everything is optional:
	scene = {
		camera = { cframe = CFrame.new(vector.create(0, 0, 6)), fov = 60 },
		light = { direction = vector.create(0.3, 1, 0.5), cameraFixed = false },
		objects = {
			{ model = m, size = vector.create(1, 2, 1), cframe = CFrame.new(1, 0, 0), color = { 1, 0, 0, 1 }, shaders = { ... } },
		},
	}

	Object fields: model, size (vector | number, multiplies the model's own units), cframe, color {r,g,b,a}, transparency (0..1, overrides color alpha),
	texture, interpolation, doubleSided (default true), transparencyMethod ("blend" | "dither"), highlight (same table as ModelView.highlight),
	normalMap, roughnessMap, metalnessMap, ambientOcclusionMap, roughness, metalness, ambientOcclusionStrength, normalMapFormat (same as ModelView),
	shaders, visible (default true), centered (move the model's centre to the object's origin), name.
	Camera: cframe (default: at (0, 0, 10) looking down -Z), fov (degrees, default 70), near (0.05), far (1000).
	Light: direction (towards the light, default (0.35, 0.6, 0.72)), cameraFixed (default true: the direction is relative to the camera,
	like ModelView; false = world space).

	Drawing order: objects without shaders share one depth buffer and occlude each other (transparent ones are drawn last, far to near).
	Objects WITH shaders are rendered in their own layer after those, far to near, so they are not occluded by (and do not occlude) the others.
	Lighting is per object and ignores non-uniform scaling of the normals (use a uniform size when it matters).

	Modules (children of this folder, required with "@self/..."; they use plain "./" and "../" between themselves):
	scene/init.luau            this file: the public API (below)
	scene/world.luau           World   - camera, light, list of models; add / addModel / remove / clear / findFirstChild
	scene/render.luau          render  - draws a World or plain table scene (used by the ViewportFrame element)
	scene/matrix.luau          4x4 matrix helpers
	scene/entities/camera.luau Camera  - cframe, fov, near, far; lookAt / viewMatrix / projectionMatrix / viewProjection
	scene/entities/model.luau  Model   - a model placed in a world (what world:addModel returns); getMatrix / getAlpha / destroy
	scene/entities/light.luau  Light   - direction, cameraFixed; worldDirection

	API of this module: new() -> World, isWorld(v), render(renderer, scene, x, y, w, h, hooks), and the classes World, Camera, Model, Light
	(Model.new(model, size, cframe, options), world:add(model), Camera.new{...}, Light.new{...}).

	Untested at runtime; typechecked with luau-lsp.
]]

local Camera = require("@self/entities/camera")
local Light = require("@self/entities/light")
local Model = require("@self/entities/model")
local World = require("@self/world")
local Render = require("@self/render")

export type Camera = Camera.Camera
export type CameraOptions = Camera.CameraOptions
export type Light = Light.Light
export type LightOptions = Light.LightOptions
export type Model = Model.Model
export type Object = Model.Model -- the old name of Model
export type ModelOptions = Model.ModelOptions
export type ObjectOptions = Model.ModelOptions
export type Effects = Model.Effects
export type World = World.World
export type RenderHooks = Render.RenderHooks

local module = {
	new = World.new,
	isWorld = World.isWorld,
	render = Render.render,
	World = World,
	Camera = Camera,
	Model = Model,
	Light = Light,
}

return module
