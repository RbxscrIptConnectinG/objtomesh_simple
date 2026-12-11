--[[
	renderer/drawing.luau - Frame loop and the drawing API: beginFrame, clip, quad, triangles, drawModel.
]]

const vk = require("./vk")
const C = vk.C

const UI_STRIDE = require("../configs/renderer").UI_STRIDE
const packColor = require("./core").packColor

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

--------------------------------------------------------------------------
-- Frame loop / drawing API
--------------------------------------------------------------------------

function methods:setClearColor(r: number, g: number, b: number, a: number?)
	self.clearColor = { r, g, b, a or 1 }
end

function methods:getSize(): (number?, number?)
	return self.width, self.height
end

function methods:waitIdle()
	self.L.vkDeviceWaitIdle(self.dev)
end

-- Returns false when the frame must be skipped (minimized / swapchain being rebuilt).
function methods:beginFrame(): boolean
	const L, dev = self.L, self.dev
	const fbw, fbh = self.window:getFramebufferSize()
	if fbw == 0 or fbh == 0 then
		return false
	end
	-- compare with the window size the swapchain was built for, not with its extent: the surface can report a different extent than the
	-- window (clamping, a stale value right after a restore), which used to rebuild the swapchain on every single frame
	if self.needsRecreate or fbw ~= self.fbw or fbh ~= self.fbh then
		if not self:_recreateSwapchain() then
			return false
		end
	end

	const f = self.frame
	vk.check(L.vkWaitForFences(dev, 1, self.fenceArrs[f], 1, vk.U64_MAX), "vkWaitForFences")
	const r = L.vkAcquireNextImageKHR(dev, self.sc.handle, vk.U64_MAX, self.imageAvailable[f], nil, self.idxOut)
	if r == C.ERROR_OUT_OF_DATE then
		self.needsRecreate = true
		return false
	end
	vk.check(r, "vkAcquireNextImageKHR")
	if r == C.SUBOPTIMAL then
		self.needsRecreate = true -- finish this frame, rebuild afterwards
	end
	vk.check(L.vkResetFences(dev, 1, self.fenceArrs[f]), "vkResetFences")

	self.imageIndex = self.idxOut:readu32(0)
	self.shadowCount = 0 -- uniform entries of the sun / shadow data used so far this frame
	self.skinCount = 0 -- the same for bone palettes (skin.luau)
	self.shadowFrame += 1
	self.vcount, self.cur = 0, nil
	self.dither = false
	self.cmds = self.root
	table.clear(self.root)
	table.clear(self.layerStack)
	table.clear(self.clipStack)
	self.clip = { 0, 0, self.width, self.height }
	self.frameActive = true
	-- a screenshot was asked for (requestCapture): this frame is the one captured, its commands are labelled by owner (markOwner)
	self.capturing = self.captureReq ~= nil
	self.captureSkipOverlays = self.capturing and self.captureReq.skipOverlays == true
	self.captureMarks = {}
	return true
end

function methods:pushClip(x: number, y: number, w: number, h: number)
	table.insert(self.clipStack, self.clip)
	const c = self.clip
	const x0, y0 = math.max(c[1], x), math.max(c[2], y)
	const x1, y1 = math.min(c[1] + c[3], x + w), math.min(c[2] + c[4], y + h)
	self.clip = { x0, y0, math.max(0, x1 - x0), math.max(0, y1 - y0) }
end

-- Replaces the whole clip state with an absolute rectangle {x, y, w, h}. Reuse the same table for widgets that
-- share a clip: quads with the identical table are batched into one draw call.
function methods:setClipRect(rect: { number })
	self.clip = rect
end

function methods:popClip()
	self.clip = table.remove(self.clipStack) or { 0, 0, self.width, self.height }
end

-- How the quads drawn from now on handle alpha: "blend" (default, alpha blending) | "dither" (4x4 dot pattern, alpha picks how many
-- dots are drawn; no blending). Reset to "blend" at the start of every frame; set it back after drawing.
function methods:setQuadMethod(method: string?)
	self.dither = (method == "dither")
end

