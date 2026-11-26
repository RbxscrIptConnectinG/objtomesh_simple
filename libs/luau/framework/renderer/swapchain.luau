--[[
	renderer/swapchain.luau - Swapchain, framebuffers and recreation on resize.
]]

const vk = require("./vk")
const ffi = zune.ffi
const C = vk.C

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

--------------------------------------------------------------------------
-- Swapchain
--------------------------------------------------------------------------

function methods:_createSwapchain(): boolean
	const L = self.L
	return ffi.scope(function(a)
		const caps = a:alloc(64, 8)
		vk.check(L.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(self.pd, self.surface, caps), "surface capabilities")
		const minImg, maxImg = caps:readu32(0), caps:readu32(4)
		local w, h = caps:readu32(8), caps:readu32(12)
		if w == 0xFFFFFFFF then -- surface size determined by the swapchain
			w, h = self.window:getFramebufferSize()
			w = math.clamp(w, caps:readu32(16), caps:readu32(24))
			h = math.clamp(h, caps:readu32(20), caps:readu32(28))
		end
		if w == 0 or h == 0 then
			return false
		end

		if not self.format then
			vk.check(L.vkGetPhysicalDeviceSurfaceFormatsKHR(self.pd, self.surface, self.cnt, nil), "surface formats")
			const n = self.cnt:readu32(0)
			const fm = a:alloc(8 * n, 8)
			L.vkGetPhysicalDeviceSurfaceFormatsKHR(self.pd, self.surface, self.cnt, fm)
			local pick = 0
			for i = 0, n - 1 do
				const fmt, cs = fm:readu32(i * 8), fm:readu32(i * 8 + 4)
				if cs == 0 and fmt == C.FORMAT_B8G8R8A8_UNORM then
					pick = i
					break
				elseif cs == 0 and fmt == C.FORMAT_R8G8B8A8_UNORM then
					pick = i
				end
			end
			self.format, self.colorSpace = fm:readu32(pick * 8), fm:readu32(pick * 8 + 4)
		end

		local alpha = 1
		const supportedAlpha = caps:readu32(44)
		-- VkCompositeAlphaFlagBitsKHR: 1 opaque, 2 pre-multiplied, 4 post-multiplied, 8 inherit. The UI blends into premultiplied colours, so
		-- a transparent window asks for 2 (then 8: the window system decides); otherwise the first supported one, as before.
		const order: { number } = if self.transparent then { 2, 8, 1, 4 } else { 1, 2, 4, 8 }
		for _, bitv in order do
			if bit32.btest(supportedAlpha, bitv) then
				alpha = bitv
				break
			end
		end
		self.transparentActive = self.transparent and (alpha == 2 or alpha == 8)
		self.compositeAlpha, self.supportedCompositeAlpha = alpha, supportedAlpha
		if self.transparent and not self.transparentActive and not self.warnedTransparent then
			self.warnedTransparent = true
			warn("vkui: the graphics driver does not offer a transparent swapchain (compositeAlpha pre-multiplied / inherit) - the window stays opaque. "
				.. "Use a chroma-key colour instead (clearColor = {0, 1, 0, 1}) and the Chroma Key filter in OBS.")
		end

		local imageCount = minImg + 1
		if maxImg > 0 and imageCount > maxImg then
			imageCount = maxImg
		end

		const info = vk.new("VkSwapchainCreateInfoKHR", {
			sType = C.ST_SWAPCHAIN_CREATE_INFO, surface = self.surface, minImageCount = imageCount,
			imageFormat = self.format, imageColorSpace = self.colorSpace, width = w, height = h,
			imageArrayLayers = 1, imageUsage = C.IMAGE_COLOR_ATTACHMENT, imageSharingMode = 0,
			preTransform = caps:readu32(40), compositeAlpha = alpha, presentMode = C.PRESENT_MODE_FIFO, clipped = 1,
			oldSwapchain = self.retiredSwapchain, -- keeps the last picture on screen until the first frame of the new swapchain arrives
		}, a)
		const sc: any = { width = w, height = h, images = {}, views = {}, fbs = {}, renderFinished = {} }
		vk.check(L.vkCreateSwapchainKHR(self.dev, info, nil, self.out), "vkCreateSwapchainKHR")
		sc.handle = self.out:readptr(0)

		vk.check(L.vkGetSwapchainImagesKHR(self.dev, sc.handle, self.cnt, nil), "swapchain images")
		const n = self.cnt:readu32(0)
		const imgs = a:alloc(8 * n, 8)
		L.vkGetSwapchainImagesKHR(self.dev, sc.handle, self.cnt, imgs)
		for i = 1, n do
			sc.images[i] = imgs:readptr((i - 1) * 8)
			sc.views[i] = self:_makeView(sc.images[i], self.format, C.ASPECT_COLOR)
			sc.renderFinished[i] = self:_create("vkCreateSemaphore", vk.new("VkSemaphoreCreateInfo", { sType = C.ST_SEMAPHORE_CREATE_INFO }, a))
		end

		sc.depth = self:_makeImage(w, h, self.depthFormat, C.IMAGE_DEPTH_ATTACHMENT, C.MEM_DEVICE_LOCAL)
		sc.depthView = self:_makeView(sc.depth.image, self.depthFormat, if self.hasStencil then 6 else C.ASPECT_DEPTH)

		self.sc = sc
		self.width, self.height = w, h
		self.fbw, self.fbh = self.window:getFramebufferSize() -- the window size this swapchain was built for (beginFrame rebuilds when it changes)
		self.needsRecreate = false
		-- Right after a maximize / restore the surface can still report the OLD extent while the window is already bigger. The swapchain then
		-- has the old size but fbw/fbh say it is up to date, so it would never be rebuilt. Look again on the next frames (a few times at most:
		-- a real mismatch, e.g. a clamped extent, must not rebuild forever).
		if w ~= self.fbw or h ~= self.fbh then
			const tag = `{self.fbw}x{self.fbh}`
			if self.retryTag ~= tag then
				self.retryTag, self.sizeRetries = tag, 0 -- a new window size gets its own retries
			end
			self.sizeRetries = (self.sizeRetries or 0) + 1
			if self.sizeRetries <= 5 then
				self.needsRecreate = true
			end
		else
			self.sizeRetries = 0
		end
		return true
	end)
