--[[
	renderer/create.luau - Renderer.new (instance, device, queues, buffers, descriptors) and Renderer:destroy.
]]

const ffi = zune.ffi
const vk = require("./vk")
const fxLoader = require("./fx")
const C = vk.C
const core = require("./core")

const rendererConfig = require("../configs/renderer")
const FRAMES = rendererConfig.FRAMES
const MAX_TEXTURES = rendererConfig.MAX_TEXTURES
const MAX_VERTICES = rendererConfig.MAX_VERTICES
const UI_STRIDE = rendererConfig.UI_STRIDE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

--------------------------------------------------------------------------
-- Construction
--------------------------------------------------------------------------

-- `Renderer` is the class table (see init.luau) that becomes the metatable of the new renderer.
const function new(Renderer: any, glfw: any, window: any, options: core.Options?): any
	const o: core.Options = options or {}
	const self: any = setmetatable({}, Renderer)
	self.glfw, self.window = glfw, window
	self.api = "vulkan"
	self.L = vk.open(o.libraryPath)
	self.maxVerts = o.maxVertices or MAX_VERTICES
	self.transparent = o.transparent == true
	self.clearColor = o.clearColor or (if self.transparent then { 0, 0, 0, 0 } else { 0.09, 0.09, 0.11, 1 })
	self.textures, self.models = {}, {}
	self.preSubmit = {} -- functions called at the start of endFrame (e.g. glyph-atlas uploads)
	self.persist = vk.arena() -- native memory that lives as long as the renderer
	const L = self.L
	const a = vk.arena()

	-- persistent scratch memory (never freed until destroy)
	self.out = ffi.alloc(16, 8)
	self.cnt = ffi.alloc(16, 8)
	self.memProps = ffi.alloc(1024, 8)

	if not glfw.vulkanSupported() then
		error("vulkan: GLFW reports Vulkan is not supported on this system")
	end

	-- instance
	const extCount, extNames = glfw.getRequiredInstanceExtensions()
	const appInfo = vk.new("VkApplicationInfo", {
		sType = C.ST_APPLICATION_INFO, pApplicationName = a:cstr(o.appName or "zune-vkui"),
		apiVersion = C.API_VERSION_1_0,
	}, a)
	const instFields: any = {
		sType = C.ST_INSTANCE_CREATE_INFO, pApplicationInfo = appInfo,
		enabledExtensionCount = extCount, ppEnabledExtensionNames = extNames,
	}
	if o.validation then
		instFields.enabledLayerCount = 1
		instFields.ppEnabledLayerNames = vk.ptrArray({ a:cstr("VK_LAYER_KHRONOS_validation") }, a)
	end
	vk.check(L.vkCreateInstance(vk.new("VkInstanceCreateInfo", instFields, a), nil, self.out), "vkCreateInstance")
	self.instance = self.out:readptr(0)

	-- surface
	vk.check(glfw.createWindowSurface(self.instance, window, self.out), "glfwCreateWindowSurface")
	self.surface = self.out:readptr(0)

	-- physical device + queue family (graphics + present)
	vk.check(L.vkEnumeratePhysicalDevices(self.instance, self.cnt, nil), "enumerate devices")
	const n = self.cnt:readu32(0)
	if n == 0 then
		error("vulkan: no physical devices found")
	end
	const devs = a:alloc(8 * n)
	L.vkEnumeratePhysicalDevices(self.instance, self.cnt, devs)
	const props = a:alloc(1024)
	local bestScore = 0
	for i = 0, n - 1 do
		const pd = devs:readptr(i * 8)
		L.vkGetPhysicalDeviceQueueFamilyProperties(pd, self.cnt, nil)
		const fc = self.cnt:readu32(0)
		const fams = a:alloc(24 * math.max(fc, 1))
		L.vkGetPhysicalDeviceQueueFamilyProperties(pd, self.cnt, fams)
		for f = 0, fc - 1 do
			if bit32.band(fams:readu32(f * 24), C.QUEUE_GRAPHICS) ~= 0 then
				L.vkGetPhysicalDeviceSurfaceSupportKHR(pd, f, self.surface, self.cnt)
				if self.cnt:readu32(0) == 1 then
					L.vkGetPhysicalDeviceProperties(pd, props)
					const score = if props:readu32(16) == C.DEVICE_TYPE_DISCRETE then 2 else 1
					if score > bestScore then
						bestScore, self.pd, self.family = score, pd, f
					end
					break
				end
			end
		end
	end
	if not self.pd then
		error("vulkan: no device with a graphics+present queue found")
	end
	L.vkGetPhysicalDeviceMemoryProperties(self.pd, self.memProps)

	-- logical device
	const qci = vk.new("VkDeviceQueueCreateInfo", {
		sType = C.ST_DEVICE_QUEUE_CREATE_INFO, queueFamilyIndex = self.family, queueCount = 1,
		pQueuePriorities = vk.f32Array({ 1.0 }, a),
	}, a)
	const dci = vk.new("VkDeviceCreateInfo", {
		sType = C.ST_DEVICE_CREATE_INFO, queueCreateInfoCount = 1, pQueueCreateInfos = qci,
		enabledExtensionCount = 1, ppEnabledExtensionNames = vk.ptrArray({ a:cstr("VK_KHR_swapchain") }, a),
	}, a)
	vk.check(L.vkCreateDevice(self.pd, dci, nil, self.out), "vkCreateDevice")
	self.dev = self.out:readptr(0)
	L.vkGetDeviceQueue(self.dev, self.family, 0, self.out)
	self.queue = self.out:readptr(0)

	-- command pool + buffers (FRAMES for rendering, 1 for uploads)
	self.cmdPool = self:_create("vkCreateCommandPool", vk.new("VkCommandPoolCreateInfo", {
		sType = C.ST_COMMAND_POOL_CREATE_INFO, flags = C.COMMAND_POOL_RESET, queueFamilyIndex = self.family,
	}, a))
	const cbOut = a:alloc(8 * (FRAMES + 1))
	vk.check(L.vkAllocateCommandBuffers(self.dev, vk.new("VkCommandBufferAllocateInfo", {
		sType = C.ST_COMMAND_BUFFER_ALLOCATE_INFO, commandPool = self.cmdPool, level = 0, commandBufferCount = FRAMES + 1,
	}, a), cbOut), "vkAllocateCommandBuffers")
	self.cmdBufs = {}
	for i = 1, FRAMES do
		self.cmdBufs[i] = cbOut:readptr((i - 1) * 8)
	end
	self.uploadCmd = cbOut:readptr(FRAMES * 8)

	-- per-frame sync objects and small native arrays
	self.imageAvailable, self.fences, self.fenceArrs = {}, {}, {}
	for i = 1, FRAMES do
		self.imageAvailable[i] = self:_create("vkCreateSemaphore", vk.new("VkSemaphoreCreateInfo", { sType = C.ST_SEMAPHORE_CREATE_INFO }, a))
		self.fences[i] = self:_create("vkCreateFence", vk.new("VkFenceCreateInfo", { sType = C.ST_FENCE_CREATE_INFO, flags = C.FENCE_SIGNALED }, a))
		self.fenceArrs[i] = ffi.alloc(8, 8)
		self.fenceArrs[i]:writeptr(0, self.fences[i])
	end
	self.frame = 1
	self.idxOut = ffi.alloc(8, 8)
	self.bufArr, self.offArr, self.setArr = ffi.alloc(8, 8), ffi.alloc(8, 8), ffi.alloc(8, 8)
	self.waitSemArr, self.sigSemArr, self.cbArr, self.swapArr = ffi.alloc(8, 8), ffi.alloc(8, 8), ffi.alloc(8, 8), ffi.alloc(8, 8)
	self.stageMask = ffi.alloc(8, 8)
	self.stageMask:writeu32(0, C.STAGE_COLOR_ATTACHMENT_OUTPUT)
	self.vp = ffi.alloc(24, 8)
	self.rect = ffi.alloc(16, 8)
	self.pcUI = ffi.alloc(8, 8)
	self.modeBuf = buffer.create(4) -- fragment push constant of the UI pipelines: interpolation mode
	self.fragPC = buffer.create(32) -- fragment push constant of the model pipelines (material.glsl)
	self.setArr5 = ffi.alloc(40, 8)

	-- sampler, descriptor layout/pool
	self.sampler = self:_create("vkCreateSampler", vk.new("VkSamplerCreateInfo", {
		sType = C.ST_SAMPLER_CREATE_INFO, magFilter = 1, minFilter = 1, mipmapMode = 0,
		addressModeU = 2, addressModeV = 2, addressModeW = 2, maxAnisotropy = 1.0, maxLod = 1.0,
	}, a))
	self.samplerNearest = self:_create("vkCreateSampler", vk.new("VkSamplerCreateInfo", {
		sType = C.ST_SAMPLER_CREATE_INFO, magFilter = 0, minFilter = 0, mipmapMode = 0,
		addressModeU = 2, addressModeV = 2, addressModeW = 2, maxAnisotropy = 1.0, maxLod = 1.0,
	}, a))
	const binding = vk.new("VkDescriptorSetLayoutBinding", {
		binding = 0, descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, descriptorCount = 1, stageFlags = C.SHADER_FRAGMENT,
	}, a)
	self.dsl = self:_create("vkCreateDescriptorSetLayout", vk.new("VkDescriptorSetLayoutCreateInfo", {
		sType = C.ST_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, bindingCount = 1, pBindings = binding,
	}, a))
	const poolSize = vk.new("VkDescriptorPoolSize", { type = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, descriptorCount = MAX_TEXTURES }, a)
	self.descPool = self:_create("vkCreateDescriptorPool", vk.new("VkDescriptorPoolCreateInfo", {
		sType = C.ST_DESCRIPTOR_POOL_CREATE_INFO, flags = C.DESCRIPTOR_POOL_FREE_SET,
		maxSets = MAX_TEXTURES, poolSizeCount = 1, pPoolSizes = poolSize,
	}, a))

	-- depth format
	-- a format with a stencil aspect is preferred (drawModel's clear = "stencil"; the highlights no longer need it)
	self.depthFormat = 0
	self.hasStencil = false
	const fp = a:alloc(16)
	for _, fmt in { 130, 129, C.FORMAT_D32_SFLOAT, C.FORMAT_X8_D24, C.FORMAT_D16_UNORM } do -- 130 D32_SFLOAT_S8_UINT, 129 D24_UNORM_S8_UINT
		L.vkGetPhysicalDeviceFormatProperties(self.pd, fmt, fp)
		if bit32.btest(fp:readu32(4), 0x200) then -- optimalTilingFeatures & DEPTH_STENCIL_ATTACHMENT
			self.depthFormat = fmt
			self.hasStencil = fmt == 130 or fmt == 129
			break
		end
	end
	if self.depthFormat == 0 then
		error("vulkan: no supported depth format")
	end
	-- shadow maps (renderer/shadows.luau): a depth format that is both a depth attachment and sampled (D16 must be, so this practically always works)
	self.shadowFormat = 0
	for _, fmt in { C.FORMAT_D32_SFLOAT, C.FORMAT_X8_D24, C.FORMAT_D16_UNORM } do
		L.vkGetPhysicalDeviceFormatProperties(self.pd, fmt, fp)
		if bit32.band(fp:readu32(4), 0x201) == 0x201 then -- DEPTH_STENCIL_ATTACHMENT | SAMPLED_IMAGE
			self.shadowFormat = fmt
			break
		end
	end
	-- VkPhysicalDeviceLimits starts at byte 296 of VkPhysicalDeviceProperties: maxImageDimension1D, then maxImageDimension2D
	L.vkGetPhysicalDeviceProperties(self.pd, props)
	self.maxShadowDim = math.min(props:readu32(300), 8192)
	self.maxImageDim = props:readu32(300) -- maxImageDimension2D: the biggest screenshot side (capture.luau)
	-- resets depth (1.0) and stencil (0) inside a model view
	self.clearAtt = vk.new("VkClearAttachment", {
		aspectMask = if self.hasStencil then 6 else C.ASPECT_DEPTH, colorAttachment = 0, v0 = 1.0, v1 = 0,
	}, self.persist)
	self.clearAttStencil = vk.new("VkClearAttachment", { aspectMask = 4, colorAttachment = 0, v0 = 1.0, v1 = 0 }, self.persist) -- stencil only
	a:free()

	-- swapchain-dependent objects
	if not self:_createSwapchain() then
		error("vulkan: window has zero size at startup")
	end
	self:_createShadowObjects()
	self:_createSkinObjects()
	self:_createRenderPass()
	self:_createFramebuffers()
	self.effectDirOpt = o.effectDir
	self:_createPipelines(o.shaders, o)

	-- per-frame UI vertex buffers + CPU staging
	self.uiBufs = {}
	for i = 1, FRAMES do
		self.uiBufs[i] = self:_makeBuffer(self.maxVerts * UI_STRIDE, C.BUFFER_VERTEX, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	end
	self.cpu = buffer.create(self.maxVerts * UI_STRIDE)
	self.vcount, self.cmds, self.clipStack = 0, {}, {}
	self.root, self.layerStack = self.cmds, {}

	-- persistent per-frame structs (updated each frame)
	const p = self.persist
	self.clearValues = p:alloc(32)
	self.rpBegin = vk.new("VkRenderPassBeginInfo", {
		sType = C.ST_RENDER_PASS_BEGIN_INFO, renderPass = self.renderPass, clearValueCount = 2, pClearValues = self.clearValues,
	}, p)
	self.beginInfo = vk.new("VkCommandBufferBeginInfo", { sType = C.ST_COMMAND_BUFFER_BEGIN_INFO }, p)
	self.submit = vk.new("VkSubmitInfo", {
		sType = C.ST_SUBMIT_INFO, waitSemaphoreCount = 1, pWaitSemaphores = self.waitSemArr, pWaitDstStageMask = self.stageMask,
		commandBufferCount = 1, pCommandBuffers = self.cbArr, signalSemaphoreCount = 1, pSignalSemaphores = self.sigSemArr,
	}, p)
	self.present = vk.new("VkPresentInfoKHR", {
		sType = C.ST_PRESENT_INFO, waitSemaphoreCount = 1, pWaitSemaphores = self.sigSemArr,
		swapchainCount = 1, pSwapchains = self.swapArr, pImageIndices = self.idxOut,
	}, p)
	self.clearRect = vk.new("VkClearRect", { layerCount = 1 }, p)
	-- effect layers (shaders / viewShaders props)
	self.layerClear = p:alloc(32) -- colour (0,0,0,0), depth 1.0, stencil 0
	for i = 0, 3 do
		self.layerClear:writef32(i * 4, 0.0)
	end
	self.layerClear:writef32(16, 1.0)
	self.layerClear:writeu32(20, 0)
	self.rpBeginAux = vk.new("VkRenderPassBeginInfo", {
		sType = C.ST_RENDER_PASS_BEGIN_INFO, renderPass = self.layerPass, clearValueCount = 2, pClearValues = self.layerClear,
	}, p)
	self.setArr2 = ffi.alloc(24, 8) -- the three descriptor sets of an effect pass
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

--------------------------------------------------------------------------
-- Teardown
--------------------------------------------------------------------------

function methods:destroy()
	if self.destroyed then
		return
	end
	self.destroyed = true
	const L, dev = self.L, self.dev
	L.vkDeviceWaitIdle(dev)
	for t in self.textures do t:destroy() end
	for m in self.models do m:destroy() end
	for _, b in self.uiBufs do self:_destroyBuffer(b) end
	self:_destroyShadows()
	self:_destroySkin()
	L.vkDestroyPipeline(dev, self.uiPipeline, nil)
	L.vkDestroyPipeline(dev, self.modelPipeline, nil)
	L.vkDestroyPipeline(dev, self.modelPipelineCull, nil)
	L.vkDestroyPipeline(dev, self.modelPipelineDither, nil)
	L.vkDestroyPipeline(dev, self.modelPipelineDitherCull, nil)
	L.vkDestroyPipeline(dev, self.modelPipelineDepth, nil)
	L.vkDestroyPipeline(dev, self.modelPipelineDepthCull, nil)
	L.vkDestroyPipeline(dev, self.hlMaskPipeline, nil)
	L.vkDestroyPipeline(dev, self.hlMaskPipelineCull, nil)
	L.vkDestroyPipeline(dev, self.aoPipeline, nil)
	L.vkDestroyPipeline(dev, self.aoPipelineCull, nil)
	for _, e in self.fxCache do L.vkDestroyPipeline(dev, e.pipeline, nil) end
	L.vkDestroyPipeline(dev, self.fxCompositePipeline, nil)
	L.vkDestroyPipelineLayout(dev, self.fxLayout, nil)
	L.vkDestroyPipelineLayout(dev, self.uiLayout, nil)
	L.vkDestroyPipelineLayout(dev, self.modelLayout, nil)
	for _, m in self.mods do L.vkDestroyShaderModule(dev, m, nil) end
	self:_destroySwapchain()
	L.vkDestroyRenderPass(dev, self.renderPass, nil)
	L.vkDestroyRenderPass(dev, self.layerPass, nil)
	L.vkDestroyRenderPass(dev, self.fxPass, nil)
	L.vkDestroyDescriptorPool(dev, self.descPool, nil)
	L.vkDestroyDescriptorSetLayout(dev, self.dsl, nil)
	L.vkDestroySampler(dev, self.sampler, nil)
	L.vkDestroySampler(dev, self.samplerNearest, nil)
	for i = 1, FRAMES do
		L.vkDestroySemaphore(dev, self.imageAvailable[i], nil)
		L.vkDestroyFence(dev, self.fences[i], nil)
	end
	L.vkDestroyCommandPool(dev, self.cmdPool, nil)
	L.vkDestroyDevice(dev, nil)
	L.vkDestroySurfaceKHR(self.instance, self.surface, nil)
	L.vkDestroyInstance(self.instance, nil)
end

return {
	methods = methods,
	new = new,
}
