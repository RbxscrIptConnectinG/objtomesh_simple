--[[
	renderer/gl/base.luau - the OpenGL backend: creation, state, buffers, textures, the push-constant emulation, targets and the frame loop's start / end.

	The recording side (quad, drawModel, beginLayer, ...) is the renderer's own (drawing.luau, layers.luau, ...): it only builds the command list. This backend replays that list with OpenGL.
	See init.luau for how the pieces fit and which methods are shared with the Vulkan renderer.

	Conventions (what makes OpenGL draw the same picture as the Vulkan renderer):
	  * The frame is drawn into an offscreen RGBA8 target of the window's size and copied to the window at the end, upside down: the shaders, matrices, viewports and scissors of the
	    Vulkan renderer put row 0 of an image at the top, OpenGL's window has row 0 at the bottom. Textures are uploaded top row first, as for Vulkan, so nothing else flips.
	  * Vulkan's clip depth is 0..1, OpenGL's -1..1: translate.luau adds one line to every vertex shader. Vulkan's "counter-clockwise" is OpenGL's clockwise for the same clip coordinates (the
	    sign of the polygon area differs), so glFrontFace(GL_CW) gives the same front faces, and the same gl_FrontFacing.
	  * Vulkan push constants are emulated with two uniform blocks (vertex = binding point 0, fragment = 1) that are filled from a 256 byte CPU copy before every draw.
	  * Descriptor sets become tables { id = <texture>, sampler = <sampler object> }; textures live on fixed units (UNITS) for every program.
]]

const glapi = require("./glapi")
const vk = require("../vk")
const fxLoader = require("../fx")
const GL = glapi.C
const ffi = zune.ffi

const rendererConfig = require("../../configs/renderer")
const UI_STRIDE = rendererConfig.UI_STRIDE
const SHADOW_DRAWS = rendererConfig.SHADOW_DRAWS
const SHADOW_STRIDE = rendererConfig.SHADOW_ENTRY_STRIDE
const SKIN_DRAWS = rendererConfig.SKIN_DRAWS
const SKIN_STRIDE = rendererConfig.SKIN_ENTRY_STRIDE
const SKIN_BLOCK = rendererConfig.SKIN_BLOCK_SIZE
const SHADOW_BLOCK = rendererConfig.SHADOW_BLOCK_SIZE
const MAX_VERTICES = rendererConfig.MAX_VERTICES

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

const RING_SIZE = 1048576 -- bytes of the push-constant ring buffer

const Texture: any = {}
Texture.__index = Texture

-- A descriptor "set" with the same texture and the nearest-neighbour sampler (made on first use).
function Texture:nearestSet(): any
	if not self.setNearest then
		self.setNearest = { id = self.view, sampler = self.renderer.samplerNearest }
	end
	return self.setNearest
end

function Texture:destroy()
	const r = self.renderer
	if not r.textures[self] then
		return
	end
	r.textures[self] = nil
	r:_deleteTexture(self.view)
end

--------------------------------------------------------------------------
-- Small helpers
--------------------------------------------------------------------------

function methods:_genId(name: string): number
	self.gl[name](1, self.out)
	return self.out:readu32(0)
end

function methods:_deleteId(name: string, id: number)
	self.out:writeu32(0, id)
	self.gl[name](1, self.out)
end

function methods:_deleteTexture(id: number)
	self:_deleteId("glDeleteTextures", id)
	for unit, bound in self.st.units do
		if bound == id then
			self.st.units[unit] = nil
		end
	end
end

-- Binds a texture on `unit` with the sampler of `set` ({ id, sampler }); skipped when it is already there.
function methods:_texSet(unit: number, set: any)
	const st = self.st
	const id, sampler = set.id, set.sampler
	if st.units[unit] ~= id then
		if st.active ~= unit then
			self.gl.glActiveTexture(GL.TEXTURE0 + unit)
			st.active = unit
		end
		self.gl.glBindTexture(GL.TEXTURE_2D, id)
		st.units[unit] = id
	end
	if st.samplers[unit] ~= sampler then
		self.gl.glBindSampler(unit, sampler)
		st.samplers[unit] = sampler
	end
end