end

function methods:_createFramebuffers()
	ffi.scope(function(a)
		const sc = self.sc
		for i, view in sc.views do
			sc.fbs[i] = self:_create("vkCreateFramebuffer", vk.new("VkFramebufferCreateInfo", {
				sType = C.ST_FRAMEBUFFER_CREATE_INFO, renderPass = self.renderPass, attachmentCount = 2,
				pAttachments = vk.ptrArray({ view, sc.depthView }, a), width = sc.width, height = sc.height, layers = 1,
			}, a))
		end
	end)
end

-- keepHandle: leave the VkSwapchainKHR itself alive (self.retiredSwapchain) so _createSwapchain can hand it over as oldSwapchain.
-- Destroying it first blanks the window until the next present - that was the flicker while resizing.
function methods:_destroySwapchain(keepHandle: boolean?)
	const L, dev, sc = self.L, self.dev, self.sc
	if not sc then
		return
	end
	self:_destroyFxTargets() -- window-sized, framebuffers refer to the depth view
	for _, fb in sc.fbs do L.vkDestroyFramebuffer(dev, fb, nil) end
	for _, v in sc.views do L.vkDestroyImageView(dev, v, nil) end
	for _, s in sc.renderFinished do L.vkDestroySemaphore(dev, s, nil) end
	L.vkDestroyImageView(dev, sc.depthView, nil)
	L.vkDestroyImage(dev, sc.depth.image, nil)
	L.vkFreeMemory(dev, sc.depth.memory, nil)
	if keepHandle then
		self.retiredSwapchain = sc.handle
	else
		L.vkDestroySwapchainKHR(dev, sc.handle, nil)
	end
	self.sc = nil
end

function methods:_recreateSwapchain(): boolean
	self.L.vkDeviceWaitIdle(self.dev)
	self:_destroySwapchain(true)
	const created = self:_createSwapchain()
	const old = self.retiredSwapchain
	if old ~= nil then
		self.retiredSwapchain = nil
		self.L.vkDestroySwapchainKHR(self.dev, old, nil)
	end
	if not created then
		return false
	end
	self:_createFramebuffers()
	return true
end

return {
	methods = methods,
}
