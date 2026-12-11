--!strict
--[[
	scene (folder, init.luau) - the "world" behind the ViewportFrame element (a `scene` prop).

	const scene = require("@libs/luau/framework/ui/scene")       -- the scene folder (its init.luau)
	const CFrame = require("@core/cframe")

	const world = scene.new()
	world.camera.cframe = CFrame.new(vector.create(0, 2, 8), vector.create(0, 0, 0))     -- at (0,2,8) looking at the origin
	world.camera.fov = 60                                                                  -- vertical field of view in DEGREES
	const ship = world:addModel(shipModel, 1, CFrame.new(0, 0, 0))                         -- model, size (number | vector), cframe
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
	shaders, visible (default true), centered (move the model's centre to the object's origin), name,
	static (default false: never moves, its shadow can be baked), castShadow (default true), receiveShadow (default true).
	Camera: cframe (default: at (0, 0, 10) looking down -Z), fov (degrees, default 70), near (0.05), far (1000).
	Light: direction (towards the light, default (0.35, 0.6, 0.72)), cameraFixed (default true: the direction is relative to the camera,
	like ModelView; false = world space).

	Sun: scene.sun = Sun.new({ yaw = math.rad(40), pitch = math.rad(50) }) or world:setSun{...}; a plain table { yaw =, pitch =, color =, intensity = } works too.
	yaw / pitch are RADIANS (pitch = height above the horizon). The sun replaces `light` (per-pixel lighting, ambient, shadows) and is not drawn: there is no sky.
	Environment: world.environment (every World has one; or world:setEnvironment{...}, or a plain table `environment = { ... }` in a table scene) holds what is not the sun:
	ambient (colour), ambientIntensity, nightAmbient, shadows, shadowStrength, shadowSize, softness, bakedSoftness, shadowFill, shadowFillRadius, shadowTint, lightmapTint, shadowDetail, bias, volLighting ({ enabled, intensity, tint, samples, reach, decay, spread, density, maxDistance, resolution }: sun shafts, see environment.luau) and ambientOcclusion (false | true | { radius, intensity,
	power, bias, samples, blur, directLight }: screen space ambient occlusion that darkens the ambient light of the opaque models). See entities/environment.luau.
	Shadows: models are shadowed dynamically (redrawn every frame) unless they have static = true and world:bake(renderer, { resolution = 4096 }) was called, which draws
	their shadows once into a separate, sharper map. Full description: shadows.luau, options: entities/sun.luau.

	Drawing order: objects without shaders share one depth buffer and occlude each other (transparent ones are drawn last, far to near).
	Transparent objects and objects WITH shaders are drawn after those, together far to near (by the middle of their geometry): a transparent object in front of an
	object with shaders blends over it. An object with shaders gets its own layer, which first receives the depth of the opaque objects, so those hide it where they
	are in front; layers do not occlude each other. The effect itself may still reach past the silhouette (a blur or glow shows over closer opaque objects at its
	fringe). Highlights are drawn after all objects (a layer each, see README "highlight"): models in front hide an "Occluded" highlight, nothing paints over it, and an
	object's `shaders` do not apply to its highlight.
	Lighting is per object and ignores non-uniform scaling of the normals (use a uniform size when it matters).

	Modules (children of this folder, required with "@self/..."; they use plain "./" and "../" between themselves):
	scene/init.luau            this file: the public API (below)
	scene/world.luau           World   - camera, light, list of models; add / addModel / remove / clear / findFirstChild
	scene/render.luau          render  - draws a World or plain table scene (used by the ViewportFrame element)
	scene/raycast.luau         raycast - world:raycast(origin, direction, RaycastParams): the nearest triangle hit, with a BVH per model
	scene/matrix.luau          4x4 matrix helpers
	scene/entities/camera.luau Camera  - cframe, fov, near, far; lookAt / viewMatrix / projectionMatrix / viewProjection
	scene/entities/model.luau  Model   - a model placed in a world (what world:addModel returns); getMatrix / getAlpha / destroy
	scene/entities/light.luau  Light   - direction, cameraFixed; worldDirection
	scene/entities/sun.luau    Sun     - yaw / pitch (radians), colour, intensity; direction
	scene/entities/environment.luau Environment - ambient light, shadow settings, ambient occlusion
	scene/shadows.luau         shadows - fit of the shadow maps, bake, per-frame casters (used by world.luau and render.luau)
	scene/lightmap.luau        lightmap - world:bakeLightmaps(): sun + sky + bounces of the static models baked into a lightmap atlas (auto uv set, CPU ray tracing)
	scene/skybox.luau          Skybox  - six faces from ONE BOB file (layers top / bottom / front / back / left / right) or an HDR panorama: drawn as the background, and the sky light of the lightmap bake

	API of this module: new() -> World, isWorld(v), render(renderer, scene, x, y, w, h, hooks), and the classes World, Camera, Model, Light
	(Model.new(model, size, cframe, options), world:add(model), Camera.new{...}, Light.new{...}, Sun.new{...}, Environment.new{...}),
	bake(renderer, scene, options) / unbake(scene) / isBaked(scene) / releaseShadows(scene), Skybox, bakeLightmaps(renderer, scene, options) / startLightmapBake / unbakeLightmaps / isLightmapBaked.
]]

