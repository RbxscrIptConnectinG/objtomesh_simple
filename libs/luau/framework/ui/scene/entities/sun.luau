--!strict
--[[
	scene/entities/sun.luau - the sun of a World: a directional light set by two angles (radians). Ambient light and shadows are the environment's (environment.luau).

	world.sun = Sun.new({ yaw = math.rad(40), pitch = math.rad(35) })      -- or world:setSun({ ... }) ; a plain table works too: scene.sun = { yaw = ..., pitch = ... }
	world.sun.pitch = math.rad(10)                                          -- low sun, long shadows (move it every frame: the dynamic shadows follow)

	Fields (all optional):
	  yaw        radians around +Y, like CFrame.Angles(0, yaw, 0) applied to the -Z axis: 0 = the sun stands in the -Z direction, positive turns towards -X (default 40 deg)
	  pitch      radians above the horizon: 0 = on the horizon, math.rad(90) = straight overhead, negative = below the horizon = night (default 50 deg)
	  color      {r, g, b} of the sunlight (default warm white), intensity (default 1)
	  enabled    false = the scene uses its Light again (default true)
	  visible    draw the sun in the sky: a disc with a glow where the light comes from (default true; needs world.skybox, the sky is what it is drawn on)
	  size       angular diameter of that disc in degrees (default 4; the real sun is about 0.5, the picture is only a marker), glow  0..1 brightness of the halo around it (default 0.5)
	Ambient light, shadow quality and ambient occlusion are settings of the ENVIRONMENT (entities/environment.luau): world.environment.ambient, .shadows,
	.shadowStrength (was sun.strength), .shadowSize, .softness, .bakedSoftness, .bias, .ambientOcclusion. They used to be fields of the sun; giving them to the sun
	now only prints a warning.
	The sun is drawn only on the skybox (`visible`, `size`, `glow`), as a disc in its colour that tone mapping and exposure do not dim; without a skybox it only lights the scene. Between sun height 0 and about 12 degrees it fades in, so the sunset dims smoothly.
	Models flagged `static` are shadowed from the BAKED map after world:bake(renderer, options) (see shadows.luau), everything else from the dynamic map.
]]

const SunClass = {}
SunClass.__index = SunClass

export type SunData = {
	yaw: number,
	pitch: number,
	color: { number },
	intensity: number,
	enabled: boolean,
	visible: boolean,
	size: number,
	glow: number,
}

export type Sun = typeof(setmetatable({} :: SunData, SunClass))

export type SunOptions = {
	yaw: number?,
	pitch: number?,
	color: { number }?,
	intensity: number?,
	enabled: boolean?,
	visible: boolean?,
	size: number?,
	glow: number?,
}

-- options that moved to the environment (entities/environment.luau): old name -> new name
const MOVED: { [string]: string } = {
	ambient = "ambient", shadows = "shadows", strength = "shadowStrength", shadowSize = "shadowSize",
	softness = "softness", bakedSoftness = "bakedSoftness", bias = "bias",
}
const warned: { [string]: boolean } = {}

const function warnMoved(options: { [string]: any })
	for old, new in MOVED do
		if options[old] ~= nil and not warned[old] then
			warned[old] = true
			warn(`scene: sun.{old} moved to the environment: use world.environment.{new} (it is ignored on the sun)`)
		end
	end
end

function SunClass.new(options: SunOptions?): Sun
	const o: SunOptions = options or {}
	warnMoved(o :: any)
	const data: SunData = {
		yaw = o.yaw or math.rad(40),
		pitch = o.pitch or math.rad(50),
		color = o.color or { 1, 0.96, 0.88 },
		intensity = o.intensity or 1,
		enabled = o.enabled ~= false,
		visible = o.visible ~= false,
		size = o.size or 4,
		glow = o.glow or 0.5,
	}
	return setmetatable(data, SunClass)
end

function SunClass.isSun(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == SunClass
end

-- A Sun, or a plain table with the same field names -> a Sun (a plain table is read, never modified).
function SunClass.from(value: any): Sun
	if SunClass.isSun(value) then
		return value :: Sun
	end
	const t: { [string]: any } = if type(value) == "table" then value else {}
	warnMoved(t)
	return SunClass.new({ yaw = t.yaw, pitch = t.pitch, color = t.color, intensity = t.intensity, enabled = t.enabled ~= false, visible = t.visible, size = t.size, glow = t.glow })
end

function SunClass.setAngles(self: Sun, yaw: number, pitch: number)
	self.yaw, self.pitch = yaw, pitch
end

-- Unit vector in world space pointing from the scene TOWARDS the sun.
function SunClass.direction(self: Sun): vector
	const cp = math.cos(self.pitch)
	return vector.create(-math.sin(self.yaw) * cp, math.sin(self.pitch), -math.cos(self.yaw) * cp)
end

-- 0 (below the horizon) .. 1 (high enough): how much of the sunlight is left.
function SunClass.daylight(self: Sun): number
	const t = math.clamp(math.sin(self.pitch) / 0.2, 0, 1)
	return t * t * (3 - 2 * t)
end

return SunClass
