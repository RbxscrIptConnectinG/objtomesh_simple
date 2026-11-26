--[[
	renderer/vkutil.luau - Low-level Vulkan helpers: object creation, memory, buffers, images, one-time command buffers, barriers.
]]

const vk = require("./vk")
const ffi = zune.ffi
const C = vk.C

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

--------------------------------------------------------------------------
-- Low-level helpers
--------------------------------------------------------------------------

-- Calls vkCreateXxx(device, info, NULL, out) and returns the new handle.
function methods:_create(fname: string, info: any): any
	vk.check(self.L[fname](self.dev, info, nil, self.out), fname)
	return self.out:readptr(0)
end

function methods:_memType(typeBits: number, props: number): number
	const mp = self.memProps
	for i = 0, mp:readu32(0) - 1 do
		const flags = mp:readu32(4 + i * 8)
		if bit32.btest(typeBits, bit32.lshift(1, i)) and bit32.band(flags, props) == props then
			return i
		end
	end
	error("vulkan: no suitable memory type")
end

function methods:_allocMem(size: number, typeBits: number, props: number, a: any): any
	const info = vk.new("VkMemoryAllocateInfo", {
		sType = C.ST_MEMORY_ALLOCATE_INFO,
		allocationSize = size,
		memoryTypeIndex = self:_memType(typeBits, props),
	}, a)
	vk.check(self.L.vkAllocateMemory(self.dev, info, nil, self.out), "vkAllocateMemory")
	return self.out:readptr(0)
end

function methods:_makeBuffer(size: number, usage: number, props: number): any
	return ffi.scope(function(a)
		const info = vk.new("VkBufferCreateInfo", {
			sType = C.ST_BUFFER_CREATE_INFO, size = size, usage = usage, sharingMode = 0,
		}, a)
		const buf = self:_create("vkCreateBuffer", info)
		const req = a:alloc(32, 8)
		self.L.vkGetBufferMemoryRequirements(self.dev, buf, req)
		const mem = self:_allocMem(req:readu64(0, true), req:readu32(16), props, a)
		vk.check(self.L.vkBindBufferMemory(self.dev, buf, mem, 0), "vkBindBufferMemory")
		const res: any = { buffer = buf, memory = mem, size = size }
		if bit32.band(props, C.MEM_HOST_VISIBLE) ~= 0 then
			vk.check(self.L.vkMapMemory(self.dev, mem, 0, vk.U64_MAX, 0, self.out), "vkMapMemory")
			res.mapped = self.out:readptr(0)
		end
		return res
	end)
end

function methods:_destroyBuffer(b: any)
	self.L.vkDestroyBuffer(self.dev, b.buffer, nil)
	self.L.vkFreeMemory(self.dev, b.memory, nil) -- freeing also unmaps
end

function methods:_makeImage(width: number, height: number, format: number, usage: number, props: number): any
	return ffi.scope(function(a)
		const info = vk.new("VkImageCreateInfo", {
			sType = C.ST_IMAGE_CREATE_INFO, imageType = 1, format = format,
			width = width, height = height, depth = 1, mipLevels = 1, arrayLayers = 1,
			samples = 1, tiling = 0, usage = usage, sharingMode = 0, initialLayout = C.LAYOUT_UNDEFINED,
		}, a)
		const image = self:_create("vkCreateImage", info)
		const req = a:alloc(32, 8)
		self.L.vkGetImageMemoryRequirements(self.dev, image, req)
		const mem = self:_allocMem(req:readu64(0, true), req:readu32(16), props, a)
		vk.check(self.L.vkBindImageMemory(self.dev, image, mem, 0), "vkBindImageMemory")
		return { image = image, memory = mem }
	end)
end

function methods:_makeView(image: any, format: number, aspect: number): any
	return ffi.scope(function(a)
		const info = vk.new("VkImageViewCreateInfo", {
			sType = C.ST_IMAGE_VIEW_CREATE_INFO, image = image, viewType = 1, format = format,
			aspectMask = aspect, levelCount = 1, layerCount = 1,
		}, a)
		const view = self:_create("vkCreateImageView", info)
		return view
	end)
end

-- Records and submits a one-off command buffer, then waits for the queue.
function methods:_oneTime(record: (any) -> ())
	const L = self.L
	const cb = self.uploadCmd
	vk.check(L.vkResetCommandBuffer(cb, 0), "reset upload cmd")
	ffi.scope(function(a)
		const begin = vk.new("VkCommandBufferBeginInfo", {
			sType = C.ST_COMMAND_BUFFER_BEGIN_INFO, flags = C.CMD_ONE_TIME_SUBMIT,
		}, a)
		vk.check(L.vkBeginCommandBuffer(cb, begin), "begin upload cmd")
		record(cb)
		vk.check(L.vkEndCommandBuffer(cb), "end upload cmd")
		const cbs = vk.ptrArray({ cb }, a)
		const submit = vk.new("VkSubmitInfo", { sType = C.ST_SUBMIT_INFO, commandBufferCount = 1, pCommandBuffers = cbs }, a)
		vk.check(L.vkQueueSubmit(self.queue, 1, submit, nil), "upload submit")
		vk.check(L.vkQueueWaitIdle(self.queue), "upload wait")
	end)
end

function methods:_barrier(cb: any, image: any, oldL: number, newL: number, srcA: number, dstA: number, srcS: number, dstS: number, aspect: number)
	ffi.scope(function(a)
		const barrier = vk.new("VkImageMemoryBarrier", {
			sType = C.ST_IMAGE_MEMORY_BARRIER, srcAccessMask = srcA, dstAccessMask = dstA,
			oldLayout = oldL, newLayout = newL,
			srcQueueFamilyIndex = C.SUBPASS_EXTERNAL, dstQueueFamilyIndex = C.SUBPASS_EXTERNAL, -- VK_QUEUE_FAMILY_IGNORED == ~0u
			image = image, aspectMask = aspect, levelCount = 1, layerCount = 1,
		}, a)
		self.L.vkCmdPipelineBarrier(cb, srcS, dstS, 0, 0, nil, 0, nil, 1, barrier)
	end)
end

return {
	methods = methods,
}
