--!strict
--[[
	scene/lightmap.luau - baked light for the static models of a scene: a lightmap atlas, made by tracing rays on the CPU, in the way of Valve's vrad (Source), of Quake 2's qrad3, as a plain gather, or as a hybrid (`method`).

	const ok, message = world:bakeLightmaps(renderer, { texelsPerUnit = 4, bounces = 2 })     -- blocks until it is done
	-- or without freezing the window: step the job a few milliseconds per frame
	const job = world:startLightmapBake(renderer, options)
	each frame:  if not job.done then job:step(0.008) end          -- job.progress 0..1; job.ok / job.message when done

	What it does (the static models only: `static = true`; a dynamic model keeps its per-pixel lighting and only receives the baked light through the usual dynamic shadows):
	  1. UNWRAP. The models have no second uv set, so each static model gets one: its triangles are grouped into charts (neighbouring triangles whose normals differ by at most
	     `maxChartAngle` degrees), every chart is flattened onto its own plane, scaled to `texelsPerUnit` luxels per world unit and packed into ONE atlas for the scene (shelf packing,
	     2 luxels of padding around every chart). If the charts do not fit in `maxSize` x `maxSize` the density is lowered until they do (the message says what you got).
	  2. LIGHT. Every luxel (a texel of the atlas that lies on a surface) gets its light from rays against the BVH of all static models (scene/raycast.luau); this is "Gather", see METHODS below for the others:
	       sun      `sunSamples` shadow rays inside the sun's disc (`sunAngle` degrees across) => soft shadows with a penumbra; colour = sun colour * intensity * daylight
	       sky      `rays` cosine-weighted rays over the hemisphere: a ray that leaves the scene brings the colour of the sky (the skybox of the scene, `world.skybox`, in that direction, or
	                the uniform ambient colour of the environment)
	       bounces  a ray that hits another surface brings that surface's light from the previous pass times its colour (`model.color`): `bounces` passes of this = colour bleeding.
	     The light is plain irradiance (one RGB per luxel, no directions: no normal-map response from the lightmap, the normal map still works for the sun's specular).
	  3. STORE. The atlas is one RGBA8 texture: rgb = sqrt(light / scale) (the square root keeps the dark values fine; 8 bits per channel), a = the share of the light that came from the sun.
	     The share lets the dynamic shadow map (shadows of moving models) darken just the sun's part of the baked light. Chart edges are spread outwards (dilated) so bilinear filtering does not
	     pick up black.
	  4. USE. Each baked model is drawn with a copy of its vertex buffer that carries the new uv set (renderer:createLightmappedModel) and its colour comes from the atlas instead of the sun
	     and the ambient light (shaders/material.glsl, flag 16). Static models that are not baked (lightmap = false, translucent, skinned) still block light but are lit as before.

	Needs: a sun (world.sun), a shadow context (the renderer must support shadows). Baked models keep their LOD 0 (the uv set exists for it only) and a baked scene must not move its static models
	(a moved one is drawn with the ordinary lighting again and a warning says to bake again). Bake after the models, the sun angles, the environment's ambient colour and the skybox are final.
	The dynamic shadow map still works on top; `world:bake(renderer)` (the baked shadow MAP) is a separate thing and still what lets static models shadow the dynamic ones through the shadow map.

	METHODS. `method` picks how the light is made; every method has options of its own (a union type: the editor offers the right ones after you type `method = "..."`).
	Every method is the same four parts with other defaults: DIRECT light (sun), SKY light, INDIRECT light (bounces) and the ENCODING of the atlas. Options that are not used by the chosen
	method are reported once with `warn` and ignored.

	"Gather" (the default, what the first version did): every luxel shoots rays and bounces are gathered from the luxels the rays hit, pass after pass. Simple, noisy-free enough, the slowest
	  rays = 32            sky / bounce rays per luxel and pass          bounces = 2   passes of bounced light (0 = sun + sky only)
	  sunSamples = 4       shadow rays per luxel for the sun             sunAngle = 1.5   the sun's size in degrees (0 = hard shadows)

	"Source" (vrad): direct light and sky per luxel (supersampled luxels, soft sun), bounces by PATCH RADIOSITY: patches of `chop` x `chop` luxels average the light of their luxels, send it to
	  each other through transfers until it stops changing (`bounces` up to 100), and the light they gained is interpolated back onto the luxels. Smooth bleeding, cheap many bounces.
	  bounces = 100        the most bounces                              threshold = 0.005   stop when a bounce changes the light by less than this share
	  chop = 4             luxels per patch side (vrad: -chop)           extra = true   supersampled luxels (2 x 2 sun samples; vrad: -noextra turns it off)
	  extrasky = 1         multiplies the 32 sky rays (vrad: -extrasky; 16 = "-final")      softsun = 1.5   the sun's size in degrees (vrad: -softsun; 0 = hard)
	  maxPatches = 2000    the patches get coarser when there would be more than this (the transfers cost about maxPatches^2 / 2 rays at most)
	  interpolation = "Bilinear" | "Nearest"   the patch light between patch centres, or flat per patch

	"Quake2" (qrad3 / ArghRad): coarse luxels, hard shadows, patch radiosity with a fixed number of bounces and 8 bit LINEAR lightmaps: the light is raised to `minLight` (plus a little noise),
	  clamped to `maxLight` keeping the hue, scaled by `lightScale`, and stored in 255 linear steps (so dark areas band like in Quake 2), with a range of 0 .. `overbright`.
	  Defaults: texelsPerUnit 1 (big luxels), maxChartAngle 20 (a chart is about one flat face), the sun is a point (no penumbra), `skyRays` 16.
	  bounces = 8          qrad: -bounce                                 chop = 4   luxels per patch side (qrad: -chop 64 on 16 unit luxels)
	  extra = false        qrad: -extra (the centre and four corners at 0.25 of a luxel, averaged)
	  lightScale = 1       qrad: -scale        ambient = 0   added light (qrad: -ambient)     minLight = 0   (qrad: _minlight)    maxLight = 1.53   (qrad: -maxlight 196 of 128)
	  softsun = 0          the sun's size in degrees: 0 = hard shadows (qrad), 1 .. 3 = a soft edge (needs `sunSamples`, 32 by default as soon as softsun > 0; the penumbra is noisy with few)
	  overbright = 2       the atlas range (a byte of 255 = 2.0: like Quake 2's 2x lightmaps)   skyRays = 16   sky rays per luxel      maxPatches, interpolation as in "Source"

	"Hybrid" (the old and the new together): the patches of "Source" solve the long range multi-bounce light cheaply, then every luxel does a FINAL GATHER: its rays read the total light of the
	  patches they hit (not just direct light), which puts the contact detail of Gather (colour right next to a wall) on top of the smooth multi-bounce energy of the patches.
	  bounces = 8, threshold = 0.005, chop = 8, extra = true, extrasky = 1, softsun = 1.5, maxPatches = 2000 as in "Source";  finalGather = 32   rays per luxel in the final gather

	Options of every method (all optional)
	  texelsPerUnit        luxels per world unit (the atlas gets as big as needed, up to maxSize). Default 4 ("Quake2": 1)
	  maxSize = 2048       side of the atlas in luxels at most (4096 at most; memory is about 80 bytes per luxel while baking, 4 more with the patch methods)
	  bias = 0.01          how far the rays start in front of a surface (world units)
	  maxChartAngle = 40   degrees between the normals of triangles that may share a chart ("Quake2": 20)
	  smooth = 0           blur radius in luxels for the sky and bounce light (0 = off; 1 .. 3 takes the grain of the rays away; the sun's shadows stay sharp, and the blur
	                       never crosses a corner or the border of a chart). The cheap answer to noise: more rays (rays / skyRays / extrasky / finalGather) cost much more
	  shadows = nil        also bake the shadow map of the static models (world:bake) so that MOVING models are shadowed by the scenery: nil = only when there is none yet,
	                       true = always (again), false = never. shadowResolution = the resolution of that map (default 4096, see world:bake)
	  sunShadows = "Map"   where the shadows of the SUN come from. "Map": the lightmap keeps the sun's light WITHOUT shadows (the sky and the bounces do see the shadows: a lit wall still
	                       bounces light and the shadowed floor still gets only sky light) and the sun's shadows come from the baked shadow map (world:bake, made together with the lightmap), the
	                       same map that shadows the moving models: one softness (environment.bakedSoftness) for everything, the shadow colour follows the light (environment.shadowTint).
	                       "Lightmap": the old way, the shadows are baked into the lightmap (shadowSmooth / softsun / sunAngle soften them; moving models are shadowed by the map alone).
	                       Needs the shadow map: with shadows = false and no shadow map yet it falls back to "Lightmap". With "Map" shadowSmooth is not used
	  shadowSmooth = 0     the same for the SUN's light: blurs the edges of its shadows (0 = off; 1 .. 3 turns the fuzzy, noisy edge of a dense lightmap into a clean soft one;
	                       the bigger, the wider the penumbra. A real penumbra from a big sun (sunAngle / softsun) is wider the further the shadow is from its caster, this one is the same everywhere)
	  onProgress           function(fraction) called now and then

	Examples
	  world:bakeLightmaps(renderer, { method = "Source", extrasky = 4 })
	  world:bakeLightmaps(renderer, { method = "Quake2", extra = true, minLight = 0.15 })
	  world:bakeLightmaps(renderer, { method = "Hybrid", bounces = 12, finalGather = 64 })

	Speed (Luau does very roughly a million rays per second): "Gather" about sunSamples + rays * (bounces + 1) rays per luxel; "Source" / "Quake2": the direct light per luxel (sun samples
	+ sky rays, no more per bounce) plus about maxPatches^2 / 4 visibility rays once; "Hybrid": that plus finalGather rays per luxel. Fewer rays / luxels for a preview. The job can be
	stepped in small slices, so the program stays responsive.

]]

const Model = require("./entities/model")
const Sun = require("./entities/sun")
const Environment = require("./entities/environment")
const Raycast = require("./raycast")
const Shadows = require("./shadows")
const Skybox = require("./skybox")

const VERTEX = 32 -- bytes per vertex of the world buffer: position (3 x f32), normal (3), uv = atlas position (2)
const PAD = 2 -- luxels around every chart
const DILATE = 3 -- how far chart edges are spread outwards