-- Texture on the scratch unit (uploads and framebuffer setup must not disturb the units of the draws).
function methods:_scratchBind(id: number)
	const st = self.st
	if st.active ~= 15 then
		self.gl.glActiveTexture(GL.TEXTURE0 + 15)
		st.active = 15
	end
	self.gl.glBindTexture(GL.TEXTURE_2D, id)
	st.units[15] = id
end

-- A texture of w x h pixels. data = nil: storage only. nearest: sets the texture's own filter too (the samplers decide anyway).
function methods:_makeTexture(w: number, h: number, internal: number, format: number, dtype: number, data: buffer?): number
	const id = self:_genId("glGenTextures")
	self:_scratchBind(id)
	const gl = self.gl
	gl.glTexParameteri(GL.TEXTURE_2D, GL.TEXTURE_MIN_FILTER, GL.LINEAR)
	gl.glTexParameteri(GL.TEXTURE_2D, GL.TEXTURE_MAG_FILTER, GL.LINEAR)
	gl.glTexParameteri(GL.TEXTURE_2D, GL.TEXTURE_WRAP_S, GL.CLAMP_TO_EDGE)
	gl.glTexParameteri(GL.TEXTURE_2D, GL.TEXTURE_WRAP_T, GL.CLAMP_TO_EDGE)
	gl.glTexParameteri(GL.TEXTURE_2D, GL.TEXTURE_BASE_LEVEL, 0)
	gl.glTexParameteri(GL.TEXTURE_2D, GL.TEXTURE_MAX_LEVEL, 0)
	gl.glTexImage2D(GL.TEXTURE_2D, 0, internal, w, h, 0, format, dtype, data)
	return id
end

-- A framebuffer with the colour texture (and the depth texture) attached. depthOnly: no colour, no draw buffers.
function methods:_makeFbo(color: number?, depth: number?): number
	const gl = self.gl
	const id = self:_genId("glGenFramebuffers")
	gl.glBindFramebuffer(GL.FRAMEBUFFER, id)
	self.st.fbo = id
	if color ~= nil then
		gl.glFramebufferTexture2D(GL.FRAMEBUFFER, GL.COLOR_ATTACHMENT0, GL.TEXTURE_2D, color, 0)
	else
		self.noneArr:writeu32(0, GL.NONE)
		gl.glDrawBuffers(1, self.noneArr)
		gl.glReadBuffer(GL.NONE)
	end
	if depth ~= nil then
		gl.glFramebufferTexture2D(GL.FRAMEBUFFER, GL.DEPTH_ATTACHMENT, GL.TEXTURE_2D, depth, 0)
	end
	const status = gl.glCheckFramebufferStatus(GL.FRAMEBUFFER)
	if status ~= GL.FRAMEBUFFER_COMPLETE then
		error(`opengl: a framebuffer is incomplete (status 0x{string.format("%X", status)})`, 0)
	end
	return id
end

function methods:_bindFbo(id: number)
	if self.st.fbo ~= id then
		self.gl.glBindFramebuffer(GL.FRAMEBUFFER, id)
		self.st.fbo = id
	end
end

function methods:_deleteFbo(id: number)
	self:_deleteId("glDeleteFramebuffers", id)
	if self.st.fbo == id then
		self.st.fbo = nil
	end
end

--------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------

function methods:_colorWrite(on: boolean)
	const st = self.st
	if st.colorWrite ~= on then
		st.colorWrite = on
		const v = if on then 1 else 0
		self.gl.glColorMask(v, v, v, v)
	end
end

function methods:_depthWrite(on: boolean)
	const st = self.st
	if st.depthWrite ~= on then
		st.depthWrite = on
		self.gl.glDepthMask(if on then 1 else 0)
	end
end

