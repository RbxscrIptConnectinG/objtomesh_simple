--!strict
--[[
	scene/shadows.luau - sun shadows of a scene: the fit of the sun's shadow maps, baking, and the per-frame casters. Used by render.luau and world.luau.

	TWO KINDS OF SHADOW, chosen per model by its `static` flag:
	  * dynamic (static = false, the default): the shadow map is redrawn every frame from the model's current position, so moving objects and a moving sun work.
	    It covers the dynamic casters only (fitted around them each frame, snapped to whole texels so the shadows do not shimmer).
	  * baked (static = true): world:bake(renderer, options) draws every static model into a second shadow map ONCE. Each frame that map is only read, so static
	    geometry costs nothing per frame and can use a much higher resolution than the dynamic map. Every model receives from both maps, so a moving object
	    is shadowed by the baked scenery and casts onto it.

	const world = scene.new()
	world.sun = scene.Sun.new({ yaw = math.rad(30), pitch = math.rad(40) })
	world:addModel(ground, vector.create(20, 0.1, 20), CFrame.new(0, -1, 0), { static = true })
	world:addModel(pillar, 1, CFrame.new(3, 0, 0), { static = true })
	world:addModel(ball, 1, CFrame.new(0, 2, 0))                     -- dynamic
	const ok, info = world:bake(renderer, { resolution = 4096 })     -- or scene.bake(renderer, world, options); also for plain table scenes

	TRANSLUCENT models cast lighter shadows: a model with transparency (colour alpha < 1, `transparency`) lets light through in proportion, so a half transparent model casts a
	half strength shadow, and two of them over each other let 25% through. It also works for baked (static) models, with the opacity of the moment of the bake. The shadow of
	a model below 5% opacity is dropped, a model whose texture has transparent pixels (cut-outs) still casts a solid shadow: only the overall opacity counts. The shadow map
	stores it as a share of texels (shaders/shadow.frag), which the shadow filter averages: with `softness = 0` (no filter) a translucent shadow looks like a fine dot pattern.

	bake options (all optional):
	  resolution     pixels per side of the baked map (default 4096; limited by the device, renderer:maxShadowSize()). The bigger, the sharper the baked shadows:
	                 one texel covers (area width / resolution) world units, which the returned message prints.
	  texelsPerUnit  alternative to `resolution`: the size is chosen so that one world unit gets about this many texels (rounded up to a power of two, limited as above)
	  margin         world units added in front of / behind the models along the sun direction (default: a quarter of the static models' extent). Moving objects
	                 that leave that range are not shadowed by the baked map.
	returns (ok, message): the message says what was baked, or why not.

	Bake again (world:bake) after you change a static model (moved, scaled, hidden, made more or less transparent, added), swap its model or change the sun angles: the baked map is a picture of
	the moment of the bake. Meanwhile (sun moved: everything static is shadowed dynamically; a static model that was added later: dynamic; a static model that moved
	or was hidden: you get a warning, its old shadow stays in the baked map). Static models that exist but were never baked are shadowed dynamically too.
	The baked map is kept per scene and renderer until world:unbake() / world:releaseShadows().

	What baking does NOT do: it bakes shadows, not light: the sun / ambient lighting itself is still computed per pixel every frame. For baked light (sun, sky and bounces in
	a lightmap atlas) see lightmap.luau, world:bakeLightmaps(). The two work together: moving models still get the baked shadow map's shadows from the static ones.
]]

const Model = require("./entities/model")
const Sun = require("./entities/sun")
const Environment = require("./entities/environment")
const Matrix = require("./matrix")

export type Sphere = { center: vector, radius: number }
export type Frame = { ctx: any, dynVP: Matrix.Matrix?, bakedVP: Matrix.Matrix? }

type Member = { cframe: any, size: vector, visible: boolean, alpha: number }
type BakedState = { members: { [any]: Member }, matrix: Matrix.Matrix, dz: number, dir: vector, resolution: number, texel: number }
type State = { ctx: any?, renderer: any?, baked: BakedState?, warned: { [string]: boolean }, failure: string? }

const module = {}

-- Debug switches (the Bake panel has them): leave one of the two shadow maps out when shading, to see which of them makes a shadow. Not part of any option.
module.debug = { dynamic = true, baked = true }

-- the blur reaches about its standard deviation (0.7 x softness texels) sideways, plus the texel of the fetch; a surface tilted against the sun changes depth by about one texel
-- size per texel (diagonals: 1.4x). The shader scales this with tan(angle to the sun), so the bias follows the texel size and the blur width: no stripes at coarse resolutions
-- and, above all, no self-shadowing: a wide blur of a box also averages in its OTHER faces (nearer to the sun), which would shadow a face that looks at the sun, in patches
-- that come and go with the angle. (A plane alone would not need it: the mean depth of a symmetric blur of a plane is its depth at the centre.)
const SLOPE_SAFETY = 1.4

const function reachOf(softness: number): number
	return 1 + math.clamp(softness * 0.7, 0, 24)
end

const states: { [any]: State } = setmetatable({}, { __mode = "k" }) :: any

const function stateOf(sc: any): State
	const existing = states[sc]
	if existing ~= nil then
		return existing
	end
	const state: State = { ctx = nil, renderer = nil, baked = nil, warned = {}, failure = nil }
	states[sc] = state
	return state
end

const function warnOnce(state: State, key: string, message: string)
	if not state.warned[key] then
		state.warned[key] = true
		warn("vkui scene: " .. message)
	end
end

-- The shadow context of the scene (created on first use, its dynamic map follows environment.shadowSize). nil when the renderer cannot do shadows.
const function ensureContext(renderer: any, state: State, env: Environment.Environment): any?
	if state.ctx ~= nil and state.renderer ~= renderer then
		state.ctx, state.baked = nil, nil -- another renderer: the old context belongs to it
	end
	if state.ctx == nil then
		const ok, result = pcall(function()
			return renderer:createShadowContext({ size = env.shadowSize })
		end)
		if not ok then
			state.failure = tostring(result)
			warnOnce(state, "context", "shadows are not available: " .. tostring(result))
			return nil
		end
		state.ctx, state.renderer, state.failure = result, renderer, nil
	else
		state.ctx:setSize(env.shadowSize)
	end
	return state.ctx
end

-- The shadow context of the scene (created on first use). nil when the renderer cannot do shadows. Used by lightmap.luau, which hangs the lightmap atlas on it.
function module.context(renderer: any, sc: any): any?
	return ensureContext(renderer, stateOf(sc), Environment.from(sc.environment))
end

-- World-space bounding sphere of a model (nil without a renderer model).
function module.sphere(obj: Model.Model): Sphere?
	const m = obj.model
	if m == nil or m.radius == nil or m.center == nil then
		return nil
	end
	const s = obj.size
	local c = vector.create(m.center[1], m.center[2], m.center[3])
	if obj.centered then
		c = vector.create(0, 0, 0)
	end
	return {
		center = obj.cframe:PointToWorldSpace(vector.create(c.x * s.x, c.y * s.y, c.z * s.z)),
		radius = m.radius * math.max(math.abs(s.x), math.abs(s.y), math.abs(s.z)),
	}
end

const function casts(obj: Model.Model): boolean
	return obj.visible and obj.model ~= nil and obj.castShadow and obj:getAlpha() > 0.05
end

type Fit = { matrix: Matrix.Matrix, dz: number, half: number }

--[[
	World -> clip matrix of an orthographic shadow map looking along -dir (dir points towards the sun).
	x / y cover the bounding sphere of `casters`; the depth range covers every sphere of `all` (casters AND receivers, so the ground far behind a caster
	still gets its shadow) plus `margin`. snapSize: the map's resolution when the fit must be stable from frame to frame (radius steps of 25 %, centre snapped to
	whole texels), nil for a fit that is made once.
]]
const function fit(dir: vector, casters: { Sphere }, all: { Sphere }, margin: number, snapSize: number?): Fit
	local lox: number = math.huge
	local loy: number = math.huge
	local loz: number = math.huge
	local hix: number = -math.huge
	local hiy: number = -math.huge
	local hiz: number = -math.huge
	for _, s in casters do
		const c = s.center
		const r = s.radius
		lox = math.min(lox, c.x - r)
		loy = math.min(loy, c.y - r)
		loz = math.min(loz, c.z - r)
		hix = math.max(hix, c.x + r)
		hiy = math.max(hiy, c.y + r)
		hiz = math.max(hiz, c.z + r)
	end
	local center = vector.create((lox + hix) * 0.5, (loy + hiy) * 0.5, (loz + hiz) * 0.5)
	local half = 0
	for _, s in casters do
		half = math.max(half, vector.magnitude(s.center - center) + s.radius)
	end
	half = math.max(half * 1.02, 1e-3)
	if snapSize ~= nil then
		half = 1.25 ^ math.ceil(math.log(half, 1.25))
	end

	const up = if math.abs(dir.y) > 0.99 then vector.create(0, 0, -1) else vector.create(0, 1, 0)
	const right = vector.normalize(vector.cross(up, dir))
	const upv = vector.cross(dir, right)
	if snapSize ~= nil then
		const texel = 2 * half / snapSize
		const cr, cu = vector.dot(right, center), vector.dot(upv, center)
		center += right * (math.floor(cr / texel + 0.5) * texel - cr) + upv * (math.floor(cu / texel + 0.5) * texel - cu)
	end

	-- depth axis: from the sun into the scene, f = -dir
	local zMin: number = math.huge
	local zMax: number = -math.huge
	for _, s in all do
		const d = -vector.dot(dir, s.center - center)
		zMin = math.min(zMin, d - s.radius)
		zMax = math.max(zMax, d + s.radius)
	end
	zMin -= margin
	zMax += margin
	const dz = math.max(zMax - zMin, 1e-3)
	const f = -dir
	const sx = 1 / half
	return {
		matrix = {
			right.x * sx, upv.x * sx, f.x / dz, 0,
			right.y * sx, upv.y * sx, f.y / dz, 0,
			right.z * sx, upv.z * sx, f.z / dz, 0,
			-vector.dot(right, center) * sx, -vector.dot(upv, center) * sx, (-vector.dot(f, center) - zMin) / dz, 1,
		},
		dz = dz,
		half = half,
	}