-- Every method has the same common fields (texelsPerUnit, maxSize, bias, maxChartAngle, onProgress) and options of its own (written out per type: unions of intersections do not
-- check well). Four methods (`method`); every one has options of its own (see the header). `method` left out = "Gather".
export type GatherOptions = {
	texelsPerUnit: number?,
	maxSize: number?,
	bias: number?,
	maxChartAngle: number?,
	smooth: number?,
	shadowSmooth: number?,
	shadows: boolean?,
	shadowResolution: number?,
	sunShadows: ("Map" | "Lightmap")?,
	onProgress: ((number) -> ())?,
	method: "Gather"?,
	rays: number?,
	bounces: number?,
	sunSamples: number?,
	sunAngle: number?,
}

export type SourceOptions = {
	texelsPerUnit: number?,
	maxSize: number?,
	bias: number?,
	maxChartAngle: number?,
	smooth: number?,
	shadowSmooth: number?,
	shadows: boolean?,
	shadowResolution: number?,
	sunShadows: ("Map" | "Lightmap")?,
	onProgress: ((number) -> ())?,
	method: "Source",
	bounces: number?,
	threshold: number?,
	chop: number?,
	extra: boolean?,
	extrasky: number?,
	softsun: number?,
	maxPatches: number?,
	interpolation: "Bilinear" | "Nearest"?,
}

export type Quake2Options = {
	texelsPerUnit: number?,
	maxSize: number?,
	bias: number?,
	maxChartAngle: number?,
	smooth: number?,
	shadowSmooth: number?,
	shadows: boolean?,
	shadowResolution: number?,
	sunShadows: ("Map" | "Lightmap")?,
	onProgress: ((number) -> ())?,
	method: "Quake2",
	softsun: number?,
	sunSamples: number?,
	bounces: number?,
	chop: number?,
	extra: boolean?,
	lightScale: number?,
	ambient: number?,
	minLight: number?,
	maxLight: number?,
	overbright: number?,
	skyRays: number?,
	maxPatches: number?,
	interpolation: "Bilinear" | "Nearest"?,
}

export type HybridOptions = {
	texelsPerUnit: number?,
	maxSize: number?,
	bias: number?,
	maxChartAngle: number?,
	smooth: number?,
	shadowSmooth: number?,
	shadows: boolean?,
	shadowResolution: number?,
	sunShadows: ("Map" | "Lightmap")?,
	onProgress: ((number) -> ())?,
	method: "Hybrid",
	bounces: number?,
	threshold: number?,
	chop: number?,
	extra: boolean?,
	extrasky: number?,
	softsun: number?,
	finalGather: number?,
	maxPatches: number?,
}

export type Options = GatherOptions | SourceOptions | Quake2Options | HybridOptions

export type Job = {
	done: boolean,
	ok: boolean,
	message: string?,
	progress: number,
	step: (Job, number?) -> boolean,
	cancel: (Job) -> (),
	_co: thread?,
	_budget: number,
	_slice: number,
}

type ChartGrid =
	{ ox: number, oy: number, cw: number, chh: number, gw: number, gh: number, cells: { [number]: number } }