-- Applies the fixed state of a pipeline table { blend = "alpha" | "premult" | nil, depth, colorWrite, cull, offset }.
function methods:_state(p: any)
	const st, gl = self.st, self.gl
	const blend = p.blend or "none"
	if st.blend ~= blend then
		if blend == "none" then
			gl.glDisable(GL.BLEND)
		else
			if st.blend == nil or st.blend == "none" then
				gl.glEnable(GL.BLEND)
			end
			if blend == "alpha" then
				gl.glBlendFuncSeparate(GL.SRC_ALPHA, GL.ONE_MINUS_SRC_ALPHA, GL.ONE, GL.ONE_MINUS_SRC_ALPHA)
			else
				gl.glBlendFuncSeparate(GL.ONE, GL.ONE_MINUS_SRC_ALPHA, GL.ONE, GL.ONE_MINUS_SRC_ALPHA)
			end
		end
		st.blend = blend
	end
	const depth = p.depth == true
	if st.depthTest ~= depth then
		st.depthTest = depth
		if depth then
			gl.glEnable(GL.DEPTH_TEST)
		else
			gl.glDisable(GL.DEPTH_TEST)
		end
	end
	self:_depthWrite(depth)
	self:_colorWrite(p.colorWrite ~= false)
	const cull = p.cull == true
	if st.cull ~= cull then
		st.cull = cull
		if cull then
			gl.glEnable(GL.CULL_FACE)
		else
			gl.glDisable(GL.CULL_FACE)
		end
	end
	const offset = p.offset == true
	if st.offset ~= offset then
		st.offset = offset
		if offset then
			gl.glEnable(GL.POLYGON_OFFSET_FILL)
		else
			gl.glDisable(GL.POLYGON_OFFSET_FILL)
		end
	end
end

function methods:_bindPipeline(p: any)
	const st = self.st
	if st.program ~= p.program.id then
		st.program = p.program.id
		self.gl.glUseProgram(p.program.id)
	end
	self:_state(p)
	self.pipe = p
end

function methods:_bindVao(vao: number)
	if self.st.vao ~= vao then
		self.st.vao = vao
		self.gl.glBindVertexArray(vao)
	end
end

function methods:_setScissor(_cb: any, x: number, y: number, w: number, h: number)
	self.gl.glScissor(x, y, w, h)
end

function methods:_setViewport(_cb: any, x: number, y: number, w: number, h: number)
	self.gl.glViewport(math.floor(x), math.floor(y), math.max(0, math.ceil(w)), math.max(0, math.ceil(h)))
end

-- Starts drawing into a framebuffer of w x h pixels: viewport and scissor cover all of it, and it is cleared (colour: the given colour or transparent, depth 1).
function methods:_beginTarget(fbo: number, w: number, h: number, clearColor: boolean, clearDepth: boolean, color: { number }?)
	const gl = self.gl
	self:_bindFbo(fbo)
	gl.glViewport(0, 0, w, h)
	gl.glScissor(0, 0, w, h)
	local mask = 0
	if clearColor then
		self:_colorWrite(true)
		const c = color or { 0, 0, 0, 0 }
		gl.glClearColor(c[1], c[2], c[3], c[4])
		mask += GL.COLOR_BUFFER_BIT
	end
	if clearDepth then
		self:_depthWrite(true)
		gl.glClearDepth(1.0)
		mask += GL.DEPTH_BUFFER_BIT
	end
	if mask ~= 0 then
		gl.glClear(mask)
	end
end

--------------------------------------------------------------------------
-- Push constants (emulated) and uniform data
--------------------------------------------------------------------------

-- Copies the push constant bytes the program reads into the ring buffer and binds them as its two push blocks.
function methods:_flushPush(program: any)
	const gl = self.gl
	const ring = self.ring
	for _, blk in program.pushBlocks do
		local slot: number = ring.head
		if slot + blk.size > RING_SIZE then
			gl.glBindBuffer(GL.UNIFORM_BUFFER, ring.id)
			gl.glBufferData(GL.UNIFORM_BUFFER, RING_SIZE, nil, GL.STREAM_DRAW) -- new storage: the draws recorded so far keep the old one
			slot = 0
		end
		buffer.copy(self.pushScratch, 0, self.push, blk.base, blk.size)
		gl.glBindBuffer(GL.UNIFORM_BUFFER, ring.id)
		gl.glBufferSubData(GL.UNIFORM_BUFFER, slot, blk.size, self.pushScratch)
		gl.glBindBufferRange(GL.UNIFORM_BUFFER, blk.point, ring.id, slot, blk.size)
		ring.head = slot + math.ceil(blk.size / self.uboAlign) * self.uboAlign
	end
end