end

const function nextPowerOfTwo(n: number): number
	local p = 64
	while p < n do
		p *= 2
	end
	return p
end

--[[
	Bakes the shadows of the `static` models of the scene (a World or a plain table scene) into a shadow map of its own. See the header for the options.
	Waits for the GPU: do it at load time.
]]
function module.bake(renderer: any, sc: any, options: { resolution: number?, texelsPerUnit: number?, margin: number? }?): (boolean, string?)
	const o: { resolution: number?, texelsPerUnit: number?, margin: number? } = options or {}
	if sc.sun == nil then
		return false, "the scene has no sun (set world.sun = scene.Sun.new() or world:setSun())"
	end
	const sun = Sun.from(sc.sun)
	if not sun.enabled then
		return false, "the sun is disabled"
	end
	const state = stateOf(sc)
	const ctx = ensureContext(renderer, state, Environment.from(sc.environment))
	if ctx == nil then
		return false, state.failure
	end

	const objects: { any } = sc.objects or {}
	local statics: { { source: any, obj: Model.Model, world: Matrix.Matrix, sphere: Sphere } } = {}
	const all: { Sphere } = {}
	for _, source in objects do
		const obj = Model.from(source)
		const sphere = module.sphere(obj)
		if sphere ~= nil and obj.visible then
			table.insert(all, sphere)
			if obj.static and casts(obj) then
				table.insert(statics, { source = source, obj = obj, world = obj:getMatrix(), sphere = sphere })
			end
		end
	end
	if #statics == 0 then
		ctx:clearBaked()
		state.baked = nil
		return true, "nothing to bake: no visible model has static = true"
	end

	const dir = sun:direction()
	const spheres: { Sphere } = {}
	for _, s in statics do
		table.insert(spheres, s.sphere)
	end
	-- the depth range also has to cover the receivers (the dynamic models too), with a margin for the ones that move
	const first = fit(dir, spheres, spheres, 0, nil)
	const margin = o.margin or math.max(2, first.half * 0.5)
	const f = fit(dir, spheres, all, margin, nil)

	local want = o.resolution
	if want == nil and o.texelsPerUnit ~= nil then
		want = nextPowerOfTwo(math.ceil(2 * f.half * o.texelsPerUnit))
	end
	want = want or 4096

	const casterList: { any } = {}
	const members: { [any]: Member } = {}
	for _, s in statics do
		const alpha = s.obj:getAlpha()
		table.insert(casterList, { model = s.obj.model, matrix = Matrix.mul(f.matrix, s.world), alpha = alpha })
		members[s.source] = { cframe = s.obj.cframe, size = s.obj.size, visible = s.obj.visible, alpha = alpha }
	end
	const used: number = ctx:bake(casterList, want, Environment.from(sc.environment).bakedSoftness)
	const texel = 2 * f.half / used -- world size of one texel
	state.baked = { members = members, matrix = f.matrix, dz = f.dz, dir = dir, resolution = used, texel = texel }
	state.warned = {} -- a fresh bake: warnings may be shown again
	local message = `baked {#statics} static model(s) into a {used}x{used} shadow map covering {string.format("%.1f", 2 * f.half)} world units ({string.format("%.4f", texel)} units per texel)`
	if used < want then
		message ..= `; {want} was asked but this device allows {used} (use fewer / smaller static models or accept the coarser texels)`
	end
	return true, message