type Config = {
	method: string,
	density: number,
	maxSize: number,
	bias: number,
	cosLimit: number,
	subs: { { number } }, -- sub-sample offsets inside a luxel for the sun (one entry {0, 0} = no supersampling)
	sunSamples: number, -- shadow rays per luxel in all
	sunRadius: number, -- tan(half the sun's angle)
	skyRays: number,
	indirect: "Gather" | "Patches" | "Hybrid",
	bounces: number,
	threshold: number, -- patch radiosity stops when a bounce changes the light by less than this share
	chop: number, -- patch size in luxels
	maxPatches: number,
	smooth: number, -- blur radius of the sky / bounce light in luxels (0 = off)
	shadowSmooth: number, -- blur radius of the sun's light (its shadows) in luxels (0 = off)
	sunShadows: "Map" | "Lightmap", -- see the option
	interpolation: "Bilinear" | "Nearest",
	finalGather: number, -- Hybrid: rays per luxel
	encoding: "Sqrt" | "Linear8",
	overbright: number,
	lightScale: number,
	ambient: number,
	minLight: number,
	maxLight: number,
}

type Entry = { model: any, original: any, cframe: any, size: vector }
type State = { renderer: any, ctx: any, texture: any, scale: number, entries: { [any]: Entry }, warned: boolean }

const module = {}

const states: { [any]: State } = setmetatable({}, { __mode = "k" }) :: any

--------------------------------------------------------------------------
-- small helpers
--------------------------------------------------------------------------

const function nextPowerOfTwo(n: number): number
	local p = 16
	while p < n do
		p *= 2
	end
	return p
end

-- A tangent frame around a unit normal.
const function frame(n: vector): (vector, vector)
	const helper = if math.abs(n.x) > 0.9 then vector.create(0, 1, 0) else vector.create(1, 0, 0)
	const t = vector.normalize(vector.cross(helper, n))
	return t, vector.cross(n, t)
end

--------------------------------------------------------------------------
-- options: every method is a set of defaults for the same parts (direct light, sky, indirect solver, encoding)
--------------------------------------------------------------------------

const COMMON_KEYS: { [string]: boolean } = {
	method = true,
	texelsPerUnit = true,
	maxSize = true,
	bias = true,
	maxChartAngle = true,
	smooth = true,
	shadowSmooth = true,
	shadows = true,
	shadowResolution = true,
	sunShadows = true,
	onProgress = true,
}
const METHOD_KEYS: { [string]: { [string]: boolean } } = {
	Gather = { rays = true, bounces = true, sunSamples = true, sunAngle = true },
	Source = {
		bounces = true,
		threshold = true,
		chop = true,
		extra = true,
		extrasky = true,
		softsun = true,
		maxPatches = true,
		interpolation = true,
	},
	Quake2 = {
		bounces = true,
		chop = true,
		extra = true,
		lightScale = true,
		ambient = true,
		minLight = true,
		maxLight = true,
		overbright = true,
		skyRays = true,
		maxPatches = true,
		interpolation = true,
		softsun = true,
		sunSamples = true,
	},
	Hybrid = {
		bounces = true,
		threshold = true,
		chop = true,
		extra = true,
		extrasky = true,
		softsun = true,
		finalGather = true,
		maxPatches = true,
	},
}

-- the sub-sample offsets (in luxels, from the luxel's centre): Source / Hybrid use 2 x 2, Quake 2's -extra uses the centre and the four corners at 0.25
const SUBS_NONE: { { number } } = { { 0, 0 } }
const SUBS_SOURCE: { { number } } = { { -0.25, -0.25 }, { 0.25, -0.25 }, { -0.25, 0.25 }, { 0.25, 0.25 } }
const SUBS_QUAKE2: { { number } } = { { 0, 0 }, { -0.25, -0.25 }, { 0.25, -0.25 }, { -0.25, 0.25 }, { 0.25, 0.25 } }

const function number(value: any, name: string, default: number, min: number, max: number): number
	if value == nil then
		return default
	end
	if type(value) ~= "number" or value ~= value then
		error(`lightmap: the option {name} must be a number (got {tostring(value)})`, 0)
	end
	return math.clamp(value, min, max)
end

const function resolve(o: any): Config
	const method: string = if o.method == nil then "Gather" else o.method
	const allowed = METHOD_KEYS[method]
	if allowed == nil then
		error(`lightmap: method must be "Gather", "Source", "Quake2" or "Hybrid" (got {tostring(o.method)})`, 0)
	end
	for key in o :: { [string]: any } do
		if not COMMON_KEYS[key] and not allowed[key] then
			warn(`vkui lightmap: the option "{tostring(key)}" is not used by the method "{method}" (ignored)`)
		end
	end
	const interpolation = if o.interpolation == nil then "Bilinear" else o.interpolation
	if interpolation ~= "Bilinear" and interpolation ~= "Nearest" then
		error(`lightmap: interpolation must be "Bilinear" or "Nearest" (got {tostring(interpolation)})`, 0)
	end
	const sunShadows = if o.sunShadows == nil then "Map" else o.sunShadows
	if sunShadows ~= "Map" and sunShadows ~= "Lightmap" then
		error(`lightmap: sunShadows must be "Map" or "Lightmap" (got {tostring(o.sunShadows)})`, 0)
	end
	const quake = method == "Quake2"
	const patches = method ~= "Gather"
	const soft = number(o.softsun, "softsun", 1.5, 0, 45) -- degrees across
	const cfg: Config = {
		method = method,
		density = math.max(number(o.texelsPerUnit, "texelsPerUnit", if quake then 1 else 4, 0.05, 1000), 0.05),
		maxSize = math.clamp(nextPowerOfTwo(number(o.maxSize, "maxSize", 2048, 64, 4096)), 64, 4096),
		bias = number(o.bias, "bias", 0.01, 0, 100),
		cosLimit = math.cos(math.rad(number(o.maxChartAngle, "maxChartAngle", if quake then 20 else 40, 1, 89))),
		subs = SUBS_NONE,
		sunSamples = 4,
		sunRadius = 0,
		skyRays = 32,
		indirect = "Gather",
		bounces = 2,
		threshold = 0,
		chop = 4,
		maxPatches = 2000,
		smooth = number(o.smooth, "smooth", 0, 0, 8),
		shadowSmooth = number(o.shadowSmooth, "shadowSmooth", 0, 0, 8),
		sunShadows = sunShadows,
		interpolation = interpolation,
		finalGather = 32,
		encoding = "Sqrt",
		overbright = 2,
		lightScale = 1,
		ambient = 0,
		minLight = 0,
		maxLight = 1.53,
	}
	if method == "Gather" then
		cfg.sunSamples = math.floor(number(o.sunSamples, "sunSamples", 4, 1, 256))
		cfg.sunRadius = math.tan(math.rad(number(o.sunAngle, "sunAngle", 1.5, 0, 45)) / 2)
		cfg.skyRays = math.floor(number(o.rays, "rays", 32, 1, 4096))
		cfg.bounces = math.floor(number(o.bounces, "bounces", 2, 0, 64))
	else
		cfg.chop = math.floor(number(o.chop, "chop", if method == "Hybrid" then 8 else 4, 1, 64))
		cfg.maxPatches = math.floor(number(o.maxPatches, "maxPatches", 2000, 16, 20000))
		cfg.indirect = if method == "Hybrid" then "Hybrid" else "Patches"
		if quake then
			-- qrad3: 8 bounces, hard shadows (-extra = 5 samples), 8 bit linear lightmaps with a hue-keeping clamp, 4 luxels per patch (64 units / 16 per luxel)
			cfg.bounces = math.floor(number(o.bounces, "bounces", 8, 0, 1000))
			cfg.subs = if o.extra == true then SUBS_QUAKE2 else SUBS_NONE
			const sun = number(o.softsun, "softsun", 0, 0, 45) -- (qrad has a point sun: 0 = hard shadows)
			cfg.sunRadius = math.tan(math.rad(sun) / 2)
			cfg.sunSamples = math.floor(number(o.sunSamples, "sunSamples", if sun > 0 then 32 else 1, 1, 1024))
			cfg.skyRays = math.floor(number(o.skyRays, "skyRays", 16, 1, 4096))
			cfg.encoding = "Linear8"
			cfg.overbright = number(o.overbright, "overbright", 2, 1, 16)
			cfg.lightScale = number(o.lightScale, "lightScale", 1, 0, 1000)
			cfg.ambient = number(o.ambient, "ambient", 0, 0, 1000)
			cfg.minLight = number(o.minLight, "minLight", 0, 0, 1000)
			cfg.maxLight = number(o.maxLight, "maxLight", 1.53, 0.01, 1000)
		else
			-- vrad: up to 100 bounces until the light stops changing, supersampled luxels, a soft sun, sky rays (-extrasky times 32)
			cfg.bounces = math.floor(number(o.bounces, "bounces", if method == "Hybrid" then 8 else 100, 0, 1000))
			cfg.threshold = number(o.threshold, "threshold", 0.005, 0, 1)
			cfg.subs = if o.extra == false then SUBS_NONE else SUBS_SOURCE
			cfg.sunSamples = 8
			cfg.sunRadius = math.tan(math.rad(soft) / 2)
			cfg.skyRays = math.floor(32 * number(o.extrasky, "extrasky", 1, 0.25, 64))
			cfg.finalGather = math.floor(number(o.finalGather, "finalGather", 32, 1, 4096))
		end
	end
	if not patches then
		cfg.interpolation = "Bilinear"
	end
	return cfg
end

const function xorshift(s: number): number
	local v = bit32.bxor(s, bit32.lshift(s, 13))
	v = bit32.bxor(v, bit32.rshift(v, 17))
	return bit32.bxor(v, bit32.lshift(v, 5))
end

--------------------------------------------------------------------------
-- unwrapping
--------------------------------------------------------------------------

type Chart = {
	tris: { number },
	ox: number,
	oy: number,
	oz: number,
	ux: number,
	uy: number,
	uz: number,
	vx: number,
	vy: number,
	vz: number,
	minU: number,
	minV: number,
	w: number,
	h: number,
	px: number,
	py: number,
}

-- Groups the triangles first .. first + count - 1 of the world buffer into charts and flattens them (the projection axes and the rectangle in world units). Returns the charts.
const function makeCharts(wbuf: buffer, first: number, count: number, cosLimit: number): { Chart }
	-- weld the vertices by position
	const weld: { [string]: number } = {}
	const vid: { number } = table.create(count * 3, 0)
	local unique = 0
	for i = 0, count * 3 - 1 do
		const o = (first * 3 + i) * VERTEX
		const key = string.format(
			"%d,%d,%d",
			math.floor(buffer.readf32(wbuf, o) * 1000 + 0.5),
			math.floor(buffer.readf32(wbuf, o + 4) * 1000 + 0.5),
			math.floor(buffer.readf32(wbuf, o + 8) * 1000 + 0.5)
		)
		local id = weld[key]
		if id == nil then
			unique += 1
			id = unique
			weld[key] = id
		end
		vid[i + 1] = id
	end
	-- face normals (unit; zero for a degenerate triangle) and the neighbours across shared edges
	const nx: { number } = table.create(count, 0)
	const ny: { number } = table.create(count, 0)
	const nz: { number } = table.create(count, 0)
	for t = 0, count - 1 do
		const o = (first + t) * 3 * VERTEX
		const ax, ay, az = buffer.readf32(wbuf, o), buffer.readf32(wbuf, o + 4), buffer.readf32(wbuf, o + 8)
		const e1x, e1y, e1z =
			buffer.readf32(wbuf, o + VERTEX) - ax,
			buffer.readf32(wbuf, o + VERTEX + 4) - ay,
			buffer.readf32(wbuf, o + VERTEX + 8) - az
		const e2x, e2y, e2z =
			buffer.readf32(wbuf, o + 2 * VERTEX) - ax,
			buffer.readf32(wbuf, o + 2 * VERTEX + 4) - ay,
			buffer.readf32(wbuf, o + 2 * VERTEX + 8) - az
		const cx, cy, cz = e1y * e2z - e1z * e2y, e1z * e2x - e1x * e2z, e1x * e2y - e1y * e2x
		const l = math.sqrt(cx * cx + cy * cy + cz * cz)
		if l > 1e-12 then
			nx[t + 1], ny[t + 1], nz[t + 1] = cx / l, cy / l, cz / l
		end
	end
	const edges: { [number]: number } = {}
	const adjacent: { { number } } = {}
	for t = 1, count do
		adjacent[t] = {}
	end
	const stride = unique + 1
	for t = 1, count do
		for k = 0, 2 do
			const a, b = vid[(t - 1) * 3 + k + 1], vid[(t - 1) * 3 + (k + 1) % 3 + 1]
			const key = math.min(a, b) * stride + math.max(a, b)
			const other = edges[key]
			if other == nil then
				edges[key] = t
			elseif other ~= t then
				table.insert(adjacent[t], other)
				table.insert(adjacent[other], t)
			end
		end
	end
	-- grow charts: a triangle joins when its normal is close to the normal of the chart's first triangle
	const chartOf: { number } = table.create(count, 0)
	const charts: { Chart } = {}
	for seed = 1, count do
		if chartOf[seed] ~= 0 or (nx[seed] == 0 and ny[seed] == 0 and nz[seed] == 0) then
			continue
		end
		const sx, sy, sz = nx[seed], ny[seed], nz[seed]
		const id = #charts + 1
		const tris: { number } = { seed }
		chartOf[seed] = id
		local head = 1
		while head <= #tris do
			const a = tris[head]
			head += 1
			for _, b in adjacent[a] do
				if chartOf[b] == 0 and nx[b] * sx + ny[b] * sy + nz[b] * sz >= cosLimit then
					chartOf[b] = id
					table.insert(tris, b)
				end
			end
		end
		-- the plane of the chart: the average normal of its triangles; the axes follow the world axes where the surface is (nearly) aligned with them
		local ax, ay, az = 0.0, 0.0, 0.0
		for _, t in tris do
			ax += nx[t]
			ay += ny[t]
			az += nz[t]
		end
		const len = math.sqrt(ax * ax + ay * ay + az * az)
		const n = if len > 1e-9 then vector.create(ax / len, ay / len, az / len) else vector.create(sx, sy, sz)
		const ref = if math.abs(n.y) >= math.abs(n.x) and math.abs(n.y) >= math.abs(n.z)
			then vector.create(1, 0, 0)
			else vector.create(0, 1, 0)
		const u = vector.normalize(ref - n * vector.dot(ref, n))
		const v = vector.cross(n, u)
		-- rectangle of the chart in the plane (origin = world origin: only differences matter)
		local minU: number = math.huge
		local minV: number = math.huge
		local maxU: number = -math.huge
		local maxV: number = -math.huge
		for _, t in tris do
			for k = 0, 2 do
				const o = ((first + t - 1) * 3 + k) * VERTEX
				const p =
					vector.create(buffer.readf32(wbuf, o), buffer.readf32(wbuf, o + 4), buffer.readf32(wbuf, o + 8))
				const pu, pv = vector.dot(p, u), vector.dot(p, v)
				minU = math.min(minU, pu)
				maxU = math.max(maxU, pu)
				minV = math.min(minV, pv)
				maxV = math.max(maxV, pv)
			end
		end
		table.insert(charts, {
			tris = tris,
			ox = 0,
			oy = 0,
			oz = 0,
			ux = u.x,
			uy = u.y,
			uz = u.z,
			vx = v.x,
			vy = v.y,
			vz = v.z,
			minU = minU,
			minV = minV,
			w = maxU - minU,
			h = maxV - minV,
			px = 0,
			py = 0,
		})
	end
	return charts
end

-- Shelf packing of rectangles (sizes in luxels) into a square of `size`. Writes px / py of the charts; false when they do not fit.
type Rect = { chart: Chart, rw: number, rh: number, item: number }

const function packCharts(all: { Rect }, size: number): boolean
	const order: { number } = table.create(#all, 0)
	for i = 1, #all do
		order[i] = i
	end
	table.sort(order, function(a: number, b: number): boolean
		if all[a].rh ~= all[b].rh then
			return all[a].rh > all[b].rh
		end
		return a < b
	end)
	local x, y, shelf = 0, 0, 0
	for _, i in order do
		const r = all[i]
		if r.rw > size or r.rh > size then
			return false
		end
		if x + r.rw > size then
			y += shelf
			x, shelf = 0, 0
		end
		if y + r.rh > size then
			return false
		end
		r.chart.px, r.chart.py = x, y
		x += r.rw
		shelf = math.max(shelf, r.rh)
	end
	return true
end

--------------------------------------------------------------------------
-- the bake (runs inside a coroutine; `tick` yields when the time slice is used up)
--------------------------------------------------------------------------

type Item = { source: any, obj: Model.Model, first: number, count: number, partake: boolean, rho: { number } }

const function run(job: Job, renderer: any, sc: any, o: Options): (boolean, string?)
	const startClock = os.clock()
	if sc.sun == nil then
		return false, "the scene has no sun (set world.sun = scene.Sun.new() or world:setSun())"
	end
	const sun = Sun.from(sc.sun)
	if not sun.enabled then
		return false, "the sun is disabled"
	end
	const env = Environment.from(sc.environment)
	const ctx = Shadows.context(renderer, sc)
	if ctx == nil then
		return false, "shadows are not available on this renderer, so there is no lighting to bake into"
	end

	local lastReport = 0.0
	const function tick(fraction: number)
		job.progress = math.clamp(fraction, 0, 1)
		if os.clock() - job._slice > job._budget then
			coroutine.yield()
			job._slice = os.clock()
		end
		if o.onProgress ~= nil and job.progress - lastReport >= 0.01 then
			lastReport = job.progress
			o.onProgress(job.progress)
		end
	end

	const cfg = resolve(o)
	-- "Map": the sun's shadows come from the baked shadow map, so there has to be one (made at the end of this bake unless shadows = false)
	const mapShadows = cfg.sunShadows == "Map" and (o.shadows ~= false or Shadows.isBaked(sc))
	if cfg.sunShadows == "Map" and not mapShadows then
		warn(
			'vkui lightmap: sunShadows = "Map" needs the shadow map but shadows = false and there is none yet: the shadows of the sun are baked into the lightmap instead'
		)
	end
	if mapShadows then
		cfg.shadowSmooth = 0
	end
	const density0 = cfg.density
	const maxSize = cfg.maxSize
	const bias = cfg.bias
	const cosLimit = cfg.cosLimit
	const subs = cfg.subs
	const sunSamples = cfg.sunSamples
	const sunRadius = cfg.sunRadius
	const rayCount = cfg.skyRays
	const bounces = cfg.bounces

	-- 1. the models: occluders (visible, static, opaque enough) and the ones that get a lightmap
	const items: { Item } = {}
	local totalTris = 0
	for _, source in (sc.objects or {}) :: { any } do
		const obj = Model.from(source)
		const m: any = obj.model
		if obj.static and obj.visible and m ~= nil and m.cpu ~= nil and obj:getAlpha() >= 0.5 then
			const range = if m.lods ~= nil then m.lods[1] else { first = 0, count = m.vertexCount }
			const count = range.count // 3
			if count > 0 and obj.castShadow then
				const alpha = obj:getAlpha()
				table.insert(items, {
					source = source,
					obj = obj,
					first = totalTris,
					count = count,
					partake = obj.lightmap and m.skeleton == nil and alpha >= 0.999,
					rho = {
						math.clamp(obj.color[1] or 0.8, 0, 1),
						math.clamp(obj.color[2] or 0.8, 0, 1),
						math.clamp(obj.color[3] or 0.8, 0, 1),
					},
				})
				totalTris += count
			end
		end
	end
	if totalTris == 0 then
		return false, "nothing to bake: no visible model has static = true"
	end

	-- 2. the triangles in world space (positions, normals), one buffer for the BVH and the chart code
	const wbuf = buffer.create(totalTris * 3 * VERTEX)
	const ownerOf: { number } = table.create(totalTris, 0)
	local lox: number = math.huge
	local loy: number = math.huge
	local loz: number = math.huge
	local hix: number = -math.huge
	local hiy: number = -math.huge
	local hiz: number = -math.huge
	for index, item in items do
		const obj, m = item.obj, item.obj.model :: any
		const range = if m.lods ~= nil then m.lods[1] else { first = 0, count = m.vertexCount }
		const cpu: buffer = m.cpu
		const mat = obj:getMatrix()
		const cf, s = obj.cframe, obj.size
		const r00, r01, r02, r10, r11, r12, r20, r21, r22 =
			cf.r00, cf.r01, cf.r02, cf.r10, cf.r11, cf.r12, cf.r20, cf.r21, cf.r22
		for t = 0, item.count - 1 do
			ownerOf[item.first + t + 1] = index
			for k = 0, 2 do
				const src = (range.first + t * 3 + k) * VERTEX
				const dst = ((item.first + t) * 3 + k) * VERTEX
				const x, y, z = buffer.readf32(cpu, src), buffer.readf32(cpu, src + 4), buffer.readf32(cpu, src + 8)
				const wx = mat[1] * x + mat[5] * y + mat[9] * z + mat[13]
				const wy = mat[2] * x + mat[6] * y + mat[10] * z + mat[14]
				const wz = mat[3] * x + mat[7] * y + mat[11] * z + mat[15]
				buffer.writef32(wbuf, dst, wx)
				buffer.writef32(wbuf, dst + 4, wy)
				buffer.writef32(wbuf, dst + 8, wz)
				lox = math.min(lox, wx)
				loy = math.min(loy, wy)
				loz = math.min(loz, wz)
				hix = math.max(hix, wx)
				hiy = math.max(hiy, wy)
				hiz = math.max(hiz, wz)
				-- the normal: the inverse transpose of scale * rotation (cframe rows r.. times 1 / size)
				const mx, my, mz =
					buffer.readf32(cpu, src + 12) / s.x,
					buffer.readf32(cpu, src + 16) / s.y,
					buffer.readf32(cpu, src + 20) / s.z
				const gx, gy, gz =
					r00 * mx + r01 * my + r02 * mz, r10 * mx + r11 * my + r12 * mz, r20 * mx + r21 * my + r22 * mz
				const gl = math.sqrt(gx * gx + gy * gy + gz * gz)
				buffer.writef32(wbuf, dst + 12, if gl > 1e-12 then gx / gl else 0)
				buffer.writef32(wbuf, dst + 16, if gl > 1e-12 then gy / gl else 0)
				buffer.writef32(wbuf, dst + 20, if gl > 1e-12 then gz / gl else 0)
				buffer.writef32(wbuf, dst + 24, -1) -- not in the atlas (yet)
				buffer.writef32(wbuf, dst + 28, -1)
			end
		end
		tick(0.02 * index / #items)
	end
	const maxDistance = vector.magnitude(vector.create(hix - lox, hiy - loy, hiz - loz)) * 1.05 + 1

	-- 3. charts of every model that gets a lightmap, and the atlas they are packed into
	const allCharts: { Rect } = {}
	local partakers = 0
	for index, item in items do
		if item.partake then
			partakers += 1
			for _, chart in makeCharts(wbuf, item.first, item.count, cosLimit) do
				table.insert(allCharts, { chart = chart, rw = 0, rh = 0, item = index })
			end
		end
		tick(0.02 + 0.03 * index / #items)
	end
	if partakers == 0 then
		return false, "nothing to bake: no static model takes a lightmap (opaque, not skinned, lightmap = true)"
	end
	local density = density0
	local size = 0
	local fitted = false
	for _ = 1, 40 do
		for _, c in allCharts do
			c.rw = math.ceil(c.chart.w * density) + 1 + 2 * PAD
			c.rh = math.ceil(c.chart.h * density) + 1 + 2 * PAD
		end
		local area = 0
		for _, c in allCharts do
			area += c.rw * c.rh
		end
		local try = nextPowerOfTwo(math.ceil(math.sqrt(area / 0.7)))
		while try <= maxSize do
			if packCharts(allCharts, try) then
				size, fitted = try, true
				break
			end
			try *= 2
		end
		if fitted then
			break
		end
		density *= 0.85 -- too big for the atlas: fewer luxels per unit
	end
	if not fitted then
		return false,
			`the charts do not fit in a {maxSize}x{maxSize} atlas even at {string.format("%.3f", density)} luxels per unit`
	end
	-- 4. the atlas positions go into the world buffer (the rays read them at a hit) and into the uv buffers of the models
	const chartOf: { [number]: number } = {} -- global triangle -> its chart (only for the smoothing, which must not blur across charts)
	const needChartOf = cfg.smooth > 0 or cfg.shadowSmooth > 0
	const uv2: { [number]: buffer } = {}
	for index, item in items do
		if item.partake then
			uv2[index] = buffer.create((item.obj.model :: any).vertexCount * 8)
		end
	end
	for chartIndex, c in allCharts do
		const ch = c.chart
		const item = items[c.item]
		const m: any = item.obj.model
		const range = if m.lods ~= nil then m.lods[1] else { first = 0, count = m.vertexCount }
		const target = uv2[c.item]
		for _, t in ch.tris do
			if needChartOf then
				chartOf[item.first + t - 1] = chartIndex
			end
			for k = 0, 2 do
				const dst = ((item.first + t - 1) * 3 + k) * VERTEX
				const x, y, z = buffer.readf32(wbuf, dst), buffer.readf32(wbuf, dst + 4), buffer.readf32(wbuf, dst + 8)
				const pu = (x * ch.ux + y * ch.uy + z * ch.uz - ch.minU) * density + ch.px + PAD
				const pv = (x * ch.vx + y * ch.vy + z * ch.vz - ch.minV) * density + ch.py + PAD
				buffer.writef32(wbuf, dst + 24, pu / size)
				buffer.writef32(wbuf, dst + 28, pv / size)
				const vertex = range.first + (t - 1) * 3 + k
				buffer.writef32(target, vertex * 8, pu / size)
				buffer.writef32(target, vertex * 8 + 4, pv / size)
			end
		end
	end

	-- 5. the luxels: every texel whose centre lies in a triangle of the atlas remembers that triangle
	const triAt = buffer.create(size * size * 4)
	for index, item in items do
		if not item.partake then
			continue
		end
		for t = 0, item.count - 1 do
			const g = item.first + t
			const o3 = g * 3 * VERTEX
			const u0, v0 = buffer.readf32(wbuf, o3 + 24) * size, buffer.readf32(wbuf, o3 + 28) * size
			const u1, v1 = buffer.readf32(wbuf, o3 + VERTEX + 24) * size, buffer.readf32(wbuf, o3 + VERTEX + 28) * size
			const u2, v2 =
				buffer.readf32(wbuf, o3 + 2 * VERTEX + 24) * size, buffer.readf32(wbuf, o3 + 2 * VERTEX + 28) * size
			if u0 < 0 then
				continue -- (a triangle that was not charted: degenerate)
			end
			const det = (v1 - v2) * (u0 - u2) + (u2 - u1) * (v0 - v2)
			if math.abs(det) < 1e-9 then
				continue
			end
			const x0, x1 =
				math.max(math.floor(math.min(u0, u1, u2)), 0), math.min(math.ceil(math.max(u0, u1, u2)), size - 1)
			const y0, y1 =
				math.max(math.floor(math.min(v0, v1, v2)), 0), math.min(math.ceil(math.max(v0, v1, v2)), size - 1)
			for y = y0, y1 do
				for x = x0, x1 do
					const px, py = x + 0.5, y + 0.5
					const l0 = ((v1 - v2) * (px - u2) + (u2 - u1) * (py - v2)) / det
					const l1 = ((v2 - v0) * (px - u2) + (u0 - u2) * (py - v2)) / det
					if l0 >= 0 and l1 >= 0 and l0 + l1 <= 1 then
						buffer.writeu32(triAt, (y * size + x) * 4, g + 1)
					end
				end
			end
		end
		tick(0.05 + 0.05 * index / #items)
	end

	-- 6. the BVH over every static triangle
	const bvh = Raycast.build(wbuf, 0, totalTris)
	tick(0.12)

	-- sky: the skybox (any direction) or one ambient colour; the same factor as the lighting of the frame uses (night, ambient intensity)
	const daylight = sun:daylight()
	const night = env.nightAmbient + (1 - env.nightAmbient) * daylight
	const skyScale = night * env.ambientIntensity
	const skybox: any = sc.skybox
	const useSkybox = skybox ~= nil and Skybox.isSkybox(skybox)
	const ambient = env.ambient
	const uniformR, uniformG, uniformB = ambient[1] * skyScale, ambient[2] * skyScale, ambient[3] * skyScale
	local fallbackR, fallbackG, fallbackB = uniformR, uniformG, uniformB -- the light of a surface that has no lightmap (no light of its own), for bounces
	if useSkybox then
		const avg = (skybox :: Skybox.Skybox).average * (skybox :: Skybox.Skybox).intensity * skyScale
		fallbackR, fallbackG, fallbackB = avg.x, avg.y, avg.z
	end
	fallbackR, fallbackG, fallbackB = fallbackR * 0.5, fallbackG * 0.5, fallbackB * 0.5
	const sunDir = sun:direction()
	const sunLight = sun.intensity * daylight
	const sunR, sunG, sunB = sun.color[1] * sunLight, sun.color[2] * sunLight, sun.color[3] * sunLight
	const sunT, sunB2 = frame(sunDir)
	const hasSun = sunLight > 1e-4

	const sizeSq = size * size
	local direct = buffer.create(sizeSq * 12)
	const sunOpen = buffer.create(sizeSq * 4) -- the sun's cosine term of every luxel WITHOUT shadows (sunShadows = "Map")
	local current = buffer.create(sizeSq * 12)
	local previous = buffer.create(sizeSq * 12)

	-- the surface at a luxel, or at a sub-sample of it (ox, oy luxels from its centre): position, smooth normal, and the normal of the triangle (facing the same way) for the ray start
	const function luxel(x: number, y: number, g: number, ox: number, oy: number): (vector, vector, vector)
		const o3 = (g - 1) * 3 * VERTEX
		const u0, v0 = buffer.readf32(wbuf, o3 + 24) * size, buffer.readf32(wbuf, o3 + 28) * size
		const u1, v1 = buffer.readf32(wbuf, o3 + VERTEX + 24) * size, buffer.readf32(wbuf, o3 + VERTEX + 28) * size
		const u2, v2 =
			buffer.readf32(wbuf, o3 + 2 * VERTEX + 24) * size, buffer.readf32(wbuf, o3 + 2 * VERTEX + 28) * size
		const det = (v1 - v2) * (u0 - u2) + (u2 - u1) * (v0 - v2)
		local px, py = x + 0.5 + ox, y + 0.5 + oy
		local l0 = ((v1 - v2) * (px - u2) + (u2 - u1) * (py - v2)) / det
		local l1 = ((v2 - v0) * (px - u2) + (u0 - u2) * (py - v2)) / det
		local l2 = 1 - l0 - l1
		if l0 < 0 or l1 < 0 or l2 < 0 then
			-- the sub-sample is outside the triangle (on the plane past its edge): use the centre of the luxel instead
			px, py = x + 0.5, y + 0.5
			l0 = ((v1 - v2) * (px - u2) + (u2 - u1) * (py - v2)) / det
			l1 = ((v2 - v0) * (px - u2) + (u0 - u2) * (py - v2)) / det
			l2 = 1 - l0 - l1
		end
		const function point(k: number, off: number): vector
			const b = o3 + k * VERTEX + off
			return vector.create(buffer.readf32(wbuf, b), buffer.readf32(wbuf, b + 4), buffer.readf32(wbuf, b + 8))
		end
		const p = point(0, 0) * l0 + point(1, 0) * l1 + point(2, 0) * l2
		const face = vector.cross(point(1, 0) - point(0, 0), point(2, 0) - point(0, 0))
		local n = point(0, 12) * l0 + point(1, 12) * l1 + point(2, 12) * l2
		const nl = vector.magnitude(n)
		const fl = vector.magnitude(face)
		const fn = if fl > 1e-12 then face / fl else vector.create(0, 1, 0)
		n = if nl > 1e-6 then n / nl else fn
		return p, n, if vector.dot(fn, n) < 0 then -fn else fn
	end

	-- the luxel (index into the atlas) under a ray hit: the triangle number `tri` (1-based, in the world buffer) and the barycentric hu, hv of the hit; -1 when that triangle has no lightmap
	const neighbours = { 1, -1, size, -size, size + 1, size - 1, -size + 1, -size - 1 }
	const function hitLuxel(tri: number, hu: number, hv: number): number
		const o3 = (tri - 1) * 3 * VERTEX
		const au = buffer.readf32(wbuf, o3 + 24)
		if au < 0 then
			return -1
		end
		const w0 = 1 - hu - hv
		const hx = math.clamp(
			math.floor(
				(
					w0 * au
					+ hu * buffer.readf32(wbuf, o3 + VERTEX + 24)
					+ hv * buffer.readf32(wbuf, o3 + 2 * VERTEX + 24)
				) * size
			),
			0,
			size - 1
		)
		const hy = math.clamp(
			math.floor(
				(
					w0 * buffer.readf32(wbuf, o3 + 28)
					+ hu * buffer.readf32(wbuf, o3 + VERTEX + 28)
					+ hv * buffer.readf32(wbuf, o3 + 2 * VERTEX + 28)
				) * size
			),
			0,
			size - 1
		)
		local at = hy * size + hx
		if buffer.readu32(triAt, at * 4) == 0 then
			-- the centre of that texel is not on a surface: take a covered neighbour
			for _, off in neighbours do
				const nb = at + off
				if nb >= 0 and nb < sizeSq and buffer.readu32(triAt, nb * 4) ~= 0 then
					at = nb
					break
				end
			end
		end
		return at
	end

	-- 7. luxel passes. Pass 0 = the sun (sub-samples, soft) + the sky (rays that leave the scene) = the direct light. With indirect = "Gather" every further pass adds the light of the
	--    previous pass at the places the rays hit (bounces); with the patch methods there is only pass 0 and the patches take over below.
	const gather = cfg.indirect == "Gather"
	const passes = if gather then bounces + 1 else 1
	const passSpan = if gather then 0.86 else 0.28
	const inv32 = 1 / 4294967296
	const perSub = math.max(1, math.ceil(sunSamples / #subs))
	local counted = 0
	for pass = 0, passes - 1 do
		const bounced = pass > 0
		for y = 0, size - 1 do
			for x = 0, size - 1 do
				const idx = y * size + x
				const g = buffer.readu32(triAt, idx * 4)
				if g == 0 then
					continue
				end
				const p, n, fn = luxel(x, y, g, 0, 0)
				const start = p + fn * bias
				local s = ((idx % 4194304) * 747796405 + (idx // 4194304) * 2891336453 + pass * 12345 + 2891336453)
					% 4294967296
				if s == 0 then
					s = 1
				end
				s = xorshift(s)
				if pass == 0 then
					-- the sun: shadow rays through its disc, from every sub-sample of the luxel
					local dr, dg, db = 0.0, 0.0, 0.0
					local open = 0.0
					if hasSun then
						local acc, acc0 = 0.0, 0.0
						for _, sub in subs do
							local sp, sn, sf = p, n, fn
							if sub[1] ~= 0 or sub[2] ~= 0 then
								sp, sn, sf = luxel(x, y, g, sub[1], sub[2])
							end
							const ndl = vector.dot(sn, sunDir)
							acc0 += math.max(ndl, 0)
							if ndl > 0 then
								const origin = sp + sf * bias
								local lit = 0
								-- the samples of the sun's disc: a spiral (golden angle, equal areas) with a random turn per luxel, much less grain than independent random points
								s = xorshift(s)
								const turn = s * inv32 * 6.283185307
								for i = 0, perSub - 1 do
									s = xorshift(s)
									const a = turn + i * 2.399963
									const r = math.sqrt((i + s * inv32) / perSub) * sunRadius
									const d =
										vector.normalize(sunDir + sunT * (math.cos(a) * r) + sunB2 * (math.sin(a) * r))
									const hit = Raycast.intersect(
										bvh,
										wbuf,
										origin.x,
										origin.y,
										origin.z,
										d.x,
										d.y,
										d.z,
										maxDistance,
										true,
										false,
										true
									)
									if hit == nil then
										lit += 1
									end
								end
								acc += ndl * lit / perSub
							end
						end
						const k = acc / #subs
						dr, dg, db = sunR * k, sunG * k, sunB * k
						open = acc0 / #subs
					end
					buffer.writef32(sunOpen, idx * 4, open)
					buffer.writef32(direct, idx * 12, dr)
					buffer.writef32(direct, idx * 12 + 4, dg)
					buffer.writef32(direct, idx * 12 + 8, db)
				end
				-- the sky and the bounces: cosine-weighted rays (stratified over the hemisphere)
				const t, b = frame(n)
				const side = math.max(math.floor(math.sqrt(rayCount) + 0.5), 1)
				const total = side * side
				local ar, ag, ab = 0.0, 0.0, 0.0
				for i = 0, total - 1 do
					s = xorshift(s)
					const r1 = ((i % side) + s * inv32) / side
					s = xorshift(s)
					const r2 = ((i // side) + s * inv32) / side
					const phi = 6.283185307 * r1
					const rr = math.sqrt(r2)
					const d = t * (math.cos(phi) * rr) + b * (math.sin(phi) * rr) + n * math.sqrt(1 - r2)
					local hitT: number? = nil
					local tri: number? = nil
					local hu: number? = nil
					local hv: number? = nil
					if bounced then
						hitT, tri, hu, hv = Raycast.intersect(
							bvh,
							wbuf,
							start.x,
							start.y,
							start.z,
							d.x,
							d.y,
							d.z,
							maxDistance,
							true,
							false,
							false
						)
					else
						hitT, tri = Raycast.intersect(
							bvh,
							wbuf,
							start.x,
							start.y,
							start.z,
							d.x,
							d.y,
							d.z,
							maxDistance,
							true,
							false,
							true
						)
					end
					if hitT == nil then
						if useSkybox then
							const sr, sg, sb = (skybox :: Skybox.Skybox):sample(d)
							ar += sr * skyScale
							ag += sg * skyScale
							ab += sb * skyScale
						else
							ar += uniformR
							ag += uniformG
							ab += uniformB
						end
					elseif bounced and tri ~= nil and hu ~= nil and hv ~= nil then
						const owner = items[ownerOf[tri]]
						const at = hitLuxel(tri, hu, hv)
						if at < 0 then
							ar += owner.rho[1] * fallbackR
							ag += owner.rho[2] * fallbackG
							ab += owner.rho[3] * fallbackB
						else
							ar += owner.rho[1] * buffer.readf32(previous, at * 12)
							ag += owner.rho[2] * buffer.readf32(previous, at * 12 + 4)
							ab += owner.rho[3] * buffer.readf32(previous, at * 12 + 8)
						end
					end
					-- (anyHit rays of pass 0: a hit = no sky and no bounce, nothing to add)
				end
				buffer.writef32(current, idx * 12, buffer.readf32(direct, idx * 12) + ar / total)
				buffer.writef32(current, idx * 12 + 4, buffer.readf32(direct, idx * 12 + 4) + ag / total)
				buffer.writef32(current, idx * 12 + 8, buffer.readf32(direct, idx * 12 + 8) + ab / total)
				counted += 1
				if counted % 64 == 0 then
					tick(0.12 + passSpan * (pass + (y * size + x) / sizeSq) / passes)
				end
			end
		end
		const swap = previous
		previous = current
		current = swap
	end
	-- `previous` holds the last pass now: sun + sky (+ the bounces of the gather)
	const final = previous

	-- 7b. patch radiosity (Source, Quake2, Hybrid). Patches are blocks of `chop` x `chop` luxels in a chart; every patch averages the direct light of its luxels, patches exchange light
	--     through transfers (a form factor and one visibility ray per pair of patches that face each other), the exchange is repeated for every bounce, and the light a patch gained from
	--     the others goes back to the luxels: interpolated between the patches (Source, Quake2), or read by the rays of a final gather (Hybrid).
	local patchInfo = ""
	if cfg.indirect ~= "Gather" then
		-- a. the size of the patches: coarser when there would be more than maxPatches
		local chop = cfg.chop
		const function countCells(c: number): number
			local count = 0
			for _, rc in allCharts do
				const ox, oy = rc.chart.px + PAD, rc.chart.py + PAD
				const cw, chh = rc.rw - 2 * PAD, rc.rh - 2 * PAD
				const gw = math.ceil(cw / c)
				const seen: { [number]: boolean } = {}
				for y = 0, chh - 1 do
					const row = ((oy + y) * size + ox) * 4
					for x = 0, cw - 1 do
						if buffer.readu32(triAt, row + x * 4) ~= 0 then
							const key = (y // c) * gw + x // c
							if not seen[key] then
								seen[key] = true
								count += 1
							end
						end
					end
				end
				tick(0.4)
			end
			return count
		end
		while chop < 256 and countCells(chop) > cfg.maxPatches do
			chop = math.max(chop + 1, math.ceil(chop * 1.25))
		end

		-- b. the patches: position, normal, area, colour (reflectivity) and the direct light (averaged over their luxels)
		const grids: { ChartGrid } = {}
		const patchOf = buffer.create(sizeSq * 4) -- the patch of every luxel (0 = none)
		const pX: { number } = {}
		const pY: { number } = {}
		const pZ: { number } = {}
		const nX: { number } = {}
		const nY: { number } = {}
		const nZ: { number } = {}
		const cnt: { number } = {}
		const dR: { number } = {}
		const dG: { number } = {}
		const dB: { number } = {}
		const rhoR: { number } = {}
		const rhoG: { number } = {}
		const rhoB: { number } = {}
		local P = 0
		for ci, rc in allCharts do
			const ox, oy = rc.chart.px + PAD, rc.chart.py + PAD
			const cw, chh = rc.rw - 2 * PAD, rc.rh - 2 * PAD
			const gw, gh = math.ceil(cw / chop), math.ceil(chh / chop)
			const cells: { [number]: number } = {}
			table.insert(grids, { ox = ox, oy = oy, cw = cw, chh = chh, gw = gw, gh = gh, cells = cells })
			for y = 0, chh - 1 do
				for x = 0, cw - 1 do
					const idx = (oy + y) * size + ox + x
					const g = buffer.readu32(triAt, idx * 4)
					if g ~= 0 then
						const key = (y // chop) * gw + x // chop
						local id = cells[key]
						if id == nil then
							P += 1
							id = P
							cells[key] = P
							pX[P], pY[P], pZ[P], nX[P], nY[P], nZ[P], cnt[P] = 0, 0, 0, 0, 0, 0, 0
							dR[P], dG[P], dB[P] = 0, 0, 0
							const owner = items[ownerOf[g]]
							rhoR[P], rhoG[P], rhoB[P] = owner.rho[1], owner.rho[2], owner.rho[3]
						end
						const p, n = luxel(ox + x, oy + y, g, 0, 0)
						pX[id] += p.x
						pY[id] += p.y
						pZ[id] += p.z
						nX[id] += n.x
						nY[id] += n.y
						nZ[id] += n.z
						cnt[id] += 1
						dR[id] += buffer.readf32(final, idx * 12)
						dG[id] += buffer.readf32(final, idx * 12 + 4)
						dB[id] += buffer.readf32(final, idx * 12 + 8)
						buffer.writeu32(patchOf, idx * 4, id)
					end
				end
				if y % 8 == 0 then
					tick(0.4 + 0.05 * ci / #allCharts)
				end
			end
		end
		const area: { number } = table.create(P, 0)
		local totalDirect = 0.0
		for i = 1, P do
			const c = cnt[i]
			pX[i] /= c
			pY[i] /= c
			pZ[i] /= c
			const nl = math.sqrt(nX[i] * nX[i] + nY[i] * nY[i] + nZ[i] * nZ[i])
			if nl > 1e-9 then
				nX[i] /= nl
				nY[i] /= nl
				nZ[i] /= nl
			else
				nX[i], nY[i], nZ[i] = 0, 1, 0
			end
			dR[i] /= c
			dG[i] /= c
			dB[i] /= c
			totalDirect += dR[i] + dG[i] + dB[i]
			area[i] = c / (density * density)
		end

		-- c. the transfers: every pair of patches that face each other, with a form factor each way (reciprocal) and one ray for the visibility. Stored as records
		--    (i, j, F(i from j), F(j from i)) of 16 bytes.
		local coo = buffer.create(16 * 65536)
		local cooCap = 65536
		local pairCount = 0
		const rowSum: { number } = table.create(P, 0)
		const bias2 = bias * 2
		const pi = math.pi
		for i = 1, P - 1 do
			const ix, iy, iz = pX[i], pY[i], pZ[i]
			const inx, iny, inz = nX[i], nY[i], nZ[i]
			const ai = area[i]
			const sx0, sy0, sz0 = ix + inx * bias2, iy + iny * bias2, iz + inz * bias2
			for j = i + 1, P do
				const dx, dy, dz = pX[j] - ix, pY[j] - iy, pZ[j] - iz
				const r2 = dx * dx + dy * dy + dz * dz
				if r2 > 1e-10 then
					const inv = 1 / math.sqrt(r2)
					const ci = (inx * dx + iny * dy + inz * dz) * inv
					if ci > 1e-3 then
						const cj = -(nX[j] * dx + nY[j] * dy + nZ[j] * dz) * inv
						if cj > 1e-3 then
							const cc = ci * cj
							const aj = area[j]
							const fij = cc * aj / (pi * r2 + aj) -- the share of i's hemisphere that j fills
							const fji = cc * ai / (pi * r2 + ai)
							if fij + fji > 1e-6 then
								const tx, ty, tz =
									pX[j] + nX[j] * bias2 - sx0,
									pY[j] + nY[j] * bias2 - sy0,
									pZ[j] + nZ[j] * bias2 - sz0
								const dist = math.sqrt(tx * tx + ty * ty + tz * tz)
								if
									dist > 1e-6
									and Raycast.intersect(
											bvh,
											wbuf,
											sx0,
											sy0,
											sz0,
											tx / dist,
											ty / dist,
											tz / dist,
											dist,
											true,
											false,
											true
										)
										== nil
								then
									if pairCount >= cooCap then
										const bigger = buffer.create(cooCap * 2 * 16)
										buffer.copy(bigger, 0, coo, 0, pairCount * 16)
										coo = bigger
										cooCap *= 2
									end
									const rec = pairCount * 16
									buffer.writeu32(coo, rec, i)
									buffer.writeu32(coo, rec + 4, j)
									buffer.writef32(coo, rec + 8, fij)
									buffer.writef32(coo, rec + 12, fji)
									pairCount += 1
									rowSum[i] += fij
									rowSum[j] += fji
								end
							end
						end
					end
				end
			end
			if i % 4 == 0 then
				const done = 1 - (1 - i / P) * (1 - i / P) -- (the rows get shorter)
				tick(0.45 + 0.35 * done)
			end
		end

		-- d. the bounces: light(k+1) = direct + the light the other patches send (their light times their colour); every pass is one more bounce
		const keep: { number } = table.create(P, 1) -- a patch cannot receive more than all the light it sees
		for i = 1, P do
			if rowSum[i] > 1 then
				keep[i] = 1 / rowSum[i]
			end
		end
		local curR, curG, curB = table.clone(dR), table.clone(dG), table.clone(dB)
		local newR: { number } = table.create(P, 0)
		local newG: { number } = table.create(P, 0)
		local newB: { number } = table.create(P, 0)
		local iterations = 0
		for b = 1, bounces do
			for i = 1, P do
				newR[i], newG[i], newB[i] = dR[i], dG[i], dB[i]
			end
			for k = 0, pairCount - 1 do
				const rec = k * 16
				const i, j = buffer.readu32(coo, rec), buffer.readu32(coo, rec + 4)
				const fij, fji = buffer.readf32(coo, rec + 8) * keep[i], buffer.readf32(coo, rec + 12) * keep[j]
				newR[i] += fij * rhoR[j] * curR[j]
				newG[i] += fij * rhoG[j] * curG[j]
				newB[i] += fij * rhoB[j] * curB[j]
				newR[j] += fji * rhoR[i] * curR[i]
				newG[j] += fji * rhoG[i] * curG[i]
				newB[j] += fji * rhoB[i] * curB[i]
				if k % 16384 == 0 then
					tick(0.8 + 0.05 * (b - 1 + k / math.max(pairCount, 1)) / bounces)
				end
			end
			local change = 0.0
			for i = 1, P do
				change += math.abs(newR[i] - curR[i]) + math.abs(newG[i] - curG[i]) + math.abs(newB[i] - curB[i])
			end
			curR, newR = newR, curR
			curG, newG = newG, curG
			curB, newB = newB, curB
			iterations = b
			if cfg.threshold > 0 and change <= cfg.threshold * math.max(totalDirect, 1e-9) then
				break -- the light has settled
			end
		end

		-- e. back to the luxels
		if cfg.indirect == "Patches" then
			-- the light a patch gained from the others, interpolated between the centres of the patches of the chart (bilinear) or flat per patch
			for _, gr in grids do
				const gw, gh, cells = gr.gw, gr.gh, gr.cells
				for y = 0, gr.chh - 1 do
					for x = 0, gr.cw - 1 do
						const idx = (gr.oy + y) * size + gr.ox + x
						if buffer.readu32(triAt, idx * 4) ~= 0 then
							const own = buffer.readu32(patchOf, idx * 4)
							local wsum, ar, ag, ab = 0.0, 0.0, 0.0, 0.0
							if cfg.interpolation == "Bilinear" then
								const fx, fy = (x + 0.5) / chop - 0.5, (y + 0.5) / chop - 0.5
								const cx0, cy0 = math.floor(fx), math.floor(fy)
								const tx, ty = fx - cx0, fy - cy0
								for dyy = 0, 1 do
									for dxx = 0, 1 do
										const cx, cy = cx0 + dxx, cy0 + dyy
										if cx >= 0 and cx < gw and cy >= 0 and cy < gh then
											const id = cells[cy * gw + cx]
											if id ~= nil then
												const w = (if dxx == 0 then 1 - tx else tx)
													* (if dyy == 0 then 1 - ty else ty)
												wsum += w
												ar += w * (curR[id] - dR[id])
												ag += w * (curG[id] - dG[id])
												ab += w * (curB[id] - dB[id])
											end
										end
									end
								end
							end
							if wsum > 1e-6 then
								ar, ag, ab = ar / wsum, ag / wsum, ab / wsum
							elseif own ~= 0 then
								ar, ag, ab = curR[own] - dR[own], curG[own] - dG[own], curB[own] - dB[own]
							end
							buffer.writef32(final, idx * 12, buffer.readf32(final, idx * 12) + ar)
							buffer.writef32(final, idx * 12 + 4, buffer.readf32(final, idx * 12 + 4) + ag)
							buffer.writef32(final, idx * 12 + 8, buffer.readf32(final, idx * 12 + 8) + ab)
						end
					end
					if y % 8 == 0 then
						tick(0.86)
					end
				end
			end
		else
			-- Hybrid: a final gather. Every luxel shoots cosine rays; a ray that hits a surface brings the TOTAL light of the patch it hit (direct + all bounces) times its colour
			const total = math.max(cfg.finalGather, 1)
			const side = math.max(math.floor(math.sqrt(total) + 0.5), 1)
			const rays = side * side
			local done = 0
			for y = 0, size - 1 do
				for x = 0, size - 1 do
					const idx = y * size + x
					const g = buffer.readu32(triAt, idx * 4)
					if g == 0 then
						continue
					end
					const p, n, fn = luxel(x, y, g, 0, 0)
					const start = p + fn * bias
					const t, b = frame(n)
					local s = ((idx % 4194304) * 747796405 + (idx // 4194304) * 2891336453 + 99991) % 4294967296
					if s == 0 then
						s = 1
					end
					s = xorshift(s)
					local ar, ag, ab = 0.0, 0.0, 0.0
					for i = 0, rays - 1 do
						s = xorshift(s)
						const r1 = ((i % side) + s * inv32) / side
						s = xorshift(s)
						const r2 = ((i // side) + s * inv32) / side
						const phi = 6.283185307 * r1
						const rr = math.sqrt(r2)
						const d = t * (math.cos(phi) * rr) + b * (math.sin(phi) * rr) + n * math.sqrt(1 - r2)
						const hitT, tri, hu, hv = Raycast.intersect(
							bvh,
							wbuf,
							start.x,
							start.y,
							start.z,
							d.x,
							d.y,
							d.z,
							maxDistance,
							true,
							false,
							false
						)
						if hitT ~= nil and tri ~= nil and hu ~= nil and hv ~= nil then
							const at = hitLuxel(tri, hu, hv)
							const id = if at >= 0 then buffer.readu32(patchOf, at * 4) else 0
							if id ~= 0 then
								ar += rhoR[id] * curR[id]
								ag += rhoG[id] * curG[id]
								ab += rhoB[id] * curB[id]
							else
								const owner = items[ownerOf[tri]]
								ar += owner.rho[1] * fallbackR
								ag += owner.rho[2] * fallbackG
								ab += owner.rho[3] * fallbackB
							end
						end
					end
					buffer.writef32(final, idx * 12, buffer.readf32(final, idx * 12) + ar / rays)
					buffer.writef32(final, idx * 12 + 4, buffer.readf32(final, idx * 12 + 4) + ag / rays)
					buffer.writef32(final, idx * 12 + 8, buffer.readf32(final, idx * 12 + 8) + ab / rays)
					done += 1
					if done % 64 == 0 then
						tick(0.85 + 0.12 * (y * size + x) / sizeSq)
					end
				end
			end
		end
		patchInfo = `; {P} patches of {chop}x{chop} luxels, {pairCount} transfers, {iterations} bounce(s)`
	end

	-- 7c. smoothing: tent filters over the luxels, only between luxels of the same chart whose normals agree (no light leaks around a corner or into another face of the atlas).
	--     `smooth` blurs the sky and bounce light (final - sun), which takes the grain of the rays away; `shadowSmooth` blurs the sun's light, which softens the edges of its shadows.
	if cfg.smooth > 0 or cfg.shadowSmooth > 0 then
		const nrm = buffer.create(sizeSq * 4) -- the normal of every luxel's triangle, 3 x i8
		const chartAt = buffer.create(sizeSq * 4) -- its chart
		for idx = 0, sizeSq - 1 do
			const g = buffer.readu32(triAt, idx * 4)
			if g ~= 0 then
				const at = (g - 1) * 3 * VERTEX + 12
				buffer.writei8(nrm, idx * 4, math.floor(buffer.readf32(wbuf, at) * 127 + 0.5))
				buffer.writei8(nrm, idx * 4 + 1, math.floor(buffer.readf32(wbuf, at + 4) * 127 + 0.5))
				buffer.writei8(nrm, idx * 4 + 2, math.floor(buffer.readf32(wbuf, at + 8) * 127 + 0.5))
				buffer.writeu32(chartAt, idx * 4, chartOf[g - 1] or 0)
				buffer.writef32(current, idx * 12, buffer.readf32(final, idx * 12) - buffer.readf32(direct, idx * 12))
				buffer.writef32(
					current,
					idx * 12 + 4,
					buffer.readf32(final, idx * 12 + 4) - buffer.readf32(direct, idx * 12 + 4)
				)
				buffer.writef32(
					current,
					idx * 12 + 8,
					buffer.readf32(final, idx * 12 + 8) - buffer.readf32(direct, idx * 12 + 8)
				)
			end
		end
		const scratch = buffer.create(sizeSq * 12)
		const blurSteps = (if cfg.smooth > 0 then 2 else 0) + (if cfg.shadowSmooth > 0 then 2 else 0)
		local blurDone = 0
		const function blur(src: buffer, dst: buffer, vertical: boolean, radius: number)
			const taps = math.ceil(radius)
			const falloff = 1 / (radius + 1)
			const step = if vertical then size else 1
			for y = 0, size - 1 do
				for x = 0, size - 1 do
					const idx = y * size + x
					if buffer.readu32(triAt, idx * 4) ~= 0 then
						const nx, ny, nz =
							buffer.readi8(nrm, idx * 4),
							buffer.readi8(nrm, idx * 4 + 1),
							buffer.readi8(nrm, idx * 4 + 2)
						const chart = buffer.readu32(chartAt, idx * 4)
						const here = if vertical then y else x
						local wsum, ar, ag, ab = 0.0, 0.0, 0.0, 0.0
						for d = -taps, taps do
							const c = here + d
							if c >= 0 and c < size then
								const nb = idx + d * step
								if buffer.readu32(triAt, nb * 4) ~= 0 and buffer.readu32(chartAt, nb * 4) == chart then
									const same = (
										nx * buffer.readi8(nrm, nb * 4)
										+ ny * buffer.readi8(nrm, nb * 4 + 1)
										+ nz * buffer.readi8(nrm, nb * 4 + 2)
									) / 16129
									if same >= 0.8 then
										const w = 1 - math.abs(d) * falloff
										wsum += w
										ar += w * buffer.readf32(src, nb * 12)
										ag += w * buffer.readf32(src, nb * 12 + 4)
										ab += w * buffer.readf32(src, nb * 12 + 8)
									end
								end
							end
						end
						buffer.writef32(dst, idx * 12, ar / wsum)
						buffer.writef32(dst, idx * 12 + 4, ag / wsum)
						buffer.writef32(dst, idx * 12 + 8, ab / wsum)
					end
				end
				tick(0.965 + 0.01 * (blurDone + y / size) / blurSteps)
			end
			blurDone += 1
		end
		if cfg.smooth > 0 then
			blur(current, scratch, false, cfg.smooth)
			blur(scratch, current, true, cfg.smooth)
		end
		if cfg.shadowSmooth > 0 then
			blur(direct, scratch, false, cfg.shadowSmooth)
			blur(scratch, direct, true, cfg.shadowSmooth) -- (the sun's share of the light that goes into the atlas follows the blurred sun)
		end
		for idx = 0, sizeSq - 1 do
			if buffer.readu32(triAt, idx * 4) ~= 0 then
				buffer.writef32(final, idx * 12, buffer.readf32(direct, idx * 12) + buffer.readf32(current, idx * 12))
				buffer.writef32(
					final,
					idx * 12 + 4,
					buffer.readf32(direct, idx * 12 + 4) + buffer.readf32(current, idx * 12 + 4)
				)
				buffer.writef32(
					final,
					idx * 12 + 8,
					buffer.readf32(direct, idx * 12 + 8) + buffer.readf32(current, idx * 12 + 8)
				)
			end
		end
	end

	-- 7d. sunShadows = "Map": the atlas keeps the sun's light without its shadows (the bounces and the sky above were solved WITH them); the baked shadow map darkens it at run time
	if mapShadows then
		for idx = 0, sizeSq - 1 do
			if buffer.readu32(triAt, idx * 4) ~= 0 then
				const k = buffer.readf32(sunOpen, idx * 4)
				const nr, ng, nb = sunR * k, sunG * k, sunB * k
				buffer.writef32(
					final,
					idx * 12,
					buffer.readf32(final, idx * 12) - buffer.readf32(direct, idx * 12) + nr
				)
				buffer.writef32(
					final,
					idx * 12 + 4,
					buffer.readf32(final, idx * 12 + 4) - buffer.readf32(direct, idx * 12 + 4) + ng
				)
				buffer.writef32(
					final,
					idx * 12 + 8,
					buffer.readf32(final, idx * 12 + 8) - buffer.readf32(direct, idx * 12 + 8) + nb
				)
				buffer.writef32(direct, idx * 12, nr)
				buffer.writef32(direct, idx * 12 + 4, ng)
				buffer.writef32(direct, idx * 12 + 8, nb)
			end
		end
	end

	-- 7e. the colour of the light in the shadows: the average of the indirect light (sky + bounces: what is left where the sun is blocked) of all luxels. The moving models take the
	-- hue of their ambient light from it (environment.lightmapTint), so their shadows are tinted like the baked ones (the warm bounce of a sunlit floor, the blue of the sky)
	local indR, indG, indB, indN = 0.0, 0.0, 0.0, 0
	for idx = 0, sizeSq - 1 do
		if buffer.readu32(triAt, idx * 4) ~= 0 then
			indR += buffer.readf32(final, idx * 12) - buffer.readf32(direct, idx * 12)
			indG += buffer.readf32(final, idx * 12 + 4) - buffer.readf32(direct, idx * 12 + 4)
			indB += buffer.readf32(final, idx * 12 + 8) - buffer.readf32(direct, idx * 12 + 8)
			indN += 1
		end
	end
	const indirectColor: { number }? = if indN > 0
		then { math.max(indR / indN, 0), math.max(indG / indN, 0), math.max(indB / indN, 0) }
		else nil

	-- 8. the atlas picture. "Sqrt": sqrt(light / scale) with the scale = the brightest light (HDR, 8 bits). "Linear8" (Quake 2): light kept in 0 .. overbright, clamped keeping the hue,
	--    quantized to 8 bit LINEAR steps (truncated, like qrad), then stored the same way. Both: a = the sun's share; chart edges spread outwards.
	const linear = cfg.encoding == "Linear8"
	const lightScale, ambientAdd = cfg.lightScale, cfg.ambient
	local maxLight = 1e-3
	if linear then
		maxLight = cfg.overbright
	else
		for idx = 0, sizeSq - 1 do
			if buffer.readu32(triAt, idx * 4) ~= 0 then
				maxLight = math.max(
					maxLight,
					buffer.readf32(final, idx * 12) * lightScale + ambientAdd,
					buffer.readf32(final, idx * 12 + 4) * lightScale + ambientAdd,
					buffer.readf32(final, idx * 12 + 8) * lightScale + ambientAdd
				)
			end
		end
	end
	const scale = maxLight
	const rgba = buffer.create(sizeSq * 4)
	const mask = buffer.create(sizeSq)
	for idx = 0, sizeSq - 1 do
		if buffer.readu32(triAt, idx * 4) ~= 0 then
			buffer.writeu8(mask, idx, 1)
			const r0, g0, b0 =
				buffer.readf32(final, idx * 12),
				buffer.readf32(final, idx * 12 + 4),
				buffer.readf32(final, idx * 12 + 8)
			const dr, dg, db =
				buffer.readf32(direct, idx * 12),
				buffer.readf32(direct, idx * 12 + 4),
				buffer.readf32(direct, idx * 12 + 8)
			const total = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
			const share = if total > 1e-6
				then math.clamp((0.2126 * dr + 0.7152 * dg + 0.0722 * db) / total, 0, 1)
				else 0
			local r, g, b = r0 * lightScale + ambientAdd, g0 * lightScale + ambientAdd, b0 * lightScale + ambientAdd
			if linear then
				const m = math.max(r, g, b)
				local target = m
				if target < cfg.minLight then
					target = cfg.minLight + xorshift(idx * 2654435 % 4294967296 + 1) * inv32 * (48 / 255) * scale -- qrad: minlight plus a little noise
				end
				target = math.min(target, cfg.maxLight)
				if m > 1e-6 then
					const f = target / m
					r, g, b = r * f, g * f, b * f
				else
					r, g, b = target, target, target
				end
				r = math.floor(math.clamp(r / scale, 0, 1) * 255) / 255 * scale
				g = math.floor(math.clamp(g / scale, 0, 1) * 255) / 255 * scale
				b = math.floor(math.clamp(b / scale, 0, 1) * 255) / 255 * scale
			end
			buffer.writeu8(rgba, idx * 4, math.floor(math.sqrt(math.clamp(r / scale, 0, 1)) * 255 + 0.5))
			buffer.writeu8(rgba, idx * 4 + 1, math.floor(math.sqrt(math.clamp(g / scale, 0, 1)) * 255 + 0.5))
			buffer.writeu8(rgba, idx * 4 + 2, math.floor(math.sqrt(math.clamp(b / scale, 0, 1)) * 255 + 0.5))
			buffer.writeu8(rgba, idx * 4 + 3, math.floor(share * 255 + 0.5))
		end
	end
	tick(0.98)
	for _ = 1, DILATE do
		const grown = buffer.create(sizeSq)
		buffer.copy(grown, 0, mask, 0, sizeSq)
		for y = 0, size - 1 do
			for x = 0, size - 1 do
				const idx = y * size + x
				if buffer.readu8(mask, idx) ~= 0 then
					continue
				end
				for dy = -1, 1 do
					for dx = -1, 1 do
						const nx, ny = x + dx, y + dy
						if
							nx >= 0
							and nx < size
							and ny >= 0
							and ny < size
							and buffer.readu8(mask, ny * size + nx) ~= 0
						then
							buffer.writeu32(rgba, idx * 4, buffer.readu32(rgba, (ny * size + nx) * 4))
							buffer.writeu8(grown, idx, 1)
							break
						end
					end
					if buffer.readu8(grown, idx) ~= 0 then
						break
					end
				end
			end
		end
		buffer.copy(mask, 0, grown, 0, sizeSq)
	end
	tick(0.99)

	-- 9. upload, clone the models with their uv sets, hand everything to the renderer
	module.release(sc)
	const texture = renderer:createTexture(size, size, rgba)
	const entries: { [any]: Entry } = {}
	for index, item in items do
		if item.partake then
			entries[item.source] = {
				model = renderer:createLightmappedModel(item.obj.model, uv2[index]),
				original = item.obj.model,
				cframe = item.obj.cframe,
				size = item.obj.size,
			}
		end
	end
	ctx:setLightmap(texture, mapShadows, indirectColor)
	states[sc] = { renderer = renderer, ctx = ctx, texture = texture, scale = scale, entries = entries, warned = false }
	job.progress = 1
	if o.onProgress ~= nil then
		o.onProgress(1)
	end
	-- the shadow map of the static models: moving models are shadowed by the scenery through it (the lightmap only lights the static models), and without it every static model
	-- would also be a caster of the dynamic map (one huge coarse map over the whole level, and the lightmapped models shadowed twice)
	local shadowNote = ""
	if o.shadows == true or (o.shadows == nil and (mapShadows or not Shadows.isBaked(sc))) then
		const shadowOk, shadowInfo = Shadows.bake(renderer, sc, { resolution = o.shadowResolution })
		shadowNote = if shadowOk then `; shadow map: {shadowInfo}` else `; no shadow map ({shadowInfo})`
		if mapShadows and not shadowOk then
			warn(
				`vkui lightmap: the sun's shadows come from the shadow map (sunShadows = "Map") but it could not be made: {shadowInfo}`
			)
		end
	end
	const message = `baked {partakers} static model(s) with method {cfg.method} into a {size}x{size} lightmap ({string.format(
		"%.2f",
		density
	)} luxels per unit` .. (if density < density0 - 1e-9
		then `, lowered from {density0} to fit; raise maxSize or lower texelsPerUnit`
		else "") .. `; {totalTris} triangles, {#allCharts} charts{patchInfo}) in {string.format(
		"%.1f",
		os.clock() - startClock
	)} s` .. shadowNote
	return true, message
end

--------------------------------------------------------------------------
-- jobs
--------------------------------------------------------------------------

const JobClass = {}
JobClass.__index = JobClass

-- Works on the bake for about `budget` seconds (default: until it is done). Returns true when it is done (job.ok / job.message say how it went).
function JobClass.step(self: Job, budget: number?): boolean
	if self.done then
		return true
	end
	self._budget = budget or math.huge
	self._slice = os.clock()
	const co = self._co
	if co == nil then
		return true
	end
	const alive, okValue, messageValue = coroutine.resume(co)
	if alive == false then
		self.done = true
		self.ok = false
		self.message = tostring(okValue)
		self._co = nil
	elseif coroutine.status(co) == "dead" then
		self.done = true
		self.ok = okValue == true
		self.message = if type(messageValue) == "string" then messageValue else nil
		self._co = nil
	end
	return self.done
end

function JobClass.cancel(self: Job)
	if not self.done then
		self.done, self.ok, self.message = true, false, "cancelled"
		self._co = nil
	end
end

-- Starts a bake (nothing happens until you call job:step). See the header for the options.
function module.start(renderer: any, sc: any, options: Options?): Job
	const o: Options = (options or {}) :: any
	const job = setmetatable(
		{ done = false, ok = false, message = nil, progress = 0, _co = nil, _budget = math.huge, _slice = 0 },
		JobClass
	) :: any
	job._co = coroutine.create(function()
		return run(job, renderer, sc, o)
	end)
	return job :: Job
end

-- Bakes now (blocks until it is done). Returns (ok, message).
function module.bake(renderer: any, sc: any, options: Options?): (boolean, string?)
	const job = module.start(renderer, sc, options)
	job:step(math.huge)
	return job.ok, job.message
end

--------------------------------------------------------------------------
-- use
--------------------------------------------------------------------------

-- The lightmapped copy of a model for drawing, and the atlas scale: (renderer model, scale), or nil when the model has no valid lightmap (not baked, changed since).
function module.lookup(sc: any, source: any, obj: Model.Model, renderer: any): (any?, number?)
	const state = states[sc]
	if state == nil or state.renderer ~= renderer then
		return nil, nil
	end
	const entry = state.entries[source]
	if entry == nil then
		return nil, nil
	end
	if entry.original ~= obj.model or entry.cframe ~= obj.cframe or entry.size ~= obj.size then
		if not state.warned then
			state.warned = true
			warn(
				"vkui scene: a static model changed after world:bakeLightmaps(); it is lit the ordinary way until you bake again"
			)
		end
		return nil, nil
	end
	return entry.model, state.scale
end

function module.isBaked(sc: any): boolean
	return states[sc] ~= nil
end

-- Drops the lightmap of the scene (and its textures / model copies): the static models are lit the ordinary way again.
function module.release(sc: any)
	const state = states[sc]
	if state == nil then
		return
	end
	states[sc] = nil
	state.ctx:setLightmap(nil)
	for _, entry in state.entries do
		entry.model:destroy()
	end
	state.texture:destroy()
end

return module
