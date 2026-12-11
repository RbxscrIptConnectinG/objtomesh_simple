--[[
	renderer/shadows.luau - Shadow maps for the sun of a scene (ui/scene): the depth-only pass, shadow contexts, baking.

	A SHADOW CONTEXT (renderer:createShadowContext) belongs to one scene and owns
	  * the DYNAMIC map: redrawn at the start of every frame from the casters the scene hands over (ctx:setFrame), and
	  * the BAKED map: drawn once by ctx:bake(casters, resolution) and then only read; its resolution is chosen per bake.
	Each map is drawn as depth first (the depth pass), then turned into a BLURRED image that the model shaders read: a VARIANCE shadow map. shadow_cov.frag makes the moments
	(coverage, coverage * depth, coverage * depth^2) of it (32 bit floats), which are blurred (shadow_blur.frag: a Gaussian in two passes for small widths, shadow_kawase.frag:
	the dual Kawase blur for wide ones), so `softness` is a real blur that stays smooth at any width. The shader divides to get the mean depth and the variance of the surfaces
	around a point and estimates, with Chebyshev's inequality, how large a share of them lies in front of the point: that is the soft shadow (shaders/material.glsl); the
	darker of the dynamic and the baked result wins. The dynamic map is blurred again every frame; the baked one once, at bake time, and then only the blurred image is kept.
	The dynamic map also gets a second, wider blur (the `fill`, see ctx:setFrame), kept in the first image of its wide Kawase chain.
	Translucent casters (Caster.alpha < 1) write their depth into only a share of the texels (shaders/shadow.frag: ordered pattern by opacity); the shadow filter averages
	that, so their shadow is lighter in proportion to their transparency, and shadows of translucent models over each other add up like transmittance.

	Per draw, drawModel gets `shadow = { ctx = ctx, dyn = matrix?, baked = matrix? }` (object space -> clip space of that map). Those two matrices and
	the sun data of the context (ctx.params) are written into a uniform buffer entry; the draw binds it with a dynamic offset as descriptor set 5.
	Draws without `shadow` bind a null set (all zeros) and keep the old lighting.

	The shadow passes are recorded in endFrame before every other pass (offscreen layers and the main pass), see _renderShadows.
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

-- Descriptor set layout (set 5: 0 = per-draw block, 1 = dynamic map, 2 = baked map, 3 = the lightmap atlas), its pool and the uniform buffer. Before _createPipelines.
function methods:_createShadowObjects()
	ffi.scope(function(a)
		const both = C.SHADER_VERTEX + C.SHADER_FRAGMENT
		const bindings = vk.newArray("VkDescriptorSetLayoutBinding", {
			{
				binding = 0,
				descriptorType = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC,
				descriptorCount = 1,
				stageFlags = both,
			},
			{
				binding = 1,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				descriptorCount = 1,
				stageFlags = both,
			},
			{
				binding = 2,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				descriptorCount = 1,
				stageFlags = both,
			},
			{
				binding = 3,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				descriptorCount = 1,
				stageFlags = both,
			},
			{
				binding = 4,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				descriptorCount = 1,
				stageFlags = both,
			},
		}, a)
		self.shadowDsl = self:_create(
			"vkCreateDescriptorSetLayout",
			vk.new("VkDescriptorSetLayoutCreateInfo", {
				sType = C.ST_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
				bindingCount = 5,
				pBindings = bindings,
			}, a)
		)
		const sets = MAX_CONTEXTS + 1 -- + the null set
		const sizes = vk.newArray("VkDescriptorPoolSize", {
			{ type = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC, descriptorCount = sets },
			{ type = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, descriptorCount = sets * 4 },
		}, a)
		self.shadowPool = self:_create(
			"vkCreateDescriptorPool",
			vk.new("VkDescriptorPoolCreateInfo", {
				sType = C.ST_DESCRIPTOR_POOL_CREATE_INFO,
				flags = C.DESCRIPTOR_POOL_FREE_SET,
				maxSets = sets,
				poolSizeCount = 2,
				pPoolSizes = sizes,
			}, a)
		)
	end)

	-- one region of SHADOW_DRAWS entries per frame in flight (the CPU writes the entries of the frame it records while the GPU reads the others)
	self.shadowUbo = self:_makeBuffer(
		FRAMES * SHADOW_DRAWS * SHADOW_STRIDE,
		C.BUFFER_UNIFORM,
		C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT
	)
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
			format = self.shadowFormat,
			samples = 1,
			loadOp = 1,
			storeOp = 0,
			stencilLoadOp = 2,
			stencilStoreOp = 1,
			initialLayout = C.LAYOUT_UNDEFINED,
			finalLayout = C.LAYOUT_SHADER_READ_ONLY,
		}, a)
		const depthRef = vk.new("VkAttachmentReference", { attachment = 0, layout = C.LAYOUT_DEPTH_ATTACHMENT }, a)
		const subpass = vk.new("VkSubpassDescription", { pipelineBindPoint = 0, pDepthStencilAttachment = depthRef }, a)
		const tests = C.STAGE_EARLY_FRAGMENT_TESTS + C.STAGE_LATE_FRAGMENT_TESTS
		const deps = vk.newArray("VkSubpassDependency", {
			-- before: the previous frame may still sample this map (or have written it): wait, then make it writable
			{
				srcSubpass = C.SUBPASS_EXTERNAL,
				dstSubpass = 0,
				srcStageMask = C.STAGE_FRAGMENT_SHADER + C.STAGE_LATE_FRAGMENT_TESTS,
				dstStageMask = tests,
				srcAccessMask = C.ACCESS_DEPTH_WRITE,
				dstAccessMask = C.ACCESS_DEPTH_WRITE,
			},
			-- after: the fragment shaders of the later passes read the depth
			{
				srcSubpass = 0,
				dstSubpass = C.SUBPASS_EXTERNAL,
				srcStageMask = C.STAGE_LATE_FRAGMENT_TESTS,
				dstStageMask = C.STAGE_FRAGMENT_SHADER,
				srcAccessMask = C.ACCESS_DEPTH_WRITE,
				dstAccessMask = C.ACCESS_SHADER_READ,
			},
		}, a)
		const made = self:_create(
			"vkCreateRenderPass",
			vk.new("VkRenderPassCreateInfo", {
				sType = C.ST_RENDER_PASS_CREATE_INFO,
				attachmentCount = 1,
				pAttachments = attachment,
				subpassCount = 1,
				pSubpasses = subpass,
				dependencyCount = 2,
				pDependencies = deps,
			}, a)
		)
		return made
	end)
	self.shadowBegin = vk.new("VkRenderPassBeginInfo", {
		sType = C.ST_RENDER_PASS_BEGIN_INFO,
		renderPass = pass,
		clearValueCount = 1,
		pClearValues = self.shadowClear,
	}, self.persist)
	return pass
