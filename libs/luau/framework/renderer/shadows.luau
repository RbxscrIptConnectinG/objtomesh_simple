--[[
	renderer/shadows.luau - Shadow maps for the sun of a scene (ui/scene): the depth-only pass, shadow contexts, baking.

	A SHADOW CONTEXT (renderer:createShadowContext) belongs to one scene and owns
	  * the DYNAMIC map: redrawn at the start of every frame from the casters the scene hands over (ctx:setFrame), and
	  * the BAKED map: drawn once by ctx:bake(casters, resolution) and then only read; its resolution is chosen per bake.
	Both are plain depth images; the model shaders compare against them (shaders/shadow.glsl, material.glsl) and take the darker result.
	Translucent casters (Caster.alpha < 1) write their depth into only a share of the texels (shaders/shadow.frag: ordered pattern by opacity); the shadow filter averages
	that, so their shadow is lighter in proportion to their transparency, and shadows of translucent models over each other add up like transmittance.

	Per draw, drawModel gets `shadow = { ctx = ctx, dyn = matrix?, baked = matrix? }` (object space -> clip space of that map). Those two matrices and
	the sun data of the context (ctx.params) are written into a uniform buffer entry; the draw binds it with a dynamic offset as descriptor set 5.
	Draws without `shadow` bind a null set (all zeros) and keep the old lighting.

	The shadow passes are recorded in endFrame before every other pass (offscreen layers and the main pass), see _renderShadows.
	Untested on real hardware.
]]

const vk = require("./vk")
const ffi = zune.ffi
const C = vk.C

const rendererConfig = require("../configs/renderer")
const MODEL_STRIDE = rendererConfig.MODEL_STRIDE
const FRAMES = rendererConfig.FRAMES
const SHADOW_DRAWS = rendererConfig.SHADOW_DRAWS
const SHADOW_STRIDE = rendererConfig.SHADOW_ENTRY_STRIDE
const SHADOW_BLOCK = rendererConfig.SHADOW_BLOCK_SIZE
const MAX_CONTEXTS = rendererConfig.SHADOW_MAX_CONTEXTS
const DEFAULT_SIZE = rendererConfig.SHADOW_DEFAULT_SIZE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

export type Caster = { model: any, matrix: { number }, alpha: number?, lod: number?, pose: any? } -- a renderer model + its object-space -> shadow-map clip-space matrix (16 numbers, column-major) + its opacity (default 1) + its LOD (default 0) and pose (skinned models)

const Context: any = {}
Context.__index = Context

--------------------------------------------------------------------------
-- Objects created with the renderer
--------------------------------------------------------------------------

