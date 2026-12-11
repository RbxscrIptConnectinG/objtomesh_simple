--[[
	renderer/gl/shadows.luau - the OpenGL backend's shadow maps: the objects, the depth pass and the blur passes. The rest of shadows.luau (contexts, baking, the per-draw sun block,
	the blur schedule) is shared with the Vulkan renderer; see init.luau.

	A "shadow set" is { dyn, baked, lightmap, fill } = four descriptor tables { id, sampler } (what descriptor set 5 holds in Vulkan; the sun block itself is read from shadowUbo).
]]

const glapi = require("./glapi")
const GL = glapi.C

const SHADER_FILES: { [string]: string } = require("../../configs/shaders")
const rendererConfig = require("../../configs/renderer")
const SHADOW_DRAWS = rendererConfig.SHADOW_DRAWS
const SHADOW_STRIDE = rendererConfig.SHADOW_ENTRY_STRIDE
const SHADOW_BLOCK = rendererConfig.SHADOW_BLOCK_SIZE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

function methods:_createShadowObjects()
	self.shadowUbo = self:_makeStore(SHADOW_DRAWS * SHADOW_STRIDE) -- entry 0 stays zero for good (the draws of a frame use entries 1..)
	self.shadowScratch = buffer.create(SHADOW_BLOCK)
	self.shadowCtxs = {}
	self.shadowCount, self.shadowFrame = 0, 0
end

-- Depth-only pipelines: polygon offset (the bias of the Vulkan pipeline), no colour. The translucent one has a fragment shader that discards by the caster's opacity.
function methods:_createShadowPipeline()
	const vert = self:_glslOf("shadowVert", SHADER_FILES.shadowVert)
	const opaque = self:_program(vert, "#version 450\nvoid main() {}\n", "shadow")
	const alpha = self:_program(vert, self:_glslOf("shadowFrag", SHADER_FILES.shadowFrag), "shadow_alpha")
	self.shadowPipeline = self:_pipe(opaque, { depth = true, colorWrite = false, offset = true })
	self.shadowPipelineAlpha = self:_pipe(alpha, { depth = true, colorWrite = false, offset = true })
end

function methods:_initShadowNull()
	self.shadowNullSet = {}
	self:_writeShadowSet(self.shadowNullSet, self.white.view, self.white.view, self.white.view, self.white.view)
end

function methods:_writeShadowSet(set: any, dynView: number, bakedView: number, lightmapView: number, fillView: number)
	set.dyn = { id = dynView, sampler = self.sampler }
	set.baked = { id = bakedView, sampler = self.sampler }
	set.lightmap = { id = lightmapView, sampler = self.sampler }
	set.fill = { id = fillView, sampler = self.sampler }
end

function methods:_newShadowSet(): any
	return {}
end

function methods:_freeShadowSet(_set: any) end

function methods:_destroyShadows()
	for _, ctx in table.clone(self.shadowCtxs) do
		ctx:destroy()
	end
	self:_deleteId("glDeleteBuffers", self.shadowUbo.id)
end

-- A colour image the blur passes draw into and read: { image, view, fb } (the blurred shadow map and its ping-pong partner). RGBA 32 bit floats: the second moment of the depth needs the precision.
function methods:_makeBlurTarget(size: number): any
	const tex = self:_makeTexture(size, size, GL.RGBA32F, GL.RGBA, GL.FLOAT, nil)
	return { image = { image = tex }, view = tex, fb = self:_makeFbo(tex, nil) }
end

function methods:_destroyBlurTarget(target: any)
	self:_deleteFbo(target.fb)
	self:_deleteTexture(target.view)
end

function methods:_destroyChain(chain: { any })
	for _, level in chain do
		self:_destroyBlurTarget(level.target)
	end
	table.clear(chain)
end