function methods:quad(x: number, y: number, w: number, h: number, r: number, g: number, b: number, a: number,
	tex: any?, u0: number?, v0: number?, u1: number?, v1: number?, interp: number?)
	if w <= 0 or h <= 0 or a <= 0 or self.vcount + 6 > self.maxVerts then
		return
	end
	tex = tex or self.white
	local cur = self.cur
	interp = interp or 0
	const dither = self.dither == true
	if not cur or cur.tex ~= tex or cur.clip ~= self.clip or cur.interp ~= interp or cur.dither ~= dither then
		cur = { kind = "quads", tex = tex, interp = interp, dither = dither, clip = self.clip, first = self.vcount, count = 0 }
		table.insert(self.cmds, cur)
		self.cur = cur
	end
	const U0, V0, U1, V1 = u0 or 0, v0 or 0, u1 or 1, v1 or 1
	const col = packColor(r, g, b, a)
	const buf = self.cpu
	local off = self.vcount * UI_STRIDE
	const x2, y2 = x + w, y + h
	const function vert(px: number, py: number, u: number, v: number)
		buffer.writef32(buf, off, px)
		buffer.writef32(buf, off + 4, py)
		buffer.writef32(buf, off + 8, u)
		buffer.writef32(buf, off + 12, v)
		buffer.writeu32(buf, off + 16, col)
		off += UI_STRIDE
	end
	vert(x, y, U0, V0)
	vert(x2, y, U1, V0)
	vert(x, y2, U0, V1)
	vert(x2, y, U1, V0)
	vert(x2, y2, U1, V1)
	vert(x, y2, U0, V1)
	cur.count += 6
	self.vcount += 6
end

-- Draws a triangle list from vertices that are already in the UI vertex layout (20 bytes each: x y u v as f32, then r g b a as u8), e.g. the
-- output of Dear ImGui (see ui/imgui/). verts: buffer holding `count` vertices (count % 3 == 0) starting at byteOffset (default 0), so one buffer can
-- serve many draws. Uses the current clip. Returns false (and draws nothing) when the per-frame vertex capacity (Options.maxVertices) would be exceeded.
function methods:triangles(tex: any?, verts: buffer, count: number, byteOffset: number?): boolean
	if count <= 0 then
		return true
	end
	if self.vcount + count > self.maxVerts then
		self.droppedVerts = (self.droppedVerts or 0) + count
		return false
	end
	tex = tex or self.white
	local cur = self.cur
	if not cur or cur.tex ~= tex or cur.clip ~= self.clip or cur.interp ~= 0 or cur.dither ~= false then
		cur = { kind = "quads", tex = tex, interp = 0, dither = false, clip = self.clip, first = self.vcount, count = 0 }
		table.insert(self.cmds, cur)
		self.cur = cur
	end
	buffer.copy(self.cpu, self.vcount * UI_STRIDE, verts, byteOffset or 0, count * UI_STRIDE)
	cur.count += count
	self.vcount += count
	return true
end

-- Numbers about the renderer for debugging (swapchain, presentation, per-frame load); see ui/imgui/debug.luau.
function methods:getDebugInfo(): { [string]: any }
	return {
		api = self.api or "vulkan", -- "vulkan" | "openGL"
		glContext = self.contextVersion, -- openGL: { major, minor } of the context
		glsl = self.glsl, -- openGL: the GLSL version the shaders are compiled with
		width = self.width, height = self.height, fbw = self.fbw, fbh = self.fbh,
		transparent = self.transparent, transparentActive = self.transparentActive,
		compositeAlpha = self.compositeAlpha, supportedCompositeAlpha = self.supportedCompositeAlpha,
		sizeRetries = self.sizeRetries or 0,
		vertices = self.vcount, maxVertices = self.maxVerts, droppedVertices = self.droppedVerts or 0,
		commands = #self.cmds, layerDepth = #self.layerStack,
		clearColor = self.clearColor,
	}
end