-- Descriptor set layout (set 5: 0 = per-draw block, 1 = dynamic map, 2 = baked map), its pool and the uniform buffer. Before _createPipelines.
function methods:_createShadowObjects()
	ffi.scope(function(a)
		const both = C.SHADER_VERTEX + C.SHADER_FRAGMENT
		const bindings = vk.newArray("VkDescriptorSetLayoutBinding", {
			{ binding = 0, descriptorType = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC, descriptorCount = 1, stageFlags = both },
			{ binding = 1, descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, descriptorCount = 1, stageFlags = both },
			{ binding = 2, descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, descriptorCount = 1, stageFlags = both },
		}, a)
		self.shadowDsl = self:_create("vkCreateDescriptorSetLayout", vk.new("VkDescriptorSetLayoutCreateInfo", {
			sType = C.ST_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, bindingCount = 3, pBindings = bindings,
		}, a))
		const sets = MAX_CONTEXTS + 1 -- + the null set
		const sizes = vk.newArray("VkDescriptorPoolSize", {
			{ type = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC, descriptorCount = sets },
			{ type = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, descriptorCount = sets * 2 },
		}, a)
		self.shadowPool = self:_create("vkCreateDescriptorPool", vk.new("VkDescriptorPoolCreateInfo", {
			sType = C.ST_DESCRIPTOR_POOL_CREATE_INFO, flags = C.DESCRIPTOR_POOL_FREE_SET, maxSets = sets, poolSizeCount = 2, pPoolSizes = sizes,
		}, a))
	end)

	-- one region of SHADOW_DRAWS entries per frame in flight (the CPU writes the entries of the frame it records while the GPU reads the others)
	self.shadowUbo = self:_makeBuffer(FRAMES * SHADOW_DRAWS * SHADOW_STRIDE, C.BUFFER_UNIFORM, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	self.shadowScratch = buffer.create(SHADOW_BLOCK)
	self.shadowPC = buffer.create(80) -- vertex push constants: the matrix (64 bytes) + the skinned flag
	self.shadowFPC = buffer.create(16) -- fragment push constants of translucent casters: opacity, number
	self.shadowCtxs = {}
	self.shadowCount, self.shadowFrame = 0, 0
	self.dynOffArr = zune.ffi.alloc(8, 8)
	self.shadowClear = self.persist:alloc(16)
	self.shadowClear:writef32(0, 1.0) -- depth 1.0
	self.shadowClear:writeu32(4, 0)
end

-- Depth-only render pass: clears, stores, ends in SHADER_READ_ONLY (the maps are sampled by the model shaders afterwards).
function methods:_makeShadowPass(): any
	const pass = ffi.scope(function(a)
		const attachment = vk.new("VkAttachmentDescription", {
			format = self.shadowFormat, samples = 1, loadOp = 1, storeOp = 0, stencilLoadOp = 2, stencilStoreOp = 1,
			initialLayout = C.LAYOUT_UNDEFINED, finalLayout = C.LAYOUT_SHADER_READ_ONLY,
		}, a)
		const depthRef = vk.new("VkAttachmentReference", { attachment = 0, layout = C.LAYOUT_DEPTH_ATTACHMENT }, a)
		const subpass = vk.new("VkSubpassDescription", { pipelineBindPoint = 0, pDepthStencilAttachment = depthRef }, a)
		const tests = C.STAGE_EARLY_FRAGMENT_TESTS + C.STAGE_LATE_FRAGMENT_TESTS
		const deps = vk.newArray("VkSubpassDependency", {
			-- before: the previous frame may still sample this map (or have written it): wait, then make it writable
			{ srcSubpass = C.SUBPASS_EXTERNAL, dstSubpass = 0, srcStageMask = C.STAGE_FRAGMENT_SHADER + C.STAGE_LATE_FRAGMENT_TESTS, dstStageMask = tests,
			  srcAccessMask = C.ACCESS_DEPTH_WRITE, dstAccessMask = C.ACCESS_DEPTH_WRITE },
			-- after: the fragment shaders of the later passes read the depth
			{ srcSubpass = 0, dstSubpass = C.SUBPASS_EXTERNAL, srcStageMask = C.STAGE_LATE_FRAGMENT_TESTS, dstStageMask = C.STAGE_FRAGMENT_SHADER,
			  srcAccessMask = C.ACCESS_DEPTH_WRITE, dstAccessMask = C.ACCESS_SHADER_READ },
		}, a)
		const made = self:_create("vkCreateRenderPass", vk.new("VkRenderPassCreateInfo", {
			sType = C.ST_RENDER_PASS_CREATE_INFO, attachmentCount = 1, pAttachments = attachment,
			subpassCount = 1, pSubpasses = subpass, dependencyCount = 2, pDependencies = deps,
		}, a))
		return made
	end)
	self.shadowBegin = vk.new("VkRenderPassBeginInfo", {
		sType = C.ST_RENDER_PASS_BEGIN_INFO, renderPass = pass, clearValueCount = 1, pClearValues = self.shadowClear,
	}, self.persist)
	return pass
end

-- Pipelines of the depth pass: position only, no colour attachment, a little depth bias against acne. After _createPipelines made the modules.
-- shadowPipeline (opaque casters) has no fragment shader; shadowPipelineAlpha (translucent casters) has shadow.frag, which drops fragments by the caster's opacity.
function methods:_createShadowPipeline()
	ffi.scope(function(a)
		const entry = a:cstring("main")
		self.shadowLayout = self:_create("vkCreatePipelineLayout", vk.new("VkPipelineLayoutCreateInfo", {
			-- set 0: the bone palette of a skinned caster (skin.luau; shadow.vert says #define SKIN_SET 0)
			sType = C.ST_PIPELINE_LAYOUT_CREATE_INFO, setLayoutCount = 1, pSetLayouts = vk.ptrArray({ self.skinDsl }, a), pushConstantRangeCount = 2,
			pPushConstantRanges = vk.newArray("VkPushConstantRange", {
				{ stageFlags = C.SHADER_VERTEX, offset = 0, size = 68 }, -- the matrix, the skinned flag
				{ stageFlags = C.SHADER_FRAGMENT, offset = 80, size = 16 }, -- opacity, number of the caster (translucent casters only)
			}, a),
		}, a))
		const bindingDesc = vk.new("VkVertexInputBindingDescription", { binding = 0, stride = MODEL_STRIDE, inputRate = 0 }, a)
		const attrDescs = vk.newArray("VkVertexInputAttributeDescription", {
			{ location = 0, binding = 0, format = C.FORMAT_R32G32B32_SFLOAT, offset = 0 },
			{ location = 3, binding = 0, format = C.FORMAT_R8G8B8A8_UINT, offset = 32 }, -- bone numbers and weights (shaders/skin.glsl)
			{ location = 4, binding = 0, format = C.FORMAT_R8G8B8A8_UNORM, offset = 36 },
		}, a)
		const vertexInput = vk.new("VkPipelineVertexInputStateCreateInfo", {
			sType = C.ST_PIPELINE_VERTEX_INPUT, vertexBindingDescriptionCount = 1, pVertexBindingDescriptions = bindingDesc,
			vertexAttributeDescriptionCount = 3, pVertexAttributeDescriptions = attrDescs,
		}, a)
		const assembly = vk.new("VkPipelineInputAssemblyStateCreateInfo", { sType = C.ST_PIPELINE_INPUT_ASSEMBLY, topology = 3 }, a)
		const viewport = vk.new("VkPipelineViewportStateCreateInfo", { sType = C.ST_PIPELINE_VIEWPORT, viewportCount = 1, scissorCount = 1 }, a)
		const raster = vk.new("VkPipelineRasterizationStateCreateInfo", {
			sType = C.ST_PIPELINE_RASTERIZATION, polygonMode = 0, cullMode = 0, frontFace = 0, lineWidth = 1.0, -- both sides: single-sided planes cast too
			depthBiasEnable = 1, depthBiasConstantFactor = 1.5, depthBiasSlopeFactor = 2.0,
		}, a)
		const ms = vk.new("VkPipelineMultisampleStateCreateInfo", { sType = C.ST_PIPELINE_MULTISAMPLE, rasterizationSamples = 1 }, a)
		const ds = vk.new("VkPipelineDepthStencilStateCreateInfo", {
			sType = C.ST_PIPELINE_DEPTH_STENCIL, depthTestEnable = 1, depthWriteEnable = 1, depthCompareOp = 1, maxDepthBounds = 1.0,
		}, a)
		const cb = vk.new("VkPipelineColorBlendStateCreateInfo", { sType = C.ST_PIPELINE_COLOR_BLEND, attachmentCount = 0 }, a)
		const dyn = vk.new("VkPipelineDynamicStateCreateInfo", {
			sType = C.ST_PIPELINE_DYNAMIC, dynamicStateCount = 2, pDynamicStates = vk.u32Array({ 0, 1 }, a),
		}, a)
		const function build(withFragment: boolean): any
			const list: { { [string]: any } } = {
				{ sType = C.ST_PIPELINE_SHADER_STAGE, stage = C.SHADER_VERTEX, module = self.mods.shadowVert, pName = entry },
			}
			if withFragment then
				table.insert(list, { sType = C.ST_PIPELINE_SHADER_STAGE, stage = C.SHADER_FRAGMENT, module = self.mods.shadowFrag, pName = entry })
			end
			const info = vk.new("VkGraphicsPipelineCreateInfo", {
				sType = C.ST_GRAPHICS_PIPELINE_CREATE_INFO, stageCount = #list, pStages = vk.newArray("VkPipelineShaderStageCreateInfo", list, a), pVertexInputState = vertexInput,
				pInputAssemblyState = assembly, pViewportState = viewport, pRasterizationState = raster, pMultisampleState = ms,
				pDepthStencilState = ds, pColorBlendState = cb, pDynamicState = dyn, layout = self.shadowLayout, renderPass = self.shadowPass,
				subpass = 0, basePipelineIndex = -1,
			}, a)
			vk.check(self.L.vkCreateGraphicsPipelines(self.dev, nil, 1, info, nil, self.out), "vkCreateGraphicsPipelines (shadow)")
			return self.out:readptr(0)
		end
		self.shadowPipeline = build(false)
		self.shadowPipelineAlpha = build(true)
	end)
end

-- The set draws without sun data bind: a zeroed entry (flags = 0) and the white texture as both maps. After the white texture exists.
function methods:_initShadowNull()
	ffi.scope(function(a)
		vk.check(self.L.vkAllocateDescriptorSets(self.dev, vk.new("VkDescriptorSetAllocateInfo", {
			sType = C.ST_DESCRIPTOR_SET_ALLOCATE_INFO, descriptorPool = self.shadowPool, descriptorSetCount = 1,
			pSetLayouts = vk.ptrArray({ self.shadowDsl }, a),
		}, a), self.out), "vkAllocateDescriptorSets (shadow)")
		self.shadowNullSet = self.out:readptr(0)
	end)
	self:_writeShadowSet(self.shadowNullSet, self.white.view, self.white.view)
	-- entry 0 of every frame region stays zero for good (the draws of a frame use entries 1..)
	const zero = buffer.create(SHADOW_BLOCK)
	for f = 0, FRAMES - 1 do
		self.shadowUbo.mapped:write(f * SHADOW_DRAWS * SHADOW_STRIDE, zero, 0, SHADOW_BLOCK)
	end
end

function methods:_writeShadowSet(set: any, dynView: any, bakedView: any)
	ffi.scope(function(a)
		const bufInfo = vk.new("VkDescriptorBufferInfo", { buffer = self.shadowUbo.buffer, offset = 0, range = SHADOW_BLOCK }, a)
		const dynInfo = vk.new("VkDescriptorImageInfo", { sampler = self.samplerNearest, imageView = dynView, imageLayout = C.LAYOUT_SHADER_READ_ONLY }, a)
		const bakedInfo = vk.new("VkDescriptorImageInfo", { sampler = self.samplerNearest, imageView = bakedView, imageLayout = C.LAYOUT_SHADER_READ_ONLY }, a)
		const writes = vk.newArray("VkWriteDescriptorSet", {
			{ sType = C.ST_WRITE_DESCRIPTOR_SET, dstSet = set, dstBinding = 0, descriptorCount = 1, descriptorType = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC, pBufferInfo = bufInfo },
			{ sType = C.ST_WRITE_DESCRIPTOR_SET, dstSet = set, dstBinding = 1, descriptorCount = 1, descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, pImageInfo = dynInfo },
			{ sType = C.ST_WRITE_DESCRIPTOR_SET, dstSet = set, dstBinding = 2, descriptorCount = 1, descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, pImageInfo = bakedInfo },
		}, a)
		self.L.vkUpdateDescriptorSets(self.dev, 3, writes, 0, nil)
	end)
end

function methods:_destroyShadows()
	for _, ctx in table.clone(self.shadowCtxs) do
		ctx:destroy()
	end
	const L, dev = self.L, self.dev
	L.vkDestroyPipeline(dev, self.shadowPipeline, nil)
	L.vkDestroyPipeline(dev, self.shadowPipelineAlpha, nil)
	L.vkDestroyPipelineLayout(dev, self.shadowLayout, nil)
	L.vkDestroyRenderPass(dev, self.shadowPass, nil)
	L.vkDestroyDescriptorPool(dev, self.shadowPool, nil)
	L.vkDestroyDescriptorSetLayout(dev, self.shadowDsl, nil)
	self:_destroyBuffer(self.shadowUbo)
end

--------------------------------------------------------------------------
-- Maps and the depth pass
--------------------------------------------------------------------------

-- Largest usable resolution (pixels per side): the device limit, at most 8192.
function methods:maxShadowSize(): number
	return self.maxShadowDim
end

function methods:_clampShadowSize(size: number?): number
	return math.clamp(math.floor(size or DEFAULT_SIZE), 64, self.maxShadowDim)
end

function methods:_makeShadowMap(size: number): any
	if self.shadowFormat == 0 then
		error("renderer: no depth format that can be sampled - shadows are not available on this device", 3)
	end
	const image = self:_makeImage(size, size, self.shadowFormat, C.IMAGE_DEPTH_ATTACHMENT + C.IMAGE_SAMPLED, C.MEM_DEVICE_LOCAL)
	const view = self:_makeView(image.image, self.shadowFormat, C.ASPECT_DEPTH)
	return ffi.scope(function(a)
		const fb = self:_create("vkCreateFramebuffer", vk.new("VkFramebufferCreateInfo", {
			sType = C.ST_FRAMEBUFFER_CREATE_INFO, renderPass = self.shadowPass, attachmentCount = 1,
			pAttachments = vk.ptrArray({ view }, a), width = size, height = size, layers = 1,
		}, a))
		return { size = size, image = image, view = view, fb = fb }
	end)
end

-- (the device must be idle or the map unused by pending work)
function methods:_destroyShadowMap(map: any)
	const L, dev = self.L, self.dev
	L.vkDestroyFramebuffer(dev, map.fb, nil)
	L.vkDestroyImageView(dev, map.view, nil)
	L.vkDestroyImage(dev, map.image.image, nil)
	L.vkFreeMemory(dev, map.image.memory, nil)
end

-- Records the depth pass of one map: every caster drawn with its own object -> clip matrix.
function methods:_recordShadowPass(cb: any, map: any, casters: { Caster })
	const L = self.L
	vk.set(self.shadowBegin, "VkRenderPassBeginInfo", { framebuffer = map.fb, width = map.size, height = map.size })
	L.vkCmdBeginRenderPass(cb, self.shadowBegin, 0)
	self:_setViewport(cb, 0, 0, map.size, map.size)
	self:_setScissor(cb, 0, 0, map.size, map.size)
	const pc = self.shadowPC :: buffer
	const fpc = self.shadowFPC :: buffer
	local bound: any = nil
	for index, caster in casters do
		const alpha = caster.alpha or 1
		if alpha <= 0.01 then
			continue -- invisible: no shadow
		end
		const translucent = alpha < 0.999
		const pipeline = if translucent then self.shadowPipelineAlpha else self.shadowPipeline
		if pipeline ~= bound then
			L.vkCmdBindPipeline(cb, 0, pipeline)
			bound = pipeline
		end
		const first, count, skinOffset = self:_detail(caster.model, caster.lod, caster.pose) -- the LOD's vertices, the palette of the pose
		const m = caster.matrix
		for i = 1, 16 do
			buffer.writef32(pc, (i - 1) * 4, m[i])
		end
		buffer.writef32(pc, 64, if skinOffset ~= nil then 1 else 0)
		L.vkCmdPushConstants(cb, self.shadowLayout, C.SHADER_VERTEX, 0, 68, pc)
		if translucent then
			buffer.writef32(fpc, 0, alpha)
			buffer.writef32(fpc, 4, index)
			L.vkCmdPushConstants(cb, self.shadowLayout, C.SHADER_FRAGMENT, 80, 16, fpc)
		end
		self.skinOffArr:writeu32(0, skinOffset or self:_skinNullOffset())
		L.vkCmdBindDescriptorSets(cb, 0, self.shadowLayout, 0, 1, self.skinSetArr, 1, self.skinOffArr)
		self.bufArr:writeptr(0, caster.model.buf.buffer)
		self.offArr:writeu64(0, 0)
		L.vkCmdBindVertexBuffers(cb, 0, 1, self.bufArr, self.offArr)
		L.vkCmdDraw(cb, count or caster.model.vertexCount, 1, first or 0, 0)
	end
	L.vkCmdEndRenderPass(cb)
end

-- endFrame, before every other pass: redraws the dynamic map of every context that was given casters this frame.
function methods:_renderShadows(cb: any)
	for _, ctx in self.shadowCtxs do
		if ctx.frameId == self.shadowFrame and #ctx.casters > 0 then
			self:_recordShadowPass(cb, ctx.dyn, ctx.casters)
		end
	end
end

-- Writes the per-draw block of one draw (the sun data of its context + its two matrices) and returns the dynamic offset of the entry,
-- or nil when this frame's entries are used up.
function methods:_shadowEntry(shadow: any): number?
	if self.shadowCount >= SHADOW_DRAWS - 1 then
		if not self.shadowWarned then
			self.shadowWarned = true
			warn(`vkui: more than {SHADOW_DRAWS - 1} lit draws in one frame - the rest is drawn without the sun (SHADOW_DRAWS in configs/renderer.luau)`)
		end
		return nil
	end
	self.shadowCount += 1
	const ctx = shadow.ctx
	const p = ctx.params
	const buf = self.shadowScratch :: buffer
	buffer.fill(buf, 0, 0)
	const dyn, baked = shadow.dyn, shadow.baked
	local flags = 4
	if shadow.occlusion ~= nil then
		flags += 8 -- darkened by the ambient occlusion image (set 6)
		buffer.writef32(buf, 208, p.occlusionDirect)
		buffer.writef32(buf, 212, 1 / self.width)
		buffer.writef32(buf, 216, 1 / self.height)
	end
	if dyn ~= nil then
		flags += 1
		for i = 1, 16 do
			buffer.writef32(buf, (i - 1) * 4, dyn[i])
		end
	end
	if baked ~= nil and ctx.baked ~= nil then
		flags += 2
		for i = 1, 16 do
			buffer.writef32(buf, 64 + (i - 1) * 4, baked[i])
		end
	end
	buffer.writef32(buf, 128, p.sun[1])
	buffer.writef32(buf, 132, p.sun[2])
	buffer.writef32(buf, 136, p.sun[3])
	buffer.writef32(buf, 140, p.strength)
	buffer.writef32(buf, 144, p.ambient[1])
	buffer.writef32(buf, 148, p.ambient[2])
	buffer.writef32(buf, 152, p.ambient[3])
	buffer.writef32(buf, 160, flags)
	buffer.writef32(buf, 164, p.bias)
	buffer.writef32(buf, 168, 1 / ctx.dyn.size)
	buffer.writef32(buf, 172, 1 / (if ctx.baked ~= nil then ctx.baked.size else 1))
	buffer.writef32(buf, 176, p.softness)
	buffer.writef32(buf, 180, p.bakedSoftness)
	buffer.writef32(buf, 184, p.bakedBias)
	buffer.writef32(buf, 192, p.slope)
	buffer.writef32(buf, 196, p.bakedSlope)
	const offset = ((self.frame - 1) * SHADOW_DRAWS + self.shadowCount) * SHADOW_STRIDE
	self.shadowUbo.mapped:write(offset, buf, 0, SHADOW_BLOCK)
	return offset
end

-- Dynamic offset of the zeroed entry of the current frame.
function methods:_shadowNullOffset(): number
	return (self.frame - 1) * SHADOW_DRAWS * SHADOW_STRIDE
end

--------------------------------------------------------------------------
-- Contexts
--------------------------------------------------------------------------

--[[
	renderer:createShadowContext(options?) -> ShadowContext
	options: size = resolution (pixels per side) of the dynamic map (default 2048; the device limit is renderer:maxShadowSize()).
	Context fields: size, baked (the baked map or nil), params (sun data written into every draw: sun = {r,g,b} colour * intensity, strength 0..1,
	ambient = {r,g,b}, bias, bakedBias, slope, bakedSlope, softness, bakedSoftness, occlusionDirect = share of the sunlight that ambient occlusion also darkens).
	Context methods:
	  ctx:setFrame(frameParams)       once per frame (a second call in the same frame only refreshes params): { casters = { Caster }, sun, ambient, strength, bias, bakedBias, slope, bakedSlope, softness, bakedSoftness, occlusionDirect }
	  ctx:setSize(size)               new resolution of the dynamic map
	  ctx:bake(casters, resolution?)  draws the baked map ONCE (resolution default: the dynamic size, clamped to the device limit); returns the size used
	  ctx:clearBaked()                drops the baked map
	  ctx:destroy()
	drawModel(..., shadow) with shadow = { ctx = ctx, dyn = matrix?, baked = matrix?, occlusion = handle? } lights the draw by the sun and shadows it (occlusion: the handle of drawOcclusion).
]]
function methods:createShadowContext(options: { size: number? }?): any
	if #self.shadowCtxs >= MAX_CONTEXTS then
		error(`renderer: at most {MAX_CONTEXTS} shadow contexts (SHADOW_MAX_CONTEXTS in configs/renderer.luau)`, 2)
	end
	const size = self:_clampShadowSize(if options ~= nil then options.size else nil)
	const ctx = setmetatable({
		renderer = self, casters = {}, frameId = -1,
		params = { occlusionDirect = 0, sun = { 1, 1, 1 }, strength = 1, ambient = { 0.3, 0.3, 0.3 }, bias = 0.002, bakedBias = 0.002, slope = 0, bakedSlope = 0, softness = 1.5, bakedSoftness = 2 },
	}, Context)
	ctx.dyn = self:_makeShadowMap(size)
	ffi.scope(function(a)
		vk.check(self.L.vkAllocateDescriptorSets(self.dev, vk.new("VkDescriptorSetAllocateInfo", {
			sType = C.ST_DESCRIPTOR_SET_ALLOCATE_INFO, descriptorPool = self.shadowPool, descriptorSetCount = 1,
			pSetLayouts = vk.ptrArray({ self.shadowDsl }, a),
		}, a), self.out), "vkAllocateDescriptorSets (shadow context)")
		ctx.set = self.out:readptr(0)
	end)
	ctx:_writeSet()
	table.insert(self.shadowCtxs, ctx)
	return ctx
end

function Context:_writeSet()
	const r = self.renderer
	r:_writeShadowSet(self.set, self.dyn.view, if self.baked ~= nil then self.baked.view else r.white.view)
end

function Context:setFrame(frame: { [string]: any })
	const r = self.renderer
	const p = self.params
	p.sun, p.ambient, p.strength = frame.sun or p.sun, frame.ambient or p.ambient, frame.strength or p.strength
	p.bias, p.bakedBias = frame.bias or p.bias, frame.bakedBias or p.bakedBias
	p.slope, p.bakedSlope = frame.slope or p.slope, frame.bakedSlope or p.bakedSlope
	p.softness, p.bakedSoftness = frame.softness or p.softness, frame.bakedSoftness or p.bakedSoftness
	p.occlusionDirect = frame.occlusionDirect or p.occlusionDirect
	if self.frameId ~= r.shadowFrame then -- the same scene shown twice in one frame needs its map only once
		self.frameId = r.shadowFrame
		self.casters = frame.casters or {}
	end
end

function Context:setSize(size: number)
	const r = self.renderer
	const n = r:_clampShadowSize(size)
	if n == self.dyn.size then
		return
	end
	r.L.vkDeviceWaitIdle(r.dev)
	r:_destroyShadowMap(self.dyn)
	self.dyn = r:_makeShadowMap(n)
	self:_writeSet()
end

-- Renders `casters` into a fresh baked map and keeps it until clearBaked / the next bake. Waits for the GPU, so call it at load time, not every frame.
function Context:bake(casters: { Caster }, resolution: number?): number
	const r = self.renderer
	const n = r:_clampShadowSize(resolution or self.dyn.size)
	r.L.vkDeviceWaitIdle(r.dev)
	if self.baked ~= nil then
		r:_destroyShadowMap(self.baked)
		self.baked = nil
	end
	self.baked = r:_makeShadowMap(n)
	r:_oneTime(function(cb)
		r:_recordShadowPass(cb, self.baked, casters)
	end)
	self:_writeSet()
	return n
end

function Context:clearBaked()
	const r = self.renderer
	if self.baked == nil then
		return
	end
	r.L.vkDeviceWaitIdle(r.dev)
	r:_destroyShadowMap(self.baked)
	self.baked = nil
	self:_writeSet()
end

function Context:destroy()
	const r = self.renderer
	const index = table.find(r.shadowCtxs, self)
	if index == nil then
		return
	end
	table.remove(r.shadowCtxs, index)
	r.L.vkDeviceWaitIdle(r.dev)
	if self.baked ~= nil then
		r:_destroyShadowMap(self.baked)
		self.baked = nil
	end
	r:_destroyShadowMap(self.dyn)
	ffi.scope(function(a)
		r.L.vkFreeDescriptorSets(r.dev, r.shadowPool, 1, vk.ptrArray({ self.set }, a))
	end)
end

return {
	methods = methods,
}