-- A block of uniform data kept on the CPU (mapped:write like the Vulkan buffers) and sent to the GPU by _uploadStore.
function methods:_makeStore(size: number): any
	const gl = self.gl
	const id = self:_genId("glGenBuffers")
	gl.glBindBuffer(GL.UNIFORM_BUFFER, id)
	gl.glBufferData(GL.UNIFORM_BUFFER, size, nil, GL.DYNAMIC_DRAW)
	const cpu = buffer.create(size)
	const store: any = { id = id, buffer = id, cpu = cpu, size = size }
	store.mapped = {
		write = function(_, offset: number, src: buffer, srcOffset: number, count: number)
			buffer.copy(cpu, offset, src, srcOffset, count)
		end,
		writef32 = function(_, offset: number, value: number)
			buffer.writef32(cpu, offset, value)
		end,
		read = function(_, offset: number, dest: buffer, destOffset: number, count: number)
			buffer.copy(dest, destOffset, cpu, offset, count)
		end,
	}
	return store
end

function methods:_uploadStore(store: any, bytes: number)
	const n = math.min(store.size, bytes)
	if n > 0 then
		self.gl.glBindBuffer(GL.UNIFORM_BUFFER, store.id)
		self.gl.glBufferSubData(GL.UNIFORM_BUFFER, 0, n, store.cpu)
	end
end

-- Sends the sun / shadow entries and the bone palettes of this frame to the GPU (entry 0 of each is the unused one).
function methods:_uploadUniforms()
	self:_uploadStore(self.shadowUbo, (math.max(self.shadowCount, 0) + 1) * SHADOW_STRIDE)
	self:_uploadStore(self.skinUbo, (math.max(self.skinCount, 0) + 1) * SKIN_STRIDE)
end

-- Binds the entry of the sun block / the bone palette at `offset` (bytes, a multiple of the entry stride) for the program that is bound.
function methods:_bindShadowBlock(offset: number)
	if self.st.shadowOffset ~= offset then
		self.st.shadowOffset = offset
		self.gl.glBindBufferRange(GL.UNIFORM_BUFFER, 2, self.shadowUbo.id, offset, SHADOW_BLOCK)
	end
end

function methods:_bindSkinBlock(offset: number)
	if self.st.skinOffset ~= offset then
		self.st.skinOffset = offset
		self.gl.glBindBufferRange(GL.UNIFORM_BUFFER, 3, self.skinUbo.id, offset, SKIN_BLOCK)
	end
end

--------------------------------------------------------------------------
-- Buffers (vertex buffers of models), textures
--------------------------------------------------------------------------

-- A vertex buffer of `size` bytes: { id, buffer = id, mapped:write(offset, src, srcOffset, count) uploads }. (Same shape as the Vulkan buffers, so createModel works unchanged.)
function methods:_makeBuffer(size: number, _usage: number, _props: number): any
	const gl = self.gl
	const id = self:_genId("glGenBuffers")
	gl.glBindBuffer(GL.ARRAY_BUFFER, id)
	gl.glBufferData(GL.ARRAY_BUFFER, size, nil, GL.STATIC_DRAW)
	const b: any = { id = id, buffer = id, size = size }
	b.mapped = {
		write = function(_, offset: number, src: buffer, srcOffset: number, count: number)
			local data = src
			if srcOffset ~= 0 then
				data = buffer.create(count)
				buffer.copy(data, 0, src, srcOffset, count)
			end
			gl.glBindBuffer(GL.ARRAY_BUFFER, id)
			gl.glBufferSubData(GL.ARRAY_BUFFER, offset, count, data)
		end,
	}
	return b
end

function methods:_destroyBuffer(b: any)
	if b.vao ~= nil then
		self:_deleteId("glDeleteVertexArrays", b.vao)
		if self.st.vao == b.vao then
			self.st.vao = nil
		end
		b.vao = nil
	end
	self:_deleteId("glDeleteBuffers", b.id)
end