const Camera = require("@self/entities/camera")
const Light = require("@self/entities/light")
const Model = require("@self/entities/model")
const Sun = require("@self/entities/sun")
const Environment = require("@self/entities/environment")
const Shadows = require("@self/shadows")
const World = require("@self/world")
const Render = require("@self/render")
const Raycast = require("@self/raycast")
const Lightmap = require("@self/lightmap")
const Skybox = require("@self/skybox")

export type Camera = Camera.Camera
export type CameraOptions = Camera.CameraOptions
export type Light = Light.Light
export type LightOptions = Light.LightOptions
export type Sun = Sun.Sun
export type SunOptions = Sun.SunOptions
export type Environment = Environment.Environment
export type EnvironmentOptions = Environment.EnvironmentOptions
export type OcclusionOptions = Environment.OcclusionOptions
export type Model = Model.Model
export type Object = Model.Model -- the old name of Model
export type ModelOptions = Model.ModelOptions
export type ObjectOptions = Model.ModelOptions
export type Effects = Model.Effects
export type World = World.World
export type RenderHooks = Render.RenderHooks
export type RaycastParams = Raycast.RaycastParams
export type RaycastResult = Raycast.RaycastResult
export type Skybox = Skybox.Skybox
export type SkyboxOptions = Skybox.SkyboxOptions
export type LightmapOptions = Lightmap.Options
export type LightmapJob = Lightmap.Job

-- raycast(world or plain table scene, origin, direction, params?) = world:raycast(...), also for a scene that is a plain table { objects = { ... } }
const function raycast(sc: any, origin: vector, direction: vector, params: any?): Raycast.RaycastResult?
	return Raycast.cast(sc.objects or {}, origin, direction, params)
end

const module = {
	new = World.new,
	isWorld = World.isWorld,
	render = Render.render,
	raycast = raycast,
	RaycastParams = Raycast.RaycastParams,
	World = World,
	Camera = Camera,
	Model = Model,
	Light = Light,
	Sun = Sun,
	Environment = Environment,
	bake = Shadows.bake, -- bake(renderer, world or plain scene, options): same as world:bake(renderer, options)
	unbake = Shadows.unbake,
	isBaked = Shadows.isBaked,
	releaseShadows = function(sc: any)
		Lightmap.release(sc)
		Shadows.release(sc)
	end,
	Skybox = Skybox,
	bakeLightmaps = Lightmap.bake, -- bakeLightmaps(renderer, world or plain scene, options): same as world:bakeLightmaps(renderer, options)
	startLightmapBake = Lightmap.start,
	unbakeLightmaps = Lightmap.release,
	isLightmapBaked = Lightmap.isBaked,
}

return module