end

-- Drops the baked map: static models are shadowed dynamically again.
function module.unbake(sc: any)
	const state = states[sc]
	if state ~= nil and state.ctx ~= nil then
		state.ctx:clearBaked()
	end
	if state ~= nil then
		state.baked = nil
	end
end

function module.isBaked(sc: any): boolean
	const state = states[sc]
	return state ~= nil and state.baked ~= nil
end

-- Frees the shadow maps of the scene (they live as long as the renderer otherwise).
function module.release(sc: any)
	const state = states[sc]
	if state ~= nil then
		if state.ctx ~= nil then
			state.ctx:destroy()
		end
		states[sc] = nil
	end
end

--[[
	Per frame, called by render.luau when the scene has a sun: decides which models cast into the dynamic map, fits it, hands the casters and the sun data to the
	shadow context. items: { { source, model = Model, world = Matrix, lod = number?, pose = Pose? } } (lod / pose: the level of detail and the pose the model is drawn with, so its shadow matches). Returns the frame data for shadowFor (nil: shadows are not available, no sun lighting).
]]
function module.prepare(renderer: any, sc: any, sun: Sun.Sun, items: { any }, camPos: vector?): Frame?
	const env = Environment.from(sc.environment)
	const state = stateOf(sc)
	const ctx = ensureContext(renderer, state, env)
	if ctx == nil then
		return nil
	end
	const daylight = sun:daylight()
	const dir = sun:direction()
	local baked = state.baked
	if baked ~= nil and vector.dot(baked.dir, dir) < 0.99999 then
		warnOnce(state, "moved", "the sun moved after world:bake(): the static models are shadowed dynamically until you bake again")
		baked = nil
	end

	local hasStatic = false
	const shadowing = env.shadows and daylight > 0.01
	const casters: { any } = {}
	local dynVP: Matrix.Matrix? = nil
	local dynBias = env.bias
	local dynSlope = 0
	if shadowing then
		const spheres: { Sphere } = {}
		const all: { Sphere } = {}
		const dynamic: { any } = {}
		const fades: { number } = {} -- per dynamic caster: 1 = full shadow, less = fading out with the distance
		-- the range of the dynamic map around the camera (env.shadowDetail): casters beyond it are left out, the last quarter fades them out
		const range = if camPos ~= nil and env.shadowDetail > 0 then ctx.dyn.size / (2 * env.shadowDetail) else math.huge
		for _, item in items do
			const obj: Model.Model = item.model
			const sphere = module.sphere(obj)
			if sphere ~= nil then
				if obj.static then
					hasStatic = true
				end
				const member = if baked ~= nil and obj.static then baked.members[item.source] else nil
				if member ~= nil then
					if member.cframe ~= obj.cframe or member.size ~= obj.size or member.visible ~= obj.visible or member.alpha ~= obj:getAlpha() then
						warnOnce(state, "stale", "a static model changed after world:bake(); its old shadow stays in the baked map - call world:bake() again")
					end
				elseif obj.static and baked ~= nil and casts(obj) then
					warnOnce(state, "added", "a static model was added after world:bake(); it is shadowed dynamically until you bake again")
				end
				local near = true
				local fade = 1.0
				if camPos ~= nil and range < math.huge then
					const gap = vector.magnitude(sphere.center - camPos) - sphere.radius -- distance from the camera to the model's surface
					near = gap < range * 1.5
					fade = math.clamp((range - gap) / (0.25 * range), 0, 1)
				end
				if near and (obj.receiveShadow or casts(obj)) then
					table.insert(all, sphere)
				end
				if casts(obj) and member == nil and fade > 0.04 then
					table.insert(spheres, sphere)
					table.insert(dynamic, item)
					table.insert(fades, fade)
				end
			end
		end
		if baked == nil and hasStatic and state.baked == nil then
			warnOnce(state, "unbaked", "this scene has static models but world:bake(renderer) was not called: they are shadowed dynamically")
		end
		if #dynamic > 0 then
			const f = fit(dir, spheres, all, 0, ctx.dyn.size)
			dynVP = f.matrix
			dynBias = env.bias / f.dz
			dynSlope = SLOPE_SAFETY * (2 * f.half / ctx.dyn.size) / f.dz * reachOf(env.softness) -- depth change over the blur's reach on a 45 degree slope
			for index, item in dynamic do
				table.insert(casters, { model = item.model.model, matrix = Matrix.mul(f.matrix, item.world), alpha = item.model:getAlpha() * fades[index], lod = item.lod, pose = item.pose })
			end
		end
	end

	const occlusion = env:occlusion()
	const color = sun.color
	local ambient = env.ambient
	-- the hue of the ambient light of the moving models comes (partly) from the baked indirect light, so their shadows are tinted like the lightmap's: same brightness, other hue
	const bounce = ctx.lightmapColor :: { number }?
	if bounce ~= nil and env.lightmapTint > 0 then
		const bakedLum = 0.2126 * bounce[1] + 0.7152 * bounce[2] + 0.0722 * bounce[3]
		const wantLum = 0.2126 * ambient[1] + 0.7152 * ambient[2] + 0.0722 * ambient[3]
		if bakedLum > 1e-4 then
			const k = env.lightmapTint
			const s = wantLum / bakedLum
			ambient = { ambient[1] + (bounce[1] * s - ambient[1]) * k, ambient[2] + (bounce[2] * s - ambient[2]) * k, ambient[3] + (bounce[3] * s - ambient[3]) * k }
		end
	end
	const light = sun.intensity * daylight
	const night = env.nightAmbient + (1 - env.nightAmbient) * daylight
	const ambientScale = night * env.ambientIntensity
	ctx:setFrame({
		casters = casters,
		sun = { color[1] * light, color[2] * light, color[3] * light },
		ambient = { ambient[1] * ambientScale, ambient[2] * ambientScale, ambient[3] * ambientScale },
		strength = math.clamp(env.shadowStrength, 0, 1),
		bias = dynBias,
		bakedBias = if baked ~= nil then env.bias / baked.dz else env.bias,
		slope = dynSlope,
		bakedSlope = if baked ~= nil then SLOPE_SAFETY * baked.texel / baked.dz * reachOf(env.bakedSoftness) else 0,
		softness = env.softness,
		bakedSoftness = env.bakedSoftness,
		fill = env.shadowFill,
		fillRadius = env.shadowFillRadius,
		tint = env.shadowTint,
		occlusionDirect = if occlusion ~= nil then occlusion.directLight else 0,
	})
	return {
		ctx = ctx,
		dynVP = if module.debug.dynamic then dynVP else nil,
		bakedVP = if baked ~= nil and shadowing and module.debug.baked then baked.matrix else nil,
	}
