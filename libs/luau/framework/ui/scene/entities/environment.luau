--!strict
--[[
	scene/entities/environment.luau - the environment of a World: everything about the light that is NOT the sun itself: ambient light, shadow quality and
	ambient occlusion. (The sun - angles, colour, intensity - stays in entities/sun.luau.)

	world.environment.ambient = { 0.3, 0.34, 0.42 }                         -- a World always has one; or world:setEnvironment({ ... })
	world.environment.ambientOcclusion = { radius = 0.6, intensity = 1 }   -- true = on with the defaults, false = off
	scene = { sun = { ... }, environment = { ambient = ..., shadowSize = 2048 } }   -- a plain table scene works too (every field optional)

	Fields (all optional):
	  ambient          {r, g, b} light that reaches everything, shadow or not (default a cool grey-blue)
	  ambientIntensity multiplies `ambient` (default 1)
	  nightAmbient     0..1: share of the ambient light that is left when the sun is below the horizon (default 0.25); it fades in with the sun height
	  shadows          false = lit by the sun but without shadows (default true)
	  shadowStrength   0..1: how dark the shadows are (default 1)
	  shadowSize       resolution (pixels per side) of the DYNAMIC shadow map, the one that follows moving objects (default 2048)
	  softness         / bakedSoftness: edge softness of the dynamic / baked shadows (default 1.5 / 2). A real blur of the shadow map (a variance shadow map: standard deviation = 0.7 x the value, in shadow-map
	                   texels, capped at 24 texels), so it stays smooth at any width, no ghost copies (a Gaussian up to 2.5 texels, a dual Kawase blur beyond that: fast at any width). 0 = hard but pixelated edges. The baked map is blurred once at bake time: rebake after changing bakedSoftness
	  shadowFill       0..1: how much of the SKY and BOUNCE light a moving object takes away around its shadow (default 0.35). The sun shadow of a moving object only removes
	                   the sun's share of the light; a real object also blocks part of the sky, so the shadow gets darker and gets a soft halo. Works on lightmapped
	                   models (where only the sun's share was darkened before) and on the ordinary ones. 0 = off
	  shadowFillRadius how wide that soft halo is, in dynamic shadow map texels (default 6)
	  lightmapTint     0..1: the moving models take the HUE of their ambient light from the baked lightmap (default 1): the average colour of its sky + bounce light, i.e. what is left
	                   where the sun is blocked, so their shadows are tinted like the baked ones (the warm bounce of a sunlit floor, the blue of the sky). The brightness stays the
	                   one of `ambient`. Needs a baked lightmap; 0 = their ambient light keeps the colour of `ambient`
	  shadowTint       0..1: the colour of the shadows follows the sun (default 0, off). Where the sun is blocked, the light that is not the sun's (sky, bounces, ambient) is pushed
	                   toward the colour opposite to the sun's: a warm / orange sun gives cool bluish shadows, a white sun (the default colour) changes nothing, no sun (night)
	                   changes nothing. 0 = off, 1 = fully the opposite colour. Works on lightmapped and ordinary models, with the baked and the dynamic shadows
	  shadowDetail     texels of the dynamic shadow map per world unit that the shadows should have (default 12; 0 = no limit). Moving casters farther from the camera than
	                   shadowSize / (2 * shadowDetail) world units are dropped from the dynamic map (the last quarter of that range fades them out), which keeps the map
	                   fitted to what you see: sharp shadows near the camera, no huge coarse map when one caster is far away or when static models are shadowed dynamically
	  bias             constant part of the shadow bias, in world units (default 0.03). On top of it the shader adds a part that follows the texel size, the filter
	                   width (softness) and the angle between the surface and the sun, so coarse maps and wide softness need no tuning. Raise it when surfaces still
	                   look speckled, lower it when shadows detach from their objects.
	  lodDistance      level of detail: a model with several LODs (renderer model.lodCount) is drawn with LOD n once the camera is n * lodDistance away
                   from it (distance from the camera to the middle of the model): with 100, LOD 0 up to 100 units, LOD 1 from 100, LOD 2 from 200, and so on; a model with
                   fewer LODs stays on its last one. Default 100. 0 or false = never switch (always LOD 0). A model's own `lod` field overrides it.
  ambientOcclusion false (default) | true | table, see below
  volLighting      table (always one, `enabled = false` by default), see VOLUMETRIC LIGHT below
	world.environment.volLighting = { intensity = 1.5, samples = 48, tint = { 1, 0.9, 0.7 }, enabled = false }   -- sun shafts: always a table
	world.environment.volLighting.enabled = true                           -- (a table you give without `enabled` is on)
	These fields used to be options of the Sun (sun.ambient, sun.shadows, sun.strength -> shadowStrength, sun.shadowSize, sun.softness, sun.bakedSoftness, sun.bias).

	AMBIENT OCCLUSION (screen space, SSAO): creases, the foot of a wall, the space between two close models get darker because less of the sky can reach them.
	It needs the sun (the ambient light it darkens belongs to the sun lighting) and works on the opaque models: transparent models and models with `shaders` are not
	darkened and do not darken others. Cost: one depth drawing of the opaque models, `samples` texture reads per pixel and two blur passes, all inside the view only.
	  enabled      false = off (default true when the table is given)
	  radius       world units: how far from a surface an occluder still counts (default 0.5). Larger = broader, softer darkening, costs cache hits on nearby objects.
	  intensity    0..: how dark the occlusion gets (default 1; 0 = none)
	  power        contrast: > 1 keeps the open areas clean and darkens only the real corners (default 1.5)
	  bias         world units: how far in front of a surface a neighbour must be to count, hides self-occlusion stripes on curved or flat surfaces (default 0.03)
	  samples      1..32 samples per pixel (default 12); fewer is faster and noisier, the blur hides much of the noise
	  blur         0..4: radius of the depth aware blur in pixels (default 3; 0 = raw noise)
	  directLight  0..1: how much the occlusion also darkens the SUNlight (default 0 = ambient light only, which is the physically sensible choice; a little (0.2) makes the
	               corners read stronger)
	  resolution   the size the occlusion is made at, to save GPU time (default: the window's size). A cap, never above the window's size: a number is a scale factor
	               (0.5 = half the width and height, about a quarter of the cost), { 1280, 720 } is a box the window is scaled down to fit (keeping its aspect ratio). The
	               result is stretched over the picture, so it is softer and a faint halo can show at the edges of models. `blur` counts pixels of that size.

	VOLUMETRIC LIGHT (light rays): the sunlight shows in the air: shafts through windows and gaps in roofs and trees, dark air in the shadow of a house.
	It needs the sun, is faded out with the sun's height (no rays at night) and uses the opaque models for the depth (a transparent model does not hide rays or cast them).
	  mode "Shadow" (default): a real ray march. Every pixel's view ray is stepped through the sun's shadow maps (the baked map of world:bake and the dynamic one, so rays follow
	               moving shadows too); every step the sun reaches adds light, thinned by the air in front of it, with a phase function (looking towards the sun is brighter).
	               Needs shadow maps (environment.shadows, a bake or casters); without any it falls back to "Screen". Cost: one depth drawing of the opaque models and
	               `samples` x (up to) two texture reads per pixel, at `resolution`.
	  mode "Screen": screen space "god rays": every pixel looks towards the sun's place on the screen and adds up the open SKY it sees (needs sky in the picture, no shadow maps;
	               a shadow inside a room gives nothing). Cheaper and works without a bake. Uses `reach`, `decay`, `spread`.
	  enabled      false = off (the default of the environment's own table; a table you give without `enabled` is on)
	  intensity    0..: brightness of the light (default 1; 0 = none). The colour is the sun's colour.
	  tint         {r, g, b} multiplies the colour (default white)
	  samples      4..64 steps along the ray (default 32); fewer is faster and noisier (a per pixel offset hides the banding)
	  density      thickness of the air per world unit (default 0.08): more = brighter and thicker rays, but the air also hides what is behind it sooner
	  maxDistance  world units after which a ray is not followed any further (default 60); open sky counts as this far
	  anisotropy   -0.95..0.95 (mode "Shadow", default 0.5): > 0 the light is brightest looking TOWARDS the sun, < 0 away from it, 0 = the same everywhere
	  reach        0..1 (mode "Screen", default 0.9): how much of the way to the sun a ray covers
	  decay        0..1 (mode "Screen", default 0.95): each step counts less than the one before
	  spread       degrees (mode "Screen", default 40): the angle from the sun at which the sky's share has fallen to a third
	  resolution   the size it is made at (default 0.5: half the window's width and height; the light is soft, about a quarter of the cost). Same meaning as for ambientOcclusion.
]]

const EnvironmentClass = {}
EnvironmentClass.__index = EnvironmentClass

export type OcclusionOptions = {
	enabled: boolean?,
	radius: number?,
	intensity: number?,
	power: number?,
	bias: number?,
	samples: number?,
	blur: number?,
	directLight: number?,
	resolution: (number | { number } | boolean)?, -- see above; false / nil = the window's size
}

export type Occlusion = {
	radius: number,
	intensity: number,
	power: number,
	bias: number,
	samples: number,
	blur: number,
	directLight: number,
	resolution: any, -- nil | false | number | { w, h }
}

export type VolLightingOptions = {
	enabled: boolean?,
	mode: ("Shadow" | "Screen")?,
	anisotropy: number?,
	intensity: number?,
	tint: { number }?,
	samples: number?,
	reach: number?,
	decay: number?,
	spread: number?,
	density: number?,
	maxDistance: number?,
	resolution: (number | { number } | boolean)?,
}

export type VolLighting = {
	mode: "Shadow" | "Screen",
	anisotropy: number,
	intensity: number,
	tint: { number },
	samples: number,
	reach: number,
	decay: number,
	spread: number,
	density: number,
	maxDistance: number,
	resolution: any, -- nil | false | number | { w, h }
}

export type EnvironmentData = {
	ambient: { number },
	ambientIntensity: number,
	nightAmbient: number,
	shadows: boolean,
	shadowStrength: number,
	shadowSize: number,
	softness: number,
	bakedSoftness: number,
	shadowFill: number,
	shadowFillRadius: number,
	shadowTint: number,
	lightmapTint: number,
	shadowDetail: number, -- 0 = no limit
	bias: number,
	lodDistance: number, -- 0 = no level of detail switching
	ambientOcclusion: any, -- false | true | OcclusionOptions
	volLighting: VolLightingOptions, -- always a table; read with environment:volumetric()
}

export type Environment = typeof(setmetatable({} :: EnvironmentData, EnvironmentClass))

export type EnvironmentOptions = {
	ambient: { number }?,
	ambientIntensity: number?,
	nightAmbient: number?,
	shadows: boolean?,
	shadowStrength: number?,
	shadowSize: number?,
	softness: number?,
	bakedSoftness: number?,
	shadowFill: number?,
	shadowFillRadius: number?,
	shadowTint: number?,
	lightmapTint: number?,
	shadowDetail: number?,
	bias: number?,
	lodDistance: (number | boolean)?,
	ambientOcclusion: (boolean | OcclusionOptions)?,
	volLighting: VolLightingOptions?,
}

function EnvironmentClass.new(options: EnvironmentOptions?): Environment
	const o: EnvironmentOptions = options or {}
	const data: EnvironmentData = {
		ambient = o.ambient or { 0.3, 0.34, 0.42 },
		ambientIntensity = o.ambientIntensity or 1,
		nightAmbient = o.nightAmbient or 0.25,
		shadows = o.shadows ~= false,
		shadowStrength = o.shadowStrength or 1,
		shadowSize = o.shadowSize or 2048,
		softness = o.softness or 1.5,
		bakedSoftness = o.bakedSoftness or 2,
		shadowFill = math.clamp(o.shadowFill or 0.35, 0, 1),
		shadowFillRadius = math.clamp(o.shadowFillRadius or 6, 1, 32),
		shadowTint = math.clamp(o.shadowTint or 0, 0, 1),
		lightmapTint = math.clamp(o.lightmapTint or 1, 0, 1),
		shadowDetail = math.max(o.shadowDetail or 12, 0),
		bias = o.bias or 0.03,
		lodDistance = if type(o.lodDistance) == "number" then math.max(o.lodDistance, 0) elseif o.lodDistance == false then 0 else 100,
		ambientOcclusion = if o.ambientOcclusion == nil then false else o.ambientOcclusion,
		volLighting = if type(o.volLighting) == "table" then o.volLighting else { enabled = false },
	}
	return setmetatable(data, EnvironmentClass)
end

function EnvironmentClass.isEnvironment(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == EnvironmentClass
end

-- An Environment, a plain table with the same field names, or nil (all defaults) -> an Environment (a plain table is read, never modified).
function EnvironmentClass.from(value: any): Environment
	if EnvironmentClass.isEnvironment(value) then
		return value :: Environment
	end
	const t: { [string]: any } = if type(value) == "table" then value else {}
	return EnvironmentClass.new({
		ambient = t.ambient, ambientIntensity = t.ambientIntensity, nightAmbient = t.nightAmbient,
		shadows = t.shadows ~= false, shadowStrength = t.shadowStrength, shadowSize = t.shadowSize,
		softness = t.softness, bakedSoftness = t.bakedSoftness, shadowFill = t.shadowFill, shadowFillRadius = t.shadowFillRadius, shadowTint = t.shadowTint, lightmapTint = t.lightmapTint, shadowDetail = t.shadowDetail, bias = t.bias, lodDistance = t.lodDistance, ambientOcclusion = t.ambientOcclusion, volLighting = t.volLighting,
	})
end

-- The ambient occlusion settings with every default filled in and every value clamped; nil = ambient occlusion is off.
function EnvironmentClass.occlusion(self: Environment): Occlusion?
	const raw: any = self.ambientOcclusion
	if raw == nil or raw == false then
		return nil
	end
	const t: { [string]: any } = if type(raw) == "table" then raw else {}
	if t.enabled == false then
		return nil
	end
	return {
		radius = math.max(tonumber(t.radius) or 0.5, 0.001),
		intensity = math.max(tonumber(t.intensity) or 1, 0),
		power = math.max(tonumber(t.power) or 1.5, 0.01),
		bias = math.max(tonumber(t.bias) or 0.03, 0),
		samples = math.clamp(math.floor(tonumber(t.samples) or 12), 1, 32),
		blur = math.clamp(math.floor(tonumber(t.blur) or 3), 0, 4),
		directLight = math.clamp(tonumber(t.directLight) or 0, 0, 1),
		resolution = if t.resolution == nil then false else t.resolution,
	}
end

-- The volumetric light settings with every default filled in and every value clamped; nil = volumetric light is off.
function EnvironmentClass.volumetric(self: Environment): VolLighting?
	const t: { [string]: any } = self.volLighting :: any
	if t.enabled == false then
		return nil
	end
	const tint: any = if type(t.tint) == "table" then t.tint else {}
	return {
		mode = if t.mode == "Screen" then "Screen" else "Shadow",
		anisotropy = math.clamp(tonumber(t.anisotropy) or 0.5, -0.95, 0.95),
		intensity = math.max(tonumber(t.intensity) or 1, 0),
		tint = { math.max(tonumber(tint[1]) or 1, 0), math.max(tonumber(tint[2]) or 1, 0), math.max(tonumber(tint[3]) or 1, 0) },
		samples = math.clamp(math.floor(tonumber(t.samples) or 32), 4, 64),
		reach = math.clamp(tonumber(t.reach) or 0.9, 0, 1),
		decay = math.clamp(tonumber(t.decay) or 0.95, 0, 1),
		spread = math.max(tonumber(t.spread) or 40, 1),
		density = math.max(tonumber(t.density) or 0.08, 0),
		maxDistance = math.max(tonumber(t.maxDistance) or 60, 0.01),
		resolution = if t.resolution == nil then 0.5 else t.resolution,
	}
end

return EnvironmentClass