--[[
	Draws a model inside the pixel rect (x, y, w, h), clipped by the current clip.
	mvp:   16 numbers, column-major (clip-space transform incl. Vulkan Y flip)
	light: {x, y, z} light direction in *object space* (unit length)
	color: {r, g, b, a}   (multiplied with the texture)
	texture: optional Texture (nil = untextured / white)
	highlight: nil | { fill = {r,g,b,a}, outline = {r,g,b,a}, thickness = px (up to 32), style = "Round" | "Miter" | "Bevel" (outline corners, default Round), onTop = boolean (true = depthMode "AlwaysOnTop") }: drawn right after the model with drawHighlight
	          (below), without other models that could hide it. A view with several models calls drawHighlight itself, once all models are drawn.
	method: "blend" (default, alpha blending) | "dither" (4x4 dot pattern, alpha picks how many dots; alpha-only texture cutouts included)
	interp: texture interpolation id: 0 Linear (default), 1 Nearest Neighbor, 2 Cubic (Catmull-Rom), 3 Cubic B-spline, 4 Mitchell, 5 Lanczos-3
	doubleSided: false = back faces are culled (counter-clockwise triangles are front faces), anything else = drawn
	material: nil | { normal, roughness, metalness, occlusion = Texture?, roughnessValue = number?, metalnessValue = number?, occlusionStrength = number?,
	         invertGreen = boolean?, force = boolean? (light with the material shader even without maps: roughness / metalness values), camera = {x, y, z} (camera position in object space; needed for the specular highlight) }
	         - maps are textures (red channel; the normal map is tangent space, see libs/luau/framework/renderer/shaders/material.glsl). Without any map the model is lit as before.
	pass: nil (draw the model and its highlight) | "depth" (only write the model's depth, no colour: puts the model into the depth buffer so later draws are occluded by it)
	shadow: nil | { ctx = ShadowContext, dyn = matrix?, baked = matrix?, occlusion = handle? } - the model is lit by the sun of the context and shadowed (see shadows.luau): dyn / baked are the
	        16-number matrices object space -> clip space of the dynamic / baked shadow map (nil = does not receive from that map). nil = the old lighting.
	clear: what is reset inside the view rect before the model is drawn: "all" (default: depth + stencil) | "none" (keep the depth of the models drawn before, so several models
	       in one view occlude each other: ViewportFrame) | "stencil" (keep depth, fresh stencil)
	detail: nil | { lod = number?, pose = Pose? }: lod = the level of detail to draw (0 = the model's best, the default; a number past the last LOD draws the last one; see
	        model.lods / model.lodCount), pose = the Pose (model:newPose(), see skeleton.luau) that moves the bones of a skinned model. The same detail is used for the highlight.
]]
function methods:drawModel(model: any, x: number, y: number, w: number, h: number, mvp: { number }, light: { number }, color: { number }, texture: any?, doubleSided: boolean?, interp: number?, method: string?, highlight: any?, clear: string?, material: any?, shadow: any?, pass: string?, detail: { lod: number?, pose: any? }?)
	const first, count, skinOffset = self:_detail(model, if detail ~= nil then detail.lod else nil, if detail ~= nil then detail.pose else nil)
	const pc = buffer.create(96)
	for i = 1, 16 do
		buffer.writef32(pc, (i - 1) * 4, mvp[i])
	end
	for i = 1, 3 do
		buffer.writef32(pc, 64 + (i - 1) * 4, light[i])
	end
	buffer.writef32(pc, 76, if skinOffset ~= nil then 1 else 0) -- skinned (shaders/skin.glsl)
	for i = 1, 4 do
		buffer.writef32(pc, 80 + (i - 1) * 4, color[i])
	end
	local shadowSet: any = nil
	local shadowOffset: number? = nil
	if shadow ~= nil and shadow.ctx ~= nil then
		shadowOffset = self:_shadowEntry(shadow)
		if shadowOffset ~= nil then
			shadowSet = shadow.ctx.set
		end
	end
	table.insert(self.cmds, { kind = "model", model = model, rect = { x, y, w, h }, clip = self.clip, pc = pc, tex = texture or self.white, cull = (doubleSided == false), interp = interp or 0, dither = (method == "dither"), clear = clear, material = material, shadowSet = shadowSet, shadowOffset = shadowOffset, occlusion = if shadowOffset ~= nil then shadow.occlusion else nil, pass = pass, drawFirst = first, drawCount = count, skinOffset = skinOffset })
	self.cur = nil
	if highlight ~= nil and pass == nil then
		self:drawHighlight(model, x, y, w, h, mvp, highlight, doubleSided, nil, model, detail)
	end
end

--[[
	Draws a skybox behind everything that comes after it, into the pixel rect (x, y, w, h): call it before the drawModel calls of the view (they reset only the depth).
	atlas: the HDR texture of a Skybox (Skybox:upload(renderer), renderer:createHdrTexture) with the six faces (see shaders/sky.frag).
	o: { right = {x, y, z}, up = {x, y, z}, forward = {x, y, z} (the camera's axes, unit vectors, in the space of the sky), tanHalfY = number (tan of half the vertical field of view),
	     exposure = number? (1), tonemap = 0 | 1 | 2? (0 clamp, 1 Reinhard, 2 ACES), faceSize = number (texels of a face side),
	     orient = number? (the orientation code of the pictures, see scene/skysample.luau; 0), sun = { direction = {x, y, z} (towards the sun, in the space of the sky), radius = radians, color = {r, g, b} (display colour 0..1), glow = 0..1 }? }
]]
function methods:drawSky(atlas: any, x: number, y: number, w: number, h: number, o: any)
	self:_skyPipeline() -- (made now, not while the frame is replayed)
	const pc = buffer.create(112)
	const aspect = w / math.max(h, 1)
	const tanY = o.tanHalfY
	for i = 1, 3 do
		buffer.writef32(pc, (i - 1) * 4, o.right[i])
		buffer.writef32(pc, 16 + (i - 1) * 4, o.up[i])
		buffer.writef32(pc, 32 + (i - 1) * 4, o.forward[i])
	end
	buffer.writef32(pc, 12, tanY * aspect)
	buffer.writef32(pc, 28, tanY)
	buffer.writef32(pc, 44, o.exposure or 1)
	buffer.writef32(pc, 48, o.tonemap or 0)
	buffer.writef32(pc, 52, 0.5 / math.max(o.faceSize or 1, 1))
	buffer.writef32(pc, 56, 1 / 2.2)
	const sun = o.sun
	if sun ~= nil then
		for i = 1, 3 do
			buffer.writef32(pc, 64 + (i - 1) * 4, sun.direction[i])
			buffer.writef32(pc, 80 + (i - 1) * 4, sun.color[i])
		end
		buffer.writef32(pc, 76, sun.radius)
		buffer.writef32(pc, 92, sun.glow or 0)
	end
	buffer.writeu32(pc, 96, math.floor(o.orient or 0))
	table.insert(self.cmds, { kind = "sky", rect = { x, y, w, h }, clip = self.clip, pc = pc, tex = atlas })
	self.cur = nil
end

-- The most an outline can be wide (the effect shader searches that far around every pixel).
const MAX_HIGHLIGHT_THICKNESS = 32

-- outline style names (any case) -> the style number of the highlight shaders
const HIGHLIGHT_STYLES: { [string]: number } = { round = 0, rounded = 0, miter = 1, bevel = 2 }

const function parseHighlightEdge(edge: any): number
	if edge == nil then
		return 0
	end
	const name = if type(edge) == "string" then string.lower(edge) else nil
	if name == "smooth" then
		return 0
	elseif name == "sharp" then
		return 1
	end
	error(`highlight.edge must be "Smooth" or "Sharp" (got "{tostring(edge)}")`, 0)
end

const function parseHighlightStyle(style: any): number
	if style == nil then
		return 0
	end
	const n = if type(style) == "string" then HIGHLIGHT_STYLES[string.lower(style)] else nil
	if n == nil then
		error(`highlight.style must be "Round", "Miter" or "Bevel" (got "{tostring(style)}")`, 0)
	end
	return n
end

-- One model into the highlight mask (see shaders/highlight.frag): flag 1 = the highlighted model, 0 = a model that can hide it.
function methods:_maskModel(model: any, x: number, y: number, w: number, h: number, mvp: { number }, doubleSided: boolean?, flag: number, clear: string, detail: { lod: number?, pose: any? }?)
	const first, count, skinOffset = self:_detail(model, if detail ~= nil then detail.lod else nil, if detail ~= nil then detail.pose else nil)
	const pc = buffer.create(96)
	for i = 1, 16 do
		buffer.writef32(pc, (i - 1) * 4, mvp[i])
	end
	buffer.writef32(pc, 76, if skinOffset ~= nil then 1 else 0)
	buffer.writef32(pc, 80, flag) -- the colour's red channel
	table.insert(self.cmds, { kind = "model", model = model, rect = { x, y, w, h }, clip = self.clip, pc = pc, tex = self.white, cull = (doubleSided == false), interp = 0, dither = false, clear = clear, pass = "mask", drawFirst = first, drawCount = count, skinOffset = skinOffset })
	self.cur = nil
end

--[[
	Screen space ambient occlusion for the opaque models of a view: darkens the AMBIENT light where models come close to each other (creases, the foot of a wall).
	Call it BEFORE the models are drawn, then pass the returned handle as `shadow.occlusion` of drawModel for every model that should be darkened (they have to be lit
	by the sun, see shadows.luau; the handle is only valid for this frame).
	It is made in an offscreen layer: the models are drawn into a depth image (shaders/ao_depth.frag, 24 bit view space depth, depth tested), then effects/ssao.glsl
	(normal-oriented hemisphere samples, see the header there) and two passes of effects/ssao_blur.glsl turn it into an image of the occlusion that the model shaders
	read at their own pixel (set 6). Everything runs inside the rect only.
	x, y, w, h: the view's pixel rect, as for drawModel
	models: list of { model, mvp, doubleSided, lod = number?, pose = Pose? } - the models that are seen by the pass (mvp, lod and pose as for drawModel); an empty list returns nil
	o: {
	  tanHalfY: tan(vertical fov / 2) of the projection the mvps were made with (the horizontal one follows from w / h)
	  far: the far plane of that projection (the range of the 24 bit depth)
	  radius: world units (default 0.5)   intensity (default 1)   power (default 1.5)   bias: world units (default 0.03)
	  samples: 1..32 (default 12)   blur: 0..4 pixels (default 3)
	  resolution: nil | number | { w, h } | false (see fx.luau; a cap): the size the depth image and the occlusion are made at. 0.5 costs about a quarter and looks softer,
	              dark edges can show a little halo where the occlusion is stretched over a model's edge. blur is counted in pixels of that size.
	}
]]
function methods:drawOcclusion(x: number, y: number, w: number, h: number, models: { any }, o: any): any
	if #models == 0 or w <= 0 or h <= 0 then
		return nil
	end
	const tanY = o.tanHalfY
	const far = math.max(o.far or 1000, 0.01)
	const effects: { any } = {}
	const function add(file: string, values: { [string]: any })
		table.insert(effects, self:effectsFor({ [file] = values })[1])
	end
	-- the passes work in the pixels of the layer, which may be smaller than the window's: the view and the sampling limit are converted
	const layerW: number, layerH: number = self:workSize(o.resolution)
	const kx, ky = layerW / math.max(self.width, 1), layerH / math.max(self.height, 1)
	add("ssao.glsl", {
		view = { x * kx, y * ky, w * kx, h * ky }, tanHalf = { tanY * w / math.max(h, 1), tanY }, zRange = far, maxPixels = 96 * kx,
		radius = o.radius or 0.5, bias = o.bias or 0.03, intensity = o.intensity or 1, power = o.power or 1.5,
		count = math.clamp(math.floor(o.samples or 12), 1, 32),
	})
	const blur = math.clamp(math.floor(o.blur or 3), 0, 4)
	if blur > 0 then
		add("ssao_blur.glsl", { dir = 0, taps = blur, zRange = far })
		add("ssao_blur.glsl", { dir = 1, taps = blur, zRange = far })
	end
	const node = self:beginLayer({ x, y, w, h }, effects, {}, o.resolution)
	node.hidden = true -- an image for the model shaders, not drawn into the picture
	local first = true
	for _, m in models do
		const dFirst, dCount, skinOffset = self:_detail(m.model, m.lod, m.pose)
		const pc = buffer.create(96)
		for i = 1, 16 do
			buffer.writef32(pc, (i - 1) * 4, m.mvp[i])
		end
		buffer.writef32(pc, 76, if skinOffset ~= nil then 1 else 0)
		buffer.writef32(pc, 80, far) -- the colour's red channel: the range of the depth encoding (ao_depth.frag)
		table.insert(self.cmds, { kind = "model", model = m.model, rect = { x, y, w, h }, clip = self.clip, pc = pc, tex = self.white, cull = (m.doubleSided == false), interp = 0, dither = false, clear = if first then "all" else "none", pass = "viewz", drawFirst = dFirst, drawCount = dCount, skinOffset = skinOffset })
		first = false
	end
	self:endLayer()
	return node
end

--[[
	Volumetric light (sun shafts, environment.volLighting): draws the opaque models' depth into a layer and turns it into the light with an effect; the layer is
	pasted over the picture ADDITIVELY, so call it after the models (and the sky) of the view.
	  o.shadow given (the `shadow` table of Shadows.shadowFor, with its matrices taking VIEW SPACE (x right, y down, z forward, origin at the camera) to the clip space of
	  the shadow maps): effects/volshadow.glsl marches every pixel's view ray through the sun's shadow maps, so only the air the sun reaches glows (shafts through windows,
	  between trees, under bridges), with a phase function (`anisotropy`).
	  no o.shadow: effects/volight.glsl, screen space "god rays" (sees the sky in the picture only, needs no shadow maps).
	o: { tanHalfY, far, sunView = { right, down, forward } (direction to the sun in camera space), tint = { r, g, b }, scatter, samples, density, maxDistance, resolution,
	     shadow, anisotropy (shadow mode), reach, decay, spread (screen mode) }
]]
function methods:drawVolumetric(x: number, y: number, w: number, h: number, models: { any }, o: any)
	if w <= 0 or h <= 0 then
		return
	end
	const tanY = o.tanHalfY
	const far = math.max(o.far or 1000, 0.01)
	const layerW: number, layerH: number = self:workSize(o.resolution)
	const kx, ky = layerW / math.max(self.width, 1), layerH / math.max(self.height, 1)
	const common: { [string]: any } = {
		view = { x * kx, y * ky, w * kx, h * ky }, tanHalf = { tanY * w / math.max(h, 1), tanY }, zRange = far,
		sunView = o.sunView, tint = o.tint, scatter = o.scatter or 1, count = math.clamp(math.floor(o.samples or 32), 4, 64),
		density = o.density or 0.08, maxDistance = o.maxDistance or 60,
	}
	local effects: { any }
	local shadowEntry: number? = nil
	if o.shadow ~= nil and o.shadow.ctx ~= nil then
		-- the rays go through the sun's shadow maps (effects/volshadow.glsl)
		common.anisotropy = o.anisotropy or 0.5
		effects = self:effectsFor({ ["volshadow.glsl"] = common })
		shadowEntry = self:_shadowEntry(o.shadow)
	else
		-- screen space shafts (effects/volight.glsl)
		common.reach = o.reach or 0.9
		common.decay = o.decay or 0.95
		common.spread = o.spread or 40
		effects = self:effectsFor({ ["volight.glsl"] = common })
	end
	const node = self:beginLayer({ x, y, w, h }, effects, {}, o.resolution)
	if shadowEntry ~= nil then
		node.shadowSet, node.shadowOffset = o.shadow.ctx.set, shadowEntry
	end
	local first = true
	for _, m in models do
		const dFirst, dCount, skinOffset = self:_detail(m.model, m.lod, m.pose)
		const pc = buffer.create(96)
		for i = 1, 16 do
			buffer.writef32(pc, (i - 1) * 4, m.mvp[i])
		end
		buffer.writef32(pc, 76, if skinOffset ~= nil then 1 else 0)
		buffer.writef32(pc, 80, far)
		table.insert(self.cmds, { kind = "model", model = m.model, rect = { x, y, w, h }, clip = self.clip, pc = pc, tex = self.white, cull = (m.doubleSided == false), interp = 0, dither = false, clear = if first then "all" else "none", pass = "viewz", drawFirst = dFirst, drawCount = dCount, skinOffset = skinOffset })
		first = false
	end
	self:endLayer()
end

-- Screen rectangle (x0, y0, x1, y1, in window pixels) that surely contains a model: its bounding sphere's cube projected with mvp, nil when it cannot be told
-- (no bounds, or a corner is behind the camera: then the whole view has to be used).
const function projectedBounds(model: any, mvp: { number }, x: number, y: number, w: number, h: number): (number?, number?, number?, number?)
	const c, r = model.center, model.radius
	if c == nil or r == nil or model.skeleton ~= nil then -- (a posed model can reach out of the bounds of its bind pose)
		return nil, nil, nil, nil
	end
	local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
	for corner = 0, 7 do
		const px = c[1] + (if bit32.band(corner, 1) ~= 0 then r else -r)
		const py = c[2] + (if bit32.band(corner, 2) ~= 0 then r else -r)
		const pz = c[3] + (if bit32.band(corner, 4) ~= 0 then r else -r)
		const cw = mvp[4] * px + mvp[8] * py + mvp[12] * pz + mvp[16] -- column-major: clip = col1 * px + col2 * py + col3 * pz + col4
		if cw < 1e-4 then
			return nil, nil, nil, nil
		end
		const sx = x + ((mvp[1] * px + mvp[5] * py + mvp[9] * pz + mvp[13]) / cw * 0.5 + 0.5) * w
		const sy = y + ((mvp[2] * px + mvp[6] * py + mvp[10] * pz + mvp[14]) / cw * 0.5 + 0.5) * h
		minX, maxX = math.min(minX, sx), math.max(maxX, sx)
		minY, maxY = math.min(minY, sy), math.max(maxY, sy)
	end
	return minX, minY, maxX, maxY
end

--[[
	Highlight of a model: a fill over its visible surface and an outline around it, any width up to 32 px, with round, miter (square, sharp corners) or bevel (cut corners) style.
	It is made in its own effect layer: the models are drawn into a mask (depth tested, so only what is nearest stays), then a chain of effects turns the mask into
	fill + outline: effects/highlight_seed.glsl (every pixel of the model is a seed), effects/highlight_jump.glsl (jump flood: about log2(thickness) + 2 cheap passes
	that give every pixel the position of its nearest seed) and effects/highlight.glsl (fill, outline faded by the exact distance, occlusion). All of it runs only inside
	the model's projected bounds plus the thickness, not over the whole view.
	Draw it after the model (and after the models that may hide it: the layer is pasted over the picture).
	mvp: the model's, as for drawModel   highlight: { fill = {r,g,b,a}, outline = {r,g,b,a}, thickness = px, style = "Round" | "Miter" | "Bevel" (any case, "Rounded" too), onTop = boolean,
	  resolution = nil | number | { w, h } | false, edge = "Smooth" (default) | "Sharp" }
	edge (only matters with a lower `resolution`): "Smooth" blends the outline's distance between neighbouring small pixels, so the stairs of the small grid are not visible; "Sharp" keeps the
	  small pixels as hard pixels (fill, outline and occlusion are all decided per small pixel).
	resolution (see fx.luau; a cap, never above the window's size): the size the mask, the seeds and the jump flood work at, to save GPU time (a { 720, 720 } highlight on a 4K window
	  runs those passes at 720 x 405). The last pass (fill, outline) always runs at the window's size, reading the small images with the exact position, so the outline stays
	  smooth; the mask's silhouette (the fill's edge, the edge between the outline and a model in front) is as sharp as the small image is. thickness is always in window pixels.
	occluders: nil | list of { model, mvp, doubleSided, lod = number?, pose = Pose? }: the other models of the view; where one is in front, the model, its fill and its outline are hidden
	           (ignored with onTop = true: then the highlight is over everything). key: any table that identifies the element. detail: { lod, pose } of the highlighted model, as for drawModel.
]]
function methods:drawHighlight(model: any, x: number, y: number, w: number, h: number, mvp: { number }, highlight: any, doubleSided: boolean?, occluders: { any }?, key: any?, detail: { lod: number?, pose: any? }?)
	const style = parseHighlightStyle(highlight.style)
	const thickness = math.min(math.max(highlight.thickness or 0, 0), MAX_HIGHLIGHT_THICKNESS)
	const fill, outline = highlight.fill, highlight.outline
	const hasOutline = outline[4] > 0 and thickness > 0
	if fill[4] <= 0 and not hasOutline then
		return
	end

	-- where anything of the highlight can be: the model's projected bounds, grown by the outline
	local rx, ry, rw, rh = x, y, w, h
	const minX, minY, maxX, maxY = projectedBounds(model, mvp, x, y, w, h)
	if minX ~= nil and minY ~= nil and maxX ~= nil and maxY ~= nil then
		const pad = (if hasOutline then thickness else 0) + 3
		const x0, y0 = math.max(x, math.floor(minX - pad)), math.max(y, math.floor(minY - pad))
		const x1, y1 = math.min(x + w, math.ceil(maxX + pad)), math.min(y + h, math.ceil(maxY + pad))
		if x1 <= x0 or y1 <= y0 then
			return -- the model is not on screen
		end
		rx, ry, rw, rh = x0, y0, x1 - x0, y1 - y0
	end

	-- the chain: seeds, jump flood (steps 2^k ... 2, 1 reach 2^(k + 1) - 1 pixels, then 1 once more against flood errors), the final pass.
	-- The flood works in the pixels of the layer, which may be smaller than the window's: the thickness is converted.
	const layerW: number = self:workSize(highlight.resolution)
	const scale = layerW / math.max(self.width, 1)
	const effects: { any } = {}
	const function add(file: string, values: { [string]: any })
		table.insert(effects, self:effectsFor({ [file] = values })[1])
	end
	if hasOutline then
		const reach = thickness * scale + 1
		local top = 1
		while top * 2 - 1 < reach do
			top *= 2
		end
		add("highlight_seed.glsl", {})
		local step = top
		while step >= 1 do
			add("highlight_jump.glsl", { jump = step, style = style })
			step = math.floor(step / 2)
		end
		add("highlight_jump.glsl", { jump = 1, style = style })
	end
	add("highlight.glsl", { fillColor = fill, outlineColor = outline, thickness = thickness, occluded = if highlight.onTop then 0 else 1, style = style, sharp = parseHighlightEdge(highlight.edge), resolution = false })

	self:beginLayer({ rx, ry, rw, rh }, effects, key or model, highlight.resolution)
	local first = true
	if not highlight.onTop and occluders ~= nil then
		for _, o in occluders do
			self:_maskModel(o.model, x, y, w, h, o.mvp, o.doubleSided, 0, if first then "all" else "none", o)
			first = false
		end
	end
	self:_maskModel(model, x, y, w, h, mvp, doubleSided, 1, if first then "all" else "none", detail)
	self:endLayer()
end

const function clipToInts(clip: { number }, W: number, H: number): (number?, number?, number?, number?)
	const x0, y0 = math.max(0, math.floor(clip[1])), math.max(0, math.floor(clip[2]))
	const x1, y1 = math.min(W, math.ceil(clip[1] + clip[3])), math.min(H, math.ceil(clip[2] + clip[4]))
	return x0, y0, math.max(0, x1 - x0), math.max(0, y1 - y0)
end

function methods:_setScissor(cb: any, x: number, y: number, w: number, h: number)
	self.rect:writei32(0, x)
	self.rect:writei32(4, y)
	self.rect:writeu32(8, w)
	self.rect:writeu32(12, h)
	self.L.vkCmdSetScissor(cb, 0, 1, self.rect)
end

function methods:_setViewport(cb: any, x: number, y: number, w: number, h: number)
	const vp = self.vp
	vp:writef32(0, x)
	vp:writef32(4, y)
	vp:writef32(8, w)
	vp:writef32(12, h)
	vp:writef32(16, 0.0)
	vp:writef32(20, 1.0)
	self.L.vkCmdSetViewport(cb, 0, 1, vp)
end

return {
	methods = methods,
	clipToInts = clipToInts,
}