end

-- The `shadow` argument of renderer:drawModel for one model (world: its model -> world matrix). occlusion: the handle of Renderer:drawOcclusion when the model
-- is darkened by ambient occlusion (nil = it is not). lightmap: the scale of the lightmap atlas (lightmap.luau) when the model is drawn with its lightmapped copy:
-- its sun and sky light then come from the atlas, which already holds the shadows of the static models, so only the dynamic map is read for it, UNLESS the atlas was baked
-- with sunShadows = "Map" (ctx.sunFromMap): it holds the sun without shadows and the baked map shadows it, like every other model.
function module.shadowFor(frame: Frame, obj: Model.Model, world: Matrix.Matrix, occlusion: any?, lightmap: number?): any
	if not obj.receiveShadow then
		return { ctx = frame.ctx, occlusion = occlusion, lightmap = lightmap } -- lit by the sun, no shadows on it
	end
	return {
		ctx = frame.ctx,
		occlusion = occlusion,
		lightmap = lightmap,
		-- a model that is itself in the dynamic map gets no fill: its own faces, nearer to the sun, would darken the ones behind them in patches that come and go with the angle.
		-- The fill is for what the moving models stand on and next to (the static, baked scenery)
		noFill = casts(obj) and not (obj.static and frame.bakedVP ~= nil),
		dyn = if frame.dynVP ~= nil then Matrix.mul(frame.dynVP, world) else nil,
		baked = if frame.bakedVP ~= nil and (lightmap == nil or frame.ctx.sunFromMap == true) then Matrix.mul(frame.bakedVP, world) else nil,
	}
end

return module