-- The vertex array of a model (made on first use): position, normal, uv, bone numbers, bone weights, lightmap uv (48 bytes per vertex).
function methods:_modelVao(model: any): number
	const b = model.buf
	if b.vao ~= nil then
		return b.vao
	end
	const gl = self.gl
	const vao = self:_genId("glGenVertexArrays")
	gl.glBindVertexArray(vao)
	self.st.vao = vao
	gl.glBindBuffer(GL.ARRAY_BUFFER, b.id)
	const stride = rendererConfig.MODEL_STRIDE
	gl.glEnableVertexAttribArray(0)
	gl.glVertexAttribPointer(0, 3, GL.FLOAT, 0, stride, 0)
	gl.glEnableVertexAttribArray(1)
	gl.glVertexAttribPointer(1, 3, GL.FLOAT, 0, stride, 12)
	gl.glEnableVertexAttribArray(2)
	gl.glVertexAttribPointer(2, 2, GL.FLOAT, 0, stride, 24)
	gl.glEnableVertexAttribArray(3)
	gl.glVertexAttribIPointer(3, 4, GL.UNSIGNED_BYTE, stride, 32)
	gl.glEnableVertexAttribArray(4)
	gl.glVertexAttribPointer(4, 4, GL.UNSIGNED_BYTE, 1, stride, 36)
	gl.glEnableVertexAttribArray(5)
	gl.glVertexAttribPointer(5, 2, GL.FLOAT, 0, stride, 40)
	b.vao = vao
	return vao
end

-- A descriptor "set": the texture and the sampler it is read with.
function methods:_makeSet(view: number, sampler: number): any
	return { id = view, sampler = sampler }
end

function methods:_uploadTexture(width: number, height: number, data: buffer, _format: number, bytesPerPixel: number, what: string): any
	const size = width * height * bytesPerPixel
	assert(buffer.len(data) >= size, what .. ": pixel buffer too small")
	const hdr = bytesPerPixel == 8
	const id = self:_makeTexture(
		width,
		height,
		if hdr then GL.RGBA16F else GL.RGBA8,
		GL.RGBA,
		if hdr then GL.HALF_FLOAT else GL.UNSIGNED_BYTE,
		data
	)
	const tex = setmetatable({
		renderer = self,
		width = width,
		height = height,
		view = id,
		set = { id = id, sampler = self.sampler },
	}, Texture)
	self.textures[tex] = true
	return tex
end

function methods:updateTexture(tex: any, x: number, y: number, w: number, h: number, rgba: buffer)
	assert(buffer.len(rgba) >= w * h * 4, "updateTexture: rgba buffer too small")
	self:_scratchBind(tex.view)
	self.gl.glTexSubImage2D(GL.TEXTURE_2D, 0, x, y, w, h, GL.RGBA, GL.UNSIGNED_BYTE, rgba)
end

--------------------------------------------------------------------------
-- Targets of the window's size
--------------------------------------------------------------------------

-- The depth texture and the colour target of the main pass (window sized). Layers and the main pass share the depth texture.
function methods:_createMain()
	const W, H = self.width, self.height
	self.depthTex = self:_makeTexture(W, H, GL.DEPTH_COMPONENT32F, GL.DEPTH_COMPONENT, GL.FLOAT, nil)
	self.mainTex = self:_makeTexture(W, H, GL.RGBA8, GL.RGBA, GL.UNSIGNED_BYTE, nil)
	self.mainFbo = self:_makeFbo(self.mainTex, self.depthTex)
end

function methods:_destroyMain()
	self:_deleteFbo(self.mainFbo)
	self:_deleteTexture(self.mainTex)
	self:_deleteTexture(self.depthTex)
end

function methods:waitIdle()
	self.gl.glFinish()
end

-- Everything a frame is recorded with runs at once: the "one time command buffer" is just the function called now.
function methods:_oneTime(fn: (any) -> ())
	self:_uploadUniforms() -- (a shadow bake draws posed casters outside a frame: their palettes must be on the GPU)
	fn(nil)
end

--------------------------------------------------------------------------
-- Skin palette storage (the shared part of skin.luau fills it)
--------------------------------------------------------------------------

function methods:_createSkinObjects()
	self.skinUbo = self:_makeStore(SKIN_DRAWS * SKIN_STRIDE)
	self.skinCount = 0
end

function methods:_destroySkin()
	self:_deleteId("glDeleteBuffers", self.skinUbo.id)
end

--------------------------------------------------------------------------
-- Frame
--------------------------------------------------------------------------

function methods:beginFrame(): boolean
	const fbw, fbh = self.window:getFramebufferSize()
	if fbw == nil or fbh == nil or fbw == 0 or fbh == 0 then
		return false
	end
	if fbw ~= self.fbw or fbh ~= self.fbh then
		self:waitIdle()
		self:_destroyFxTargets()
		self:_destroyMain()
		self.fbw, self.fbh, self.width, self.height = fbw, fbh, fbw, fbh
		self:_createMain()
	end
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

