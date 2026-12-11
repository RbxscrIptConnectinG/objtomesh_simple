--!strict
--[[
	scene/render.luau - draws a World (or a plain table scene) into a pixel rect of the renderer. Called by the ViewportFrame element.

	Drawing order: models without shaders share one depth buffer and occlude each other (transparent ones are drawn last, far to near).
	Transparent models and models WITH shaders come after those, together far to near (by the middle of their geometry), so a transparent model in front of a model
	with shaders blends over it. A model with shaders gets its own layer, which first receives the depth of the opaque models, so those hide it where they are in front.
	While a screenshot is taken every model (and its highlight) is marked (renderer:markOwner), so it becomes a layer of its own in the BOB file (renderer/capture.luau).
	Highlights are drawn after all models of the view (Renderer:drawHighlight: a fill over the model and a smooth round outline around it, in a layer of their own).
	Models in front hide a highlight with depthMode "Occluded" (the fill and the outline), "AlwaysOnTop" highlights are over everything.
	Lighting is per model and ignores non-uniform scaling of the normals (use a uniform size when it matters).
	With a sun (scene.sun, see entities/sun.luau) the models are lit by it per pixel and shadowed (shadows.luau); without one the old lighting is used.
	scene.environment (entities/environment.luau) sets the ambient light, the shadow quality and the ambient occlusion, which darkens the ambient light of the opaque
	models (Renderer:drawOcclusion, drawn before the models). It also sets the level of detail: environment.lodDistance (see environment.luau) picks LOD 0, 1, 2 ... of a model
	by its distance from the camera (a model's own `lod` field overrides it); a model's `pose` moves its bones (renderer/skeleton.luau).
	scene.skybox (skybox.luau) is drawn first, behind the models (Renderer:drawSky).
]]

const Camera = require("./entities/camera")
const Light = require("./entities/light")
const Model = require("./entities/model")
const Sun = require("./entities/sun")
const Environment = require("./entities/environment")
const Matrix = require("./matrix")
const Shadows = require("./shadows")
const Lightmap = require("./lightmap")
const Skybox = require("./skybox")

-- Callbacks the UI hands to render(): they know how to resolve textures, interpolation names and so on.
export type RenderHooks = {
	texture: (value: any) -> any,
	interpolation: (value: any) -> number,
	method: (value: any) -> string,
	highlight: (value: any) -> any,
	material: (object: any, camera: { number }) -> any, -- maps / values of one model -> material table of drawModel (nil = none)
	defaultInterpolation: number,
}

type DrawItem = {
	source: any, -- the model table (Model or plain table); also the key of its layer history
	model: Model.Model,
	mvp: Matrix.Matrix,
	world: Matrix.Matrix, -- model -> world
	shadow: any?, -- the `shadow` argument of drawModel (only with a sun)
	light: { number },
	camera: { number }, -- camera position in the model's space (for specular)
	color: { number },
	alpha: number,
	depth: number, -- distance along the camera's look direction
	effects: { any }?,
	lod: number, -- level of detail, 0 = the best
	pose: any?, -- the Pose of a skinned model
	detail: { lod: number, pose: any? }, -- the same, as the argument of drawModel / drawHighlight
	lightmapModel: any?, -- the renderer model copy with the lightmap uv set (the model is baked, see lightmap.luau); drawn instead of `model.model`
	label: string, -- the layer name in a screenshot
	key: number, -- identifies the model in a screenshot (renderer/capture.luau)
}

const module = {}

-- The level of detail of a model: its own `lod`, else one level per `lodDistance` of distance between the camera and the middle of the model (the last level at most).
const function pickLod(obj: Model.Model, sphere: Shadows.Sphere?, camPos: vector, lodDistance: number): number
	const rendererModel: any = obj.model
	const count: number = rendererModel.lodCount or 1
	if count <= 1 then
		return 0
	end
	if obj.lod ~= nil then
		return math.clamp(math.floor(obj.lod), 0, count - 1)
	end
	if lodDistance <= 0 then
		return 0
	end
	const center = if sphere ~= nil then sphere.center else obj.cframe.Position
	return math.min(count - 1, math.floor(vector.magnitude(center - camPos) / lodDistance))
end

--[[
	Draws `sc` (a World or a plain table { camera =, light =, objects = }) into the pixel rect (x, y, w, h) with renderer:drawModel / beginLayer.
	hooks: see RenderHooks. Returns the number of models drawn.
]]
function module.render(renderer: any, sc: any, x: number, y: number, w: number, h: number, hooks: RenderHooks): number
	if w <= 0 or h <= 0 then
		return 0
	end
	const camera = Camera.from(sc.camera)
	const light = Light.from(sc.light)
	const aspect = w / math.max(h, 1)
	const viewProj = camera:viewProjection(aspect)
	const camCf = camera.cframe
	const camPos, camLook = camCf.Position, camCf.LookVector
	-- a sun replaces the light: it lights with ambient + shadows (shadows.luau); without one the old lighting stays
	const env = Environment.from(sc.environment)
	const sun = Sun.from(sc.sun) -- (a default sun when there is none; sunOn says whether it counts)
	const sunOn = sc.sun ~= nil and sun.enabled
	const lightDir = if sunOn then sun:direction() else light:worldDirection(camCf)

	-- a screenshot is being taken: label every model (renderer:markOwner), so each one becomes a layer of its own in the BOB file
	const capturing = renderer.capturing == true
	const captureGroup = {}
	const function own(item: DrawItem)
		if capturing then
			renderer:markOwner(item.label, captureGroup, item.key)
		end
	end

	const plain: { DrawItem } = {}
	const blended: { DrawItem } = {}
	const layered: { DrawItem } = {}
	const objects: { any } = sc.objects or {}
	local keyCount = 0
	for _, source in objects do
		const obj = Model.from(source) -- a Model is used as it is; a plain table is read into a temporary one
		keyCount += 1
		if obj.visible and obj.model ~= nil then
			const cf = obj.cframe
			const objLight = cf:VectorToObjectSpace(lightDir)
			const camLocal = obj:toModelSpace(camPos)
			const color = obj.color
			const alpha = obj:getAlpha()
			const worldMatrix = obj:getMatrix()
			const sphere = Shadows.sphere(obj)
			const lod = pickLod(obj, sphere, camPos, env.lodDistance)
			const item: DrawItem = {
				source = source,
				model = obj,
				mvp = Matrix.mul(viewProj, worldMatrix),
				world = worldMatrix,
				shadow = nil,
				light = { objLight.x, objLight.y, objLight.z },
				camera = { camLocal.x, camLocal.y, camLocal.z },
				color = { color[1], color[2], color[3], alpha },
				alpha = alpha,
				depth = vector.dot((if sphere ~= nil then sphere.center else cf.Position) - camPos, camLook), -- the middle of the geometry, not the model's origin
				effects = nil,
				lod = lod,
				pose = obj.pose,
				detail = { lod = lod, pose = obj.pose },
				label = if obj.name ~= nil and obj.name ~= "" then `Model "{obj.name}"` else `Model {keyCount}`,
				key = keyCount,
			}
			if obj.shaders ~= nil then
				const list = renderer:effectsFor(obj.shaders)
				if #list > 0 then
					item.effects = list
				end
			end
			if item.effects ~= nil then
				table.insert(layered, item)
			elseif alpha < 1 then
				table.insert(blended, item)
			else
				table.insert(plain, item)
			end
		end
	end

	local shadowFrame: Shadows.Frame? = nil -- (kept for the volumetric light below)
	if sunOn then
		const all: { any } = {}
		for _, list in { plain, blended, layered } do
			for _, item in list do
				table.insert(all, item)
			end
		end
		const frame = Shadows.prepare(renderer, sc, sun, all, camPos)
		shadowFrame = frame
		if frame ~= nil then
			-- ambient occlusion of the opaque models (before any model is drawn: it is an offscreen image the model shaders read)
			local occlusion: any = nil
			const settings = env:occlusion()
			if settings ~= nil and #plain > 0 then
				const models: { any } = {}
				for _, item in plain do
					table.insert(models, { model = item.model.model, mvp = item.mvp, doubleSided = item.model.doubleSided, lod = item.lod, pose = item.pose })
				end
				occlusion = renderer:drawOcclusion(x, y, w, h, models, {
					tanHalfY = math.tan(math.rad(camera.fov) / 2), far = camera.far,
					radius = settings.radius, intensity = settings.intensity, power = settings.power, bias = settings.bias,
					samples = settings.samples, blur = settings.blur, resolution = settings.resolution,
				})
			end
			const opaque: { [any]: boolean } = {}
			for _, item in plain do
				opaque[item] = true
			end
			for _, item in all do
				const baked, scale = Lightmap.lookup(sc, item.source, item.model, renderer)
				if baked ~= nil then
					item.lightmapModel = baked
					item.detail = { lod = 0, pose = item.pose } -- the copy has the uv set for LOD 0
				end
				item.shadow = Shadows.shadowFor(frame, item.model, item.world, if opaque[item] then occlusion else nil, scale)
			end
		end
	end

	const function farToNear(a: DrawItem, b: DrawItem): boolean
		return a.depth > b.depth
	end

	local drawn = 0
	-- clear: what is reset in the view before the model: "all" (depth + stencil: the first model), "none" (keep the depth, so models occlude each other).
	-- pass: nil | "depth" (only the model's depth, see Renderer:drawModel)
	const function draw(item: DrawItem, clear: string, pass: string?)
		own(item) -- (does nothing inside a shader layer)
		const obj = item.model
		const texture = hooks.texture(obj.texture)
		const interp = if obj.interpolation ~= nil then hooks.interpolation(obj.interpolation) else hooks.defaultInterpolation
		renderer:drawModel(
			item.lightmapModel or obj.model, x, y, w, h, item.mvp, item.light, item.color, texture, obj.doubleSided,
			interp, hooks.method(obj.transparencyMethod), nil, clear, hooks.material(item.source, item.camera), item.shadow, pass, item.detail
		)
		if pass == nil then
			drawn += 1
		end
	end

	-- 0. the sky, behind everything (scene.skybox, see skybox.luau; the models reset the depth only, so it stays)
	const skybox: any = sc.skybox
	if skybox ~= nil and Skybox.isSkybox(skybox) then
		local skySun: Skybox.SkySun? = nil
		if sunOn and sun.visible then
			const c = sun.color
			const peak = math.max(c[1], c[2], c[3], 0.001)
			skySun = { direction = sun:direction(), color = { c[1] / peak, c[2] / peak, c[3] / peak }, size = sun.size, glow = sun.glow }
		end
		(skybox :: Skybox.Skybox):draw(renderer, x, y, w, h, camCf, camera.fov, skySun)
	end
	-- 1. opaque models without shaders share the depth buffer
	local first = true
	for _, item in plain do
		draw(item, if first then "all" else "none", nil)
		first = false
	end
	-- 2. transparent models and models with shaders, all together far to near (painter's order): a transparent model in front of a model with shaders is
	--    drawn after that model's layer and blends over it; one behind it is drawn before and the layer covers it
	const later: { DrawItem } = {}
	for _, list in { blended, layered } do
		for _, item in list do
			table.insert(later, item)
		end
	end
	table.sort(later, farToNear)
	for _, item in later do
		if item.effects == nil then
			draw(item, if first then "all" else "none", nil)
			first = false
		else
			own(item)
			renderer:beginLayer({ x, y, w, h }, item.effects, item.source) -- a fresh layer has a fresh depth buffer ...
			local clean = true
			for _, other in plain do -- ... that first receives the depth of the opaque models, so those hide the parts of this model that are behind them
				draw(other, if clean then "all" else "none", "depth")
				clean = false
			end
			draw(item, if clean then "all" else "none", nil)
			renderer:endLayer()
			-- the layer is pasted over the view without depth: put the model's depth into the main buffer too, so models drawn after it (closer ones) are tested against it
			draw(item, if first then "all" else "none", "depth")
			first = false
		end
	end
	-- 2b. volumetric light (sun shafts): added over the picture after every model, see environment.volLighting
	if sunOn then
		const vol = env:volumetric()
		const daylight = sun:daylight()
		if vol ~= nil and daylight > 0.001 then
			const models: { any } = {}
			for _, item in plain do
				table.insert(models, { model = item.model.model, mvp = item.mvp, doubleSided = item.model.doubleSided, lod = item.lod, pose = item.pose })
			end
			const toSun = sun:direction()
			const c = sun.color
			const peak = math.max(c[1], c[2], c[3], 0.001)
			const k = vol.intensity * daylight
			local shadow: any = nil
			if vol.mode == "Shadow" and shadowFrame ~= nil and (shadowFrame.dynVP ~= nil or shadowFrame.bakedVP ~= nil) then
				-- the rays go through the shadow maps: the matrices take VIEW space (x right, y down, z forward, at the camera) to the clip space of the maps, so the
				-- shader only has to scale the view ray (column major: the columns are right, down, forward and the camera's place)
				const r, u, f, p = camCf.RightVector, camCf.UpVector, camLook, camPos
				const toWorld = { r.x, r.y, r.z, 0, -u.x, -u.y, -u.z, 0, f.x, f.y, f.z, 0, p.x, p.y, p.z, 1 }
				shadow = {
					ctx = shadowFrame.ctx,
					dyn = if shadowFrame.dynVP ~= nil then Matrix.mul(shadowFrame.dynVP, toWorld) else nil,
					baked = if shadowFrame.bakedVP ~= nil then Matrix.mul(shadowFrame.bakedVP, toWorld) else nil,
				}
			end
			renderer:drawVolumetric(x, y, w, h, models, {
				tanHalfY = math.tan(math.rad(camera.fov) / 2), far = camera.far,
				sunView = { vector.dot(toSun, camCf.RightVector), -vector.dot(toSun, camCf.UpVector), vector.dot(toSun, camLook) },
				tint = { c[1] / peak * vol.tint[1] * k, c[2] / peak * vol.tint[2] * k, c[3] / peak * vol.tint[3] * k },
				scatter = 1, samples = vol.samples, reach = vol.reach, decay = vol.decay, spread = vol.spread,
				density = vol.density, maxDistance = vol.maxDistance, resolution = vol.resolution,
				shadow = shadow, anisotropy = vol.anisotropy,
			})
		end
	end
	-- 3. highlights come after ALL models of the view, each in a layer of its own that is pasted over the picture. The other models go into its mask, so those in
	--    front hide it ("Occluded"); with "AlwaysOnTop" nothing hides it.
	const everything: { DrawItem } = {}
	for _, list in { plain, blended, layered } do
		for _, item in list do
			table.insert(everything, item)
		end
	end
	for _, item in everything do
		const highlight = hooks.highlight(item.model.highlight)
		if highlight ~= nil then
			own(item)
			const occluders: { any } = {}
			if not highlight.onTop then
				for _, other in everything do
					if other ~= item then
						table.insert(occluders, { model = other.model.model, mvp = other.mvp, doubleSided = other.model.doubleSided, lod = other.lod, pose = other.pose })
					end
				end
			end
			renderer:drawHighlight(item.model.model, x, y, w, h, item.mvp, highlight, item.model.doubleSided, occluders, item.source, item.detail)
		end
	end
	if capturing then
		renderer:markResume()
	end
	return drawn
end

return module
