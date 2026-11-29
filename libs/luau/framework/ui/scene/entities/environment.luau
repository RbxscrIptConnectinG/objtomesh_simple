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
	  softness         / bakedSoftness: edge softness of the dynamic / baked shadows in shadow-map texels (default 1.5 / 2); 0 = hard but pixelated edges
	  bias             constant part of the shadow bias, in world units (default 0.03). On top of it the shader adds a part that follows the texel size, the filter
	                   width (softness) and the angle between the surface and the sun, so coarse maps and wide softness need no tuning. Raise it when surfaces still
	                   look speckled, lower it when shadows detach from their objects.
	  lodDistance      level of detail: a model with several LODs (renderer model.lodCount) is drawn with LOD n once the camera is n * lodDistance away
                   from it (distance from the camera to the middle of the model): with 100, LOD 0 up to 100 units, LOD 1 from 100, LOD 2 from 200, and so on; a model with
                   fewer LODs stays on its last one. Default 100. 0 or false = never switch (always LOD 0). A model's own `lod` field overrides it.
  ambientOcclusion false (default) | true | table, see below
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

export type EnvironmentData = {
	ambient: { number },
	ambientIntensity: number,
	nightAmbient: number,
	shadows: boolean,
	shadowStrength: number,
	shadowSize: number,
	softness: number,
	bakedSoftness: number,
	bias: number,
	lodDistance: number, -- 0 = no level of detail switching
	ambientOcclusion: any, -- false | true | OcclusionOptions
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
	bias: number?,
	lodDistance: (number | boolean)?,
	ambientOcclusion: (boolean | OcclusionOptions)?,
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
		bias = o.bias or 0.03,
		lodDistance = if type(o.lodDistance) == "number" then math.max(o.lodDistance, 0) elseif o.lodDistance == false then 0 else 100,
		ambientOcclusion = if o.ambientOcclusion == nil then false else o.ambientOcclusion,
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
		softness = t.softness, bakedSoftness = t.bakedSoftness, bias = t.bias, lodDistance = t.lodDistance, ambientOcclusion = t.ambientOcclusion,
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

return EnvironmentClass