-- A shadow map: { size, image, view, fb } = the depth texture the depth pass draws, { a } = the blurred image the model shaders read, { b } = the partner of the blur passes
-- and the three sets the blur passes read through ({ depthSet, setA, setB }); { narrow, wide } = the chains of smaller images of the dual Kawase blurs (made when needed; the dynamic map's
-- wide chain always has its first image, the model shaders read the fill from it).
function methods:_makeShadowMap(size: number, withFill: boolean): any
	self:_shadowBlurObjects()
	const depth = self:_makeTexture(size, size, GL.DEPTH_COMPONENT32F, GL.DEPTH_COMPONENT, GL.FLOAT, nil)
	const fb = self:_makeFbo(nil, depth)
	const a = self:_makeBlurTarget(size)
	const b = self:_makeBlurTarget(size)
	return {
		size = size,
		image = { image = depth },
		view = depth,
		fb = fb,
		a = a,
		b = b,
		narrow = {},
		wide = if withFill then { self:_makeChainLevel(math.max(size // 2, 1)) } else {},
		depthSet = self:_makeSet(depth, self.samplerNearest),
		setA = self:_makeSet(a.view, self.sampler),
		setB = self:_makeSet(b.view, self.sampler),
	}
end

-- A baked map is never drawn again: free the depth texture and the partner of the blur, keep the blurred image (a) only.
function methods:_trimShadowMap(map: any)
	self:_destroyBlurTarget(map.b)
	self:_destroyChain(map.narrow)
	self:_destroyChain(map.wide)
	self:_deleteFbo(map.fb)
	self:_deleteTexture(map.view)
	map.b, map.depthSet, map.setB, map.fb, map.view, map.image = nil, nil, nil, nil, nil, nil
	map.trimmed = true
end

function methods:_destroyShadowMap(map: any)
	if not map.trimmed then
		self:_trimShadowMap(map)
	end
	self:_destroyBlurTarget(map.a)
end

-- The depth pass of one map: every caster drawn with its own object -> clip matrix, then the blur passes. sigma = standard deviation of the Gaussian in texels
-- (0 = hard), wide = the same for the second, wider blur (0 = none).
function methods:_recordShadowPass(cb: any, map: any, casters: { any }, sigma: number, wide: number)
	const gl = self.gl
	const push = self.push
	self:_bindFbo(map.fb)
	gl.glViewport(0, 0, map.size, map.size)
	gl.glScissor(0, 0, map.size, map.size)
	self:_depthWrite(true)
	gl.glClearDepth(1.0)
	gl.glClear(GL.DEPTH_BUFFER_BIT)
	local bound: any = nil
	for index, caster in casters do
		const alpha = caster.alpha or 1
		if alpha <= 0.01 then
			continue -- invisible: no shadow
		end
		const translucent = alpha < 0.999
		const pipeline = if translucent then self.shadowPipelineAlpha else self.shadowPipeline
		if pipeline ~= bound then
			self:_bindPipeline(pipeline)
			bound = pipeline
		end
		const first, count, skinOffset = self:_detail(caster.model, caster.lod, caster.pose) -- the LOD's vertices, the palette of the pose
		const m = caster.matrix
		for i = 1, 16 do
			buffer.writef32(push, (i - 1) * 4, m[i])
		end
		buffer.writef32(push, 64, if skinOffset ~= nil then 1 else 0)
		if translucent then
			buffer.writef32(push, 80, alpha)
			buffer.writef32(push, 84, index)
		end
		self:_bindSkinBlock(skinOffset or self:_skinNullOffset())
		self:_bindVao(self:_modelVao(caster.model))
		self:_flushPush(pipeline.program)
		gl.glDrawArrays(GL.TRIANGLES, first or 0, count or caster.model.vertexCount)
	end
	self:_recordShadowBlur(cb, map, sigma, wide)
end

-- Draws one full screen triangle into `target` (size x size) with `pipeline`, reading set0. a, b, c, d = the first four push constants.
function methods:_blurPass(_cb: any, target: any, size: number, pipeline: any, set0: any, a: number, b: number, c: number, d: number)
	const gl = self.gl
	self:_bindFbo(target.fb)
	gl.glViewport(0, 0, size, size)
	gl.glScissor(0, 0, size, size)
	self:_bindPipeline(pipeline)
	const push = self.push
	buffer.writef32(push, 0, a)
	buffer.writef32(push, 4, b)
	buffer.writef32(push, 8, c)
	buffer.writef32(push, 12, d)
	buffer.writef32(push, 16, 1 / size)
	buffer.writef32(push, 20, 1 / size)
	self:_texSet(0, set0)
	self:_flushPush(pipeline.program)
	self:_fullscreen()
end

return {
	methods = methods,
}