-- The finished picture goes to the window, turned upside down (see the header), and is shown.
function methods:_present()
	const gl, W, H = self.gl, self.width, self.height
	gl.glDisable(GL.SCISSOR_TEST)
	gl.glBindFramebuffer(GL.READ_FRAMEBUFFER, self.mainFbo)
	gl.glBindFramebuffer(GL.DRAW_FRAMEBUFFER, 0)
	self:_colorWrite(true)
	gl.glBlitFramebuffer(0, 0, W, H, 0, H, W, 0, GL.COLOR_BUFFER_BIT, GL.NEAREST)
	gl.glEnable(GL.SCISSOR_TEST)
	self.st.fbo = nil
	self.window:swapBuffers()
end

--------------------------------------------------------------------------
-- Creation / teardown
--------------------------------------------------------------------------

-- The GLSL version of a context version { major, minor }: 3.3 -> 330, 4.1 -> 410, 4.5 -> 450 ...
const function glslVersion(v: { number }): number
	return math.max(v[1] * 100 + v[2] * 10, 330)
end

const function new(Renderer: any, glfw: any, window: any, options: any): any
	const o: any = options or {}
	const self: any = setmetatable({}, Renderer)
	self.glfw, self.window = glfw, window
	self.api = "openGL"
	window:makeContextCurrent()
	self.gl = glapi.load(glfw)
	const gl = self.gl
	self.out = ffi.alloc(16, 8)
	self.noneArr = ffi.alloc(8, 8)
	self.persist = vk.arena()
	self.maxVerts = o.maxVertices or MAX_VERTICES
	self.transparent = o.transparent == true
	self.transparentActive = self.transparent
	self.clearColor = o.clearColor or (if self.transparent then { 0, 0, 0, 0 } else { 0.09, 0.09, 0.11, 1 })
	self.textures, self.models = {}, {}
	self.preSubmit = {} -- functions called at the start of endFrame (e.g. glyph-atlas uploads)
	self.programs = {}
	self.frame = 1 -- there is only one frame in flight: the uniform regions of "frame 1" are the whole buffers
	self.format = vk.C.FORMAT_R8G8B8A8_UNORM

	-- version / limits
	const version: { number } = o.glVersion or { 3, 3 }
	self.glVersion = version
	self.glsl = glslVersion(version)
	gl.glGetIntegerv(GL.MAJOR_VERSION, self.out)
	const major = self.out:readu32(0)
	gl.glGetIntegerv(GL.MINOR_VERSION, self.out)
	const minor = self.out:readu32(0)
	if major < 3 or (major == 3 and minor < 3) then
		error(`opengl: the context is OpenGL {major}.{minor}, the renderer needs 3.3 or newer`, 0)
	end
	self.contextVersion = { major, minor }
	gl.glGetIntegerv(GL.MAX_TEXTURE_SIZE, self.out)
	self.maxImageDim = self.out:readu32(0)
	self.maxShadowDim = math.min(self.maxImageDim, 8192)
	self.shadowFormat = GL.DEPTH_COMPONENT32F
	gl.glGetIntegerv(GL.UNIFORM_BUFFER_OFFSET_ALIGNMENT, self.out)
	self.uboAlign = math.max(256, self.out:readu32(0))
	self.hasStencil = false

	-- fixed state: scissor always on, depth test LESS, Vulkan's counter-clockwise front faces are OpenGL's clockwise (see the header)
	gl.glEnable(GL.SCISSOR_TEST)
	gl.glDepthFunc(GL.LESS)
	gl.glFrontFace(GL.CW)
	gl.glCullFace(GL.BACK)
	gl.glPolygonOffset(2.0, 1.5)
	gl.glPixelStorei(GL.UNPACK_ALIGNMENT, 1)
	gl.glPixelStorei(GL.PACK_ALIGNMENT, 1)
	self.st = { units = {}, samplers = {}, active = nil, fbo = nil, program = nil, vao = nil }

	-- samplers
	for _, spec in { { "sampler", GL.LINEAR }, { "samplerNearest", GL.NEAREST } } do
		const id = self:_genId("glGenSamplers")
		gl.glSamplerParameteri(id, GL.TEXTURE_MIN_FILTER, spec[2])
		gl.glSamplerParameteri(id, GL.TEXTURE_MAG_FILTER, spec[2])
		gl.glSamplerParameteri(id, GL.TEXTURE_WRAP_S, GL.CLAMP_TO_EDGE)
		gl.glSamplerParameteri(id, GL.TEXTURE_WRAP_T, GL.CLAMP_TO_EDGE)
		self[spec[1]] = id
	end

	-- push constants (emulated)
	self.push = buffer.create(256)
	self.pushScratch = buffer.create(256)
	self.ring = { id = self:_genId("glGenBuffers"), head = 0 }
	gl.glBindBuffer(GL.UNIFORM_BUFFER, self.ring.id)
	gl.glBufferData(GL.UNIFORM_BUFFER, RING_SIZE, nil, GL.STREAM_DRAW)
	self.modeBuf = buffer.create(4)
	self.fragPC = buffer.create(32) -- fragment push constant of the model pipelines (material.glsl)

	-- the window sized targets
	self.fbw, self.fbh = window:getFramebufferSize()
	if self.fbw == nil or self.fbh == nil or self.fbw == 0 or self.fbh == 0 then
		error("opengl: window has zero size at startup", 0)
	end
	self.width, self.height = self.fbw, self.fbh
	self:_createMain()

	self.effectDirOpt = o.effectDir
	self:_createShadowObjects()
	self:_createSkinObjects()
	self:_createPipelines(o.shaders, o)

	-- UI vertices: one buffer, refilled every frame; + CPU staging
	self.uiVbo = self:_genId("glGenBuffers")
	self.uiVao = self:_genId("glGenVertexArrays")
	self.emptyVao = self:_genId("glGenVertexArrays")
	gl.glBindVertexArray(self.uiVao)
	self.st.vao = self.uiVao
	gl.glBindBuffer(GL.ARRAY_BUFFER, self.uiVbo)
	gl.glBufferData(GL.ARRAY_BUFFER, UI_STRIDE * 6, nil, GL.STREAM_DRAW)
	gl.glEnableVertexAttribArray(0)
	gl.glVertexAttribPointer(0, 2, GL.FLOAT, 0, UI_STRIDE, 0)
	gl.glEnableVertexAttribArray(1)
	gl.glVertexAttribPointer(1, 2, GL.FLOAT, 0, UI_STRIDE, 8)
	gl.glEnableVertexAttribArray(2)
	gl.glVertexAttribPointer(2, 4, GL.UNSIGNED_BYTE, 1, UI_STRIDE, 16)
	self.cpu = buffer.create(self.maxVerts * UI_STRIDE)
	self.vcount, self.cmds, self.clipStack = 0, {}, {}
	self.root, self.layerStack = self.cmds, {}

	-- effect layers
	self.fxPC = buffer.create(fxLoader.PUSH_SIZE)
	self.fxCache, self.fxFree, self.fxAll, self.fxHistory = {}, {}, {}, {}
	self.fxTime, self.fxDt, self.fxFrame, self.fxFrameNo, self.fxMouse = 0, 0, 0, 0, { 0, 0 }

	-- 1x1 white texture for untextured quads
	const white = buffer.create(4)
	buffer.fill(white, 0, 255)
	self.white = self:createTexture(1, 1, white)
	self:_initShadowNull()
	return self
end

function methods:destroy()
	if self.destroyed then
		return
	end
	self.destroyed = true
	const gl = self.gl
	gl.glFinish()
	self:_destroyFxTargets()
	for t in self.textures do
		t:destroy()
	end
	for m in self.models do
		m:destroy()
	end
	self:_destroyShadows()
	self:_destroySkin()
	self:_destroyMain()
	for _, p in self.programs do
		gl.glDeleteProgram(p.id)
	end
	self:_deleteId("glDeleteBuffers", self.ring.id)
	self:_deleteId("glDeleteBuffers", self.uiVbo)
	self:_deleteId("glDeleteVertexArrays", self.uiVao)
	self:_deleteId("glDeleteVertexArrays", self.emptyVao)
	self:_deleteId("glDeleteSamplers", self.sampler)
	self:_deleteId("glDeleteSamplers", self.samplerNearest)
end

return {
	methods = methods,
	new = new,
}