end

-- Pipelines of the depth pass: position only, no colour attachment, a little depth bias against acne. After _createPipelines made the modules.
-- shadowPipeline (opaque casters) has no fragment shader; shadowPipelineAlpha (translucent casters) has shadow.frag, which drops fragments by the caster's opacity.
function methods:_createShadowPipeline()
	ffi.scope(function(a)
		const entry = a:cstring("main")
		self.shadowLayout = self:_create(
			"vkCreatePipelineLayout",
			vk.new("VkPipelineLayoutCreateInfo", {
				-- set 0: the bone palette of a skinned caster (skin.luau; shadow.vert says #define SKIN_SET 0)
				sType = C.ST_PIPELINE_LAYOUT_CREATE_INFO,
				setLayoutCount = 1,
				pSetLayouts = vk.ptrArray({ self.skinDsl }, a),
				pushConstantRangeCount = 2,
				pPushConstantRanges = vk.newArray("VkPushConstantRange", {
					{ stageFlags = C.SHADER_VERTEX, offset = 0, size = 68 }, -- the matrix, the skinned flag
					{ stageFlags = C.SHADER_FRAGMENT, offset = 80, size = 16 }, -- opacity, number of the caster (translucent casters only)
				}, a),
			}, a)
		)
		const bindingDesc =
			vk.new("VkVertexInputBindingDescription", { binding = 0, stride = MODEL_STRIDE, inputRate = 0 }, a)
		const attrDescs = vk.newArray("VkVertexInputAttributeDescription", {
			{ location = 0, binding = 0, format = C.FORMAT_R32G32B32_SFLOAT, offset = 0 },
			{ location = 3, binding = 0, format = C.FORMAT_R8G8B8A8_UINT, offset = 32 }, -- bone numbers and weights (shaders/skin.glsl)
			{ location = 4, binding = 0, format = C.FORMAT_R8G8B8A8_UNORM, offset = 36 },
		}, a)
		const vertexInput = vk.new("VkPipelineVertexInputStateCreateInfo", {
			sType = C.ST_PIPELINE_VERTEX_INPUT,
			vertexBindingDescriptionCount = 1,
			pVertexBindingDescriptions = bindingDesc,
			vertexAttributeDescriptionCount = 3,
			pVertexAttributeDescriptions = attrDescs,
		}, a)
		const assembly =
			vk.new("VkPipelineInputAssemblyStateCreateInfo", { sType = C.ST_PIPELINE_INPUT_ASSEMBLY, topology = 3 }, a)
		const viewport = vk.new(
			"VkPipelineViewportStateCreateInfo",
			{ sType = C.ST_PIPELINE_VIEWPORT, viewportCount = 1, scissorCount = 1 },
			a
		)
		const raster = vk.new("VkPipelineRasterizationStateCreateInfo", {
			sType = C.ST_PIPELINE_RASTERIZATION,
			polygonMode = 0,
			cullMode = 0,
			frontFace = 0,
			lineWidth = 1.0, -- both sides: single-sided planes cast too
			depthBiasEnable = 1,
			depthBiasConstantFactor = 1.5,
			depthBiasSlopeFactor = 2.0,
		}, a)
		const ms = vk.new(
			"VkPipelineMultisampleStateCreateInfo",
			{ sType = C.ST_PIPELINE_MULTISAMPLE, rasterizationSamples = 1 },
			a
		)
		const ds = vk.new("VkPipelineDepthStencilStateCreateInfo", {
			sType = C.ST_PIPELINE_DEPTH_STENCIL,
			depthTestEnable = 1,
			depthWriteEnable = 1,
			depthCompareOp = 1,
			maxDepthBounds = 1.0,
		}, a)
		const cb =
			vk.new("VkPipelineColorBlendStateCreateInfo", { sType = C.ST_PIPELINE_COLOR_BLEND, attachmentCount = 0 }, a)
		const dyn = vk.new("VkPipelineDynamicStateCreateInfo", {
			sType = C.ST_PIPELINE_DYNAMIC,
			dynamicStateCount = 2,
			pDynamicStates = vk.u32Array({ 0, 1 }, a),
		}, a)
		const function build(withFragment: boolean): any
			const list: { { [string]: any } } = {
				{
					sType = C.ST_PIPELINE_SHADER_STAGE,
					stage = C.SHADER_VERTEX,
					module = self.mods.shadowVert,
					pName = entry,
				},
			}
			if withFragment then
				table.insert(
					list,
					{
						sType = C.ST_PIPELINE_SHADER_STAGE,
						stage = C.SHADER_FRAGMENT,
						module = self.mods.shadowFrag,
						pName = entry,
					}
				)
			end
			const info = vk.new("VkGraphicsPipelineCreateInfo", {
				sType = C.ST_GRAPHICS_PIPELINE_CREATE_INFO,
				stageCount = #list,
				pStages = vk.newArray("VkPipelineShaderStageCreateInfo", list, a),
				pVertexInputState = vertexInput,
				pInputAssemblyState = assembly,
				pViewportState = viewport,
				pRasterizationState = raster,
				pMultisampleState = ms,
				pDepthStencilState = ds,
				pColorBlendState = cb,
				pDynamicState = dyn,
				layout = self.shadowLayout,
				renderPass = self.shadowPass,
				subpass = 0,
				basePipelineIndex = -1,
			}, a)
			vk.check(
				self.L.vkCreateGraphicsPipelines(self.dev, nil, 1, info, nil, self.out),
				"vkCreateGraphicsPipelines (shadow)"
			)
			return self.out:readptr(0)
		end
		self.shadowPipeline = build(false)
		self.shadowPipelineAlpha = build(true)
	end)
end

-- The set draws without sun data bind: a zeroed entry (flags = 0) and the white texture as both maps. After the white texture exists.
function methods:_initShadowNull()
	ffi.scope(function(a)
		vk.check(
			self.L.vkAllocateDescriptorSets(
				self.dev,
				vk.new("VkDescriptorSetAllocateInfo", {
					sType = C.ST_DESCRIPTOR_SET_ALLOCATE_INFO,
					descriptorPool = self.shadowPool,
					descriptorSetCount = 1,
					pSetLayouts = vk.ptrArray({ self.shadowDsl }, a),
				}, a),
				self.out
			),
			"vkAllocateDescriptorSets (shadow)"
		)
		self.shadowNullSet = self.out:readptr(0)
	end)
	self:_writeShadowSet(self.shadowNullSet, self.white.view, self.white.view, self.white.view, self.white.view)
	-- entry 0 of every frame region stays zero for good (the draws of a frame use entries 1..)
	const zero = buffer.create(SHADOW_BLOCK)
	for f = 0, FRAMES - 1 do
		self.shadowUbo.mapped:write(f * SHADOW_DRAWS * SHADOW_STRIDE, zero, 0, SHADOW_BLOCK)
	end
end

function methods:_writeShadowSet(set: any, dynView: any, bakedView: any, lightmapView: any, fillView: any)
	ffi.scope(function(a)
		const bufInfo =
			vk.new("VkDescriptorBufferInfo", { buffer = self.shadowUbo.buffer, offset = 0, range = SHADOW_BLOCK }, a)
		const dynInfo = vk.new(
			"VkDescriptorImageInfo",
			{ sampler = self.sampler, imageView = dynView, imageLayout = C.LAYOUT_SHADER_READ_ONLY },
			a
		) -- the blurred maps: filtered
		const bakedInfo = vk.new(
			"VkDescriptorImageInfo",
			{ sampler = self.sampler, imageView = bakedView, imageLayout = C.LAYOUT_SHADER_READ_ONLY },
			a
		)
		const lightmapInfo = vk.new(
			"VkDescriptorImageInfo",
			{ sampler = self.sampler, imageView = lightmapView, imageLayout = C.LAYOUT_SHADER_READ_ONLY },
			a
		) -- filtered: it is a picture of light
		const fillInfo = vk.new(
			"VkDescriptorImageInfo",
			{ sampler = self.sampler, imageView = fillView, imageLayout = C.LAYOUT_SHADER_READ_ONLY },
			a
		) -- the wide blur of the dynamic map
		const writes = vk.newArray("VkWriteDescriptorSet", {
			{
				sType = C.ST_WRITE_DESCRIPTOR_SET,
				dstSet = set,
				dstBinding = 0,
				descriptorCount = 1,
				descriptorType = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC,
				pBufferInfo = bufInfo,
			},
			{
				sType = C.ST_WRITE_DESCRIPTOR_SET,
				dstSet = set,
				dstBinding = 1,
				descriptorCount = 1,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				pImageInfo = dynInfo,
			},
			{
				sType = C.ST_WRITE_DESCRIPTOR_SET,
				dstSet = set,
				dstBinding = 2,
				descriptorCount = 1,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				pImageInfo = bakedInfo,
			},
			{
				sType = C.ST_WRITE_DESCRIPTOR_SET,
				dstSet = set,
				dstBinding = 3,
				descriptorCount = 1,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				pImageInfo = lightmapInfo,
			},
			{
				sType = C.ST_WRITE_DESCRIPTOR_SET,
				dstSet = set,
				dstBinding = 4,
				descriptorCount = 1,
				descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER,
				pImageInfo = fillInfo,
			},
		}, a)
		self.L.vkUpdateDescriptorSets(self.dev, 5, writes, 0, nil)
	end)
end

function methods:_destroyShadows()
	for _, ctx in table.clone(self.shadowCtxs) do
		ctx:destroy()
	end
	const L, dev = self.L, self.dev
	if self.shadowBlurPass ~= nil then
		L.vkDestroyPipeline(dev, self.shadowCovPipeline, nil)
		L.vkDestroyPipeline(dev, self.shadowBlurPipeline, nil)
		L.vkDestroyPipeline(dev, self.shadowKawasePipeline, nil)
		L.vkDestroyPipelineLayout(dev, self.shadowBlurLayout, nil)
		L.vkDestroyRenderPass(dev, self.shadowBlurPass, nil)
	end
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

-- A colour image the blur passes draw into and read: { image, view, fb } (the blurred shadow map and its ping-pong partner).
function methods:_makeBlurTarget(size: number): any
	const format = self.shadowBlurFormat
	const image = self:_makeImage(size, size, format, C.IMAGE_COLOR_ATTACHMENT + C.IMAGE_SAMPLED, C.MEM_DEVICE_LOCAL)
	const view = self:_makeView(image.image, format, C.ASPECT_COLOR)
	const fb = ffi.scope(function(a)
		return self:_create(
			"vkCreateFramebuffer",
			vk.new("VkFramebufferCreateInfo", {
				sType = C.ST_FRAMEBUFFER_CREATE_INFO,
				renderPass = self.shadowBlurPass,
				attachmentCount = 1,
				pAttachments = vk.ptrArray({ view }, a),
				width = size,
				height = size,
				layers = 1,
			}, a)
		)
	end)
	return { image = image, view = view, fb = fb }
end

function methods:_destroyBlurTarget(target: any)
	const L, dev = self.L, self.dev
	L.vkDestroyFramebuffer(dev, target.fb, nil)
	L.vkDestroyImageView(dev, target.view, nil)
	L.vkDestroyImage(dev, target.image.image, nil)
	L.vkFreeMemory(dev, target.image.memory, nil)
end

-- One level of a dual Kawase chain: an image half the size of the level before (size >> level), with the set to read it through.
function methods:_makeChainLevel(size: number): any
	const target = self:_makeBlurTarget(size)
	return { size = size, target = target, set = self:_makeSet(target.view, self.sampler) }
end

function methods:_destroyChain(chain: { any })
	const L, dev = self.L, self.dev
	for _, level in chain do
		ffi.scope(function(a)
			L.vkFreeDescriptorSets(dev, self.descPool, 1, vk.ptrArray({ level.set }, a))
		end)
		self:_destroyBlurTarget(level.target)
	end
	table.clear(chain)
end

-- A shadow map: { size, image, view, fb } = the depth image the depth pass draws, { a } = the blurred image the model shaders read, { b } = the partner of the blur passes
-- and the three descriptor sets the blur passes read through ({ depthSet, setA, setB }); { narrow, wide } = the chains of smaller images of the dual Kawase blurs (made when needed; the dynamic map's wide chain
-- always has its first image, the model shaders read the fill from it).
function methods:_makeShadowMap(size: number, withFill: boolean): any
	if self.shadowFormat == 0 then
		error("renderer: no depth format that can be sampled - shadows are not available on this device", 3)
	end
	self:_shadowBlurObjects()
	const image =
		self:_makeImage(size, size, self.shadowFormat, C.IMAGE_DEPTH_ATTACHMENT + C.IMAGE_SAMPLED, C.MEM_DEVICE_LOCAL)
	const view = self:_makeView(image.image, self.shadowFormat, C.ASPECT_DEPTH)
	const fb = ffi.scope(function(a)
		return self:_create(
			"vkCreateFramebuffer",
			vk.new("VkFramebufferCreateInfo", {
				sType = C.ST_FRAMEBUFFER_CREATE_INFO,
				renderPass = self.shadowPass,
				attachmentCount = 1,
				pAttachments = vk.ptrArray({ view }, a),
				width = size,
				height = size,
				layers = 1,
			}, a)
		)
	end)
	const a = self:_makeBlurTarget(size)
	const b = self:_makeBlurTarget(size)
	return {
		size = size,
		image = image,
		view = view,
		fb = fb,
		a = a,
		b = b,
		narrow = {},
		wide = if withFill then { self:_makeChainLevel(math.max(size // 2, 1)) } else {},
		depthSet = self:_makeSet(view, self.samplerNearest),
		setA = self:_makeSet(a.view, self.sampler),
		setB = self:_makeSet(b.view, self.sampler),
	}
end

-- A baked map is never drawn again: free the depth image and the partner of the blur, keep the blurred image (a) only.
function methods:_trimShadowMap(map: any)
	const L, dev = self.L, self.dev
	ffi.scope(function(a)
		L.vkFreeDescriptorSets(dev, self.descPool, 1, vk.ptrArray({ map.depthSet }, a))
		L.vkFreeDescriptorSets(dev, self.descPool, 1, vk.ptrArray({ map.setB }, a))
	end)
	self:_destroyBlurTarget(map.b)
	self:_destroyChain(map.narrow)
	self:_destroyChain(map.wide)
	L.vkDestroyFramebuffer(dev, map.fb, nil)
	L.vkDestroyImageView(dev, map.view, nil)
	L.vkDestroyImage(dev, map.image.image, nil)
	L.vkFreeMemory(dev, map.image.memory, nil)
	map.b, map.depthSet, map.setB, map.fb, map.view, map.image = nil, nil, nil, nil, nil, nil
	map.trimmed = true
end

-- (the device must be idle or the map unused by pending work)
function methods:_destroyShadowMap(map: any)
	const L, dev = self.L, self.dev
	if not map.trimmed then
		self:_trimShadowMap(map)
	end
	ffi.scope(function(a)
		L.vkFreeDescriptorSets(dev, self.descPool, 1, vk.ptrArray({ map.setA }, a))
	end)
	self:_destroyBlurTarget(map.a)
end

-- Records the depth pass of one map: every caster drawn with its own object -> clip matrix, then the blur passes. sigma = standard deviation of the Gaussian in texels
-- (0 = hard), wide = the same for the second, wider blur (0 = none).
function methods:_recordShadowPass(cb: any, map: any, casters: { Caster }, sigma: number, wide: number)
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
	self:_recordShadowBlur(cb, map, sigma, wide)
end

-- Gaussian blurs up to this standard deviation (texels); wider ones (and the wide "fill" blur) use the dual Kawase blur, whose cost hardly grows with the width
const KAWASE_FROM = 2.5

-- The levels and the offset of a dual Kawase blur with standard deviation `sigma` (texels of the full size map). Measured as a sum of the variances of its steps:
-- about o^2 * (0.181 * 4^(levels + 1) - 2.39) with o = the offset (the last step up is a bilinear read, so it is one step short). The offset stays within 0.5 .. 1.5 where possible.
function methods:_kawaseShape(size: number, sigma: number): (number, number)
	const most = math.clamp(math.floor(math.log(size / 8, 2)), 1, 5)
	local levels = 1
	while levels < most and 2.25 * (0.181 * 4 ^ (levels + 1) - 2.39) < sigma * sigma do
		levels += 1
	end
	const base = math.max(0.181 * 4 ^ (levels + 1) - 2.39, 0.25)
	return levels, math.clamp(sigma / math.sqrt(base), 0.5, 2)
end

-- Draws one full screen triangle into `target` (size x size) with `pipeline`, reading set0. a, b, c, d = the first four push constants.
function methods:_blurPass(
	cb: any,
	target: any,
	size: number,
	pipeline: any,
	set0: any,
	a: number,
	b: number,
	c: number,
	d: number
)
	const L = self.L
	const begin = self.shadowBlurBegin
	const pc = self.shadowBlurPC :: buffer
	vk.set(begin, "VkRenderPassBeginInfo", { framebuffer = target.fb, width = size, height = size })
	L.vkCmdBeginRenderPass(cb, begin, 0)
	self:_setViewport(cb, 0, 0, size, size)
	self:_setScissor(cb, 0, 0, size, size)
	L.vkCmdBindPipeline(cb, 0, pipeline)
	buffer.writef32(pc, 0, a)
	buffer.writef32(pc, 4, b)
	buffer.writef32(pc, 8, c)
	buffer.writef32(pc, 12, d)
	buffer.writef32(pc, 16, 1 / size)
	buffer.writef32(pc, 20, 1 / size)
	L.vkCmdPushConstants(cb, self.shadowBlurLayout, C.SHADER_FRAGMENT, 0, 32, pc)
	self.setArr:writeptr(0, set0)
	L.vkCmdBindDescriptorSets(cb, 0, self.shadowBlurLayout, 0, 1, self.setArr, 0, nil)
	L.vkCmdDraw(cb, 3, 1, 0, 0)
	L.vkCmdEndRenderPass(cb)
end

-- Blurs map.a with the dual Kawase blur into the chain (down to `levels` smaller images, then back up to the first): returns the set of the blurred half size image.
function methods:_kawaseBlur(cb: any, map: any, chain: { any }, sigma: number): any
	const size = map.size
	const levels, offset = self:_kawaseShape(size, sigma)
	for k = #chain + 1, levels do
		table.insert(chain, self:_makeChainLevel(math.max(size // 2 ^ k, 1)))
	end
	local srcSet, srcSize = map.setA, size
	for k = 1, levels do
		const level = chain[k]
		self:_blurPass(cb, level.target, level.size, self.shadowKawasePipeline, srcSet, 1 / srcSize, offset, 0, 0)
		srcSet, srcSize = level.set, level.size
	end
	for k = levels - 1, 1, -1 do
		const level, from = chain[k], chain[k + 1]
		self:_blurPass(cb, level.target, level.size, self.shadowKawasePipeline, from.set, 1 / from.size, offset, 1, 0)
	end
	return chain[1].set
end

-- depth -> the moments (shadow_cov.frag) into map.a, then the blurs. `sigma` (rg, ba of the shader = the shadow): a Gaussian (horizontal map.a -> map.b, vertical map.b -> map.a) or,
-- for a wide one, the dual Kawase chain and a bilinear read back to full size. `wide` (the fill): the Kawase chain of the dynamic map, its first image is read by the model shaders.
-- The wide chain goes first: it reads map.a before the blur above overwrites it.
function methods:_recordShadowBlur(cb: any, map: any, sigma: number, wide: number)
	const size = map.size
	self:_blurPass(cb, map.a, size, self.shadowCovPipeline, map.depthSet, 0, 0, 0, 0)
	if wide > 0.01 and #map.wide > 0 then
		self:_kawaseBlur(cb, map, map.wide, wide)
	end
	if sigma > KAWASE_FROM then
		const narrowSet = self:_kawaseBlur(cb, map, map.narrow, sigma)
		self:_blurPass(cb, map.a, size, self.shadowBlurPipeline, narrowSet, 0, 0, 0, 0)
	elseif sigma > 0.01 then
		self:_blurPass(cb, map.b, size, self.shadowBlurPipeline, map.setA, 1 / size, 0, sigma, 0)
		self:_blurPass(cb, map.a, size, self.shadowBlurPipeline, map.setB, 0, 1 / size, sigma, 0)
	end
end

-- the standard deviation (texels) of the blur of a map for a `softness` setting: softness 1.5 comes out close to the old 3x3 filter's look
function methods:_shadowSigma(softness: number): number
	return math.clamp(softness * 0.7, 0, 24)
end

-- endFrame, before every other pass: redraws the dynamic map of every context that was given casters this frame.
function methods:_renderShadows(cb: any)
	for _, ctx in self.shadowCtxs do
		if ctx.frameId == self.shadowFrame and #ctx.casters > 0 then
			self:_recordShadowPass(
				cb,
				ctx.dyn,
				ctx.casters,
				self:_shadowSigma(ctx.params.softness),
				self:_shadowSigma(ctx.params.fillRadius) * (if ctx.params.fill > 0 then 1 else 0)
			)
		end
	end
end

-- Writes the per-draw block of one draw (the sun data of its context + its two matrices) and returns the dynamic offset of the entry,
-- or nil when this frame's entries are used up.
function methods:_shadowEntry(shadow: any): number?
	if self.shadowCount >= SHADOW_DRAWS - 1 then
		if not self.shadowWarned then
			self.shadowWarned = true
			warn(
				`vkui: more than {SHADOW_DRAWS - 1} lit draws in one frame - the rest is drawn without the sun (SHADOW_DRAWS in configs/renderer.luau)`
			)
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
	if shadow.noFill == true then
		flags += 32 -- no shadow fill on this draw (shaders/material.glsl shadowFill)
	end
	if dyn ~= nil then
		flags += 1
		for i = 1, 16 do
			buffer.writef32(buf, (i - 1) * 4, dyn[i])
		end
	end
	if shadow.lightmap ~= nil and ctx.lightmap ~= nil then
		flags += 16 -- lit by the lightmap atlas (shaders/material.glsl): the colour is read at the second uv set
		buffer.writef32(buf, 224, shadow.lightmap) -- the atlas stores sqrt(light / scale)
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
	buffer.writef32(buf, 188, p.fill)
	buffer.writef32(buf, 228, p.fillRadius)
	buffer.writef32(buf, 232, p.tint)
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

-- The descriptor set a shadow context keeps its sun block + maps in (the OpenGL backend overrides these two).
function methods:_newShadowSet(): any
	return ffi.scope(function(a)
		vk.check(
			self.L.vkAllocateDescriptorSets(
				self.dev,
				vk.new("VkDescriptorSetAllocateInfo", {
					sType = C.ST_DESCRIPTOR_SET_ALLOCATE_INFO,
					descriptorPool = self.shadowPool,
					descriptorSetCount = 1,
					pSetLayouts = vk.ptrArray({ self.shadowDsl }, a),
				}, a),
				self.out
			),
			"vkAllocateDescriptorSets (shadow context)"
		)
		return self.out:readptr(0)
	end)
end

function methods:_freeShadowSet(set: any)
	ffi.scope(function(a)
		self.L.vkFreeDescriptorSets(self.dev, self.shadowPool, 1, vk.ptrArray({ set }, a))
	end)
end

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
	  ctx:setLightmap(texture?, sunFromMap?, indirectColor?) the baked light atlas (see scene/lightmap.luau); sunFromMap = it holds the sun without shadows,
	                                  indirectColor = { r, g, b } the average colour of its sky + bounce light
	drawModel(..., shadow) with shadow = { ctx = ctx, dyn = matrix?, baked = matrix?, occlusion = handle?, lightmap = number? } lights the draw by the sun and shadows it (occlusion: the handle of drawOcclusion).
	lightmap = the scale of the atlas: the model (made by createLightmappedModel) is lit by the atlas instead of the sun and the ambient light; only the dynamic shadow map still darkens the sun's share of it.
]]
function methods:createShadowContext(options: { size: number? }?): any
	if #self.shadowCtxs >= MAX_CONTEXTS then
		error(`renderer: at most {MAX_CONTEXTS} shadow contexts (SHADOW_MAX_CONTEXTS in configs/renderer.luau)`, 2)
	end
	const size = self:_clampShadowSize(if options ~= nil then options.size else nil)
	const ctx = setmetatable({
		renderer = self,
		casters = {},
		frameId = -1,
		params = {
			occlusionDirect = 0,
			sun = { 1, 1, 1 },
			strength = 1,
			ambient = { 0.3, 0.3, 0.3 },
			bias = 0.002,
			bakedBias = 0.002,
			slope = 0,
			bakedSlope = 0,
			softness = 1.5,
			bakedSoftness = 2,
			fill = 0,
			fillRadius = 6,
			tint = 0,
		},
	}, Context)
	ctx.dyn = self:_makeShadowMap(size, true)
	ctx.set = self:_newShadowSet()
	ctx:_writeSet()
	table.insert(self.shadowCtxs, ctx)
	return ctx
end

function Context:_writeSet()
	const r = self.renderer
	r:_writeShadowSet(
		self.set,
		self.dyn.a.view,
		if self.baked ~= nil then self.baked.a.view else r.white.view,
		if self.lightmap ~= nil then self.lightmap.view else r.white.view,
		self.dyn.wide[1].target.view
	)
end

--[[
	ctx:setLightmap(texture?) - the lightmap atlas of the scene (a texture of renderer:createTexture: RGB = sqrt(light / scale), A = the share of the light that comes from the sun),
	or nil to drop it. The context does not own the texture (scene/lightmap.luau destroys it). Draws use it when their `shadow` has `lightmap = scale`.
]]
function Context:setLightmap(texture: any?, sunFromMap: boolean?, indirectColor: { number }?)
	const r = self.renderer
	r:waitIdle()
	self.lightmap = texture
	self.lightmapColor = if texture ~= nil then indirectColor else nil -- the average colour of the light in the shadows of the atlas (scene/shadows.luau gives it to the moving models)
	self.sunFromMap = texture ~= nil and sunFromMap == true -- the atlas holds the sun WITHOUT shadows: the baked map shadows the lightmapped models too (scene/shadows.luau shadowFor)
	self:_writeSet()
end

function Context:setFrame(frame: { [string]: any })
	const r = self.renderer
	const p = self.params
	p.sun, p.ambient, p.strength = frame.sun or p.sun, frame.ambient or p.ambient, frame.strength or p.strength
	p.bias, p.bakedBias = frame.bias or p.bias, frame.bakedBias or p.bakedBias
	p.slope, p.bakedSlope = frame.slope or p.slope, frame.bakedSlope or p.bakedSlope
	p.softness, p.bakedSoftness = frame.softness or p.softness, frame.bakedSoftness or p.bakedSoftness
	p.fill, p.fillRadius, p.tint = frame.fill or p.fill, frame.fillRadius or p.fillRadius, frame.tint or p.tint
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
	r:waitIdle()
	r:_destroyShadowMap(self.dyn)
	self.dyn = r:_makeShadowMap(n, true)
	self:_writeSet()
end

-- Renders `casters` into a fresh baked map and keeps it until clearBaked / the next bake. Waits for the GPU, so call it at load time, not every frame.
function Context:bake(casters: { Caster }, resolution: number?, softness: number?): number
	const r = self.renderer
	const n = r:_clampShadowSize(resolution or self.dyn.size)
	r:waitIdle()
	if self.baked ~= nil then
		r:_destroyShadowMap(self.baked)
		self.baked = nil
	end
	self.baked = r:_makeShadowMap(n, false)
	r:_oneTime(function(cb)
		r:_recordShadowPass(cb, self.baked, casters, r:_shadowSigma(softness or self.params.bakedSoftness), 0)
	end)
	r:_trimShadowMap(self.baked) -- only the blurred image is read from now on
	self:_writeSet()
	return n
end

function Context:clearBaked()
	const r = self.renderer
	if self.baked == nil then
		return
	end
	r:waitIdle()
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
	r:waitIdle()
	if self.baked ~= nil then
		r:_destroyShadowMap(self.baked)
		self.baked = nil
	end
	r:_destroyShadowMap(self.dyn)
	r:_freeShadowSet(self.set)
end

return {
	methods = methods,
}
