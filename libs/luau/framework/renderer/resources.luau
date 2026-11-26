--[[
	renderer/resources.luau - Textures (create / load / update / destroy) and models.
]]

const vk = require("./vk")
const ffi = zune.ffi
const imageLib = require("../image")
const C = vk.C

const MODEL_STRIDE = require("../configs/renderer").MODEL_STRIDE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

const Texture = {}
Texture.__index = Texture

const Model = {}
Model.__index = Model

--------------------------------------------------------------------------
-- Textures and models
--------------------------------------------------------------------------

-- Allocate a descriptor set for one (image view, sampler) pair out of the renderer's descriptor pool.
function methods:_makeSet(view: any, sampler: any): any
	const L = self.L
	return ffi.scope(function(a)
		vk.check(L.vkAllocateDescriptorSets(self.dev, vk.new("VkDescriptorSetAllocateInfo", {
			sType = C.ST_DESCRIPTOR_SET_ALLOCATE_INFO, descriptorPool = self.descPool, descriptorSetCount = 1,
			pSetLayouts = vk.ptrArray({ self.dsl }, a),
		}, a), self.out), "vkAllocateDescriptorSets (too many textures?)")
		const set = self.out:readptr(0)
		const imageInfo = vk.new("VkDescriptorImageInfo", { sampler = sampler, imageView = view, imageLayout = C.LAYOUT_SHADER_READ_ONLY }, a)
		L.vkUpdateDescriptorSets(self.dev, 1, vk.new("VkWriteDescriptorSet", {
			sType = C.ST_WRITE_DESCRIPTOR_SET, dstSet = set, dstBinding = 0, descriptorCount = 1,
			descriptorType = C.DESCRIPTOR_COMBINED_IMAGE_SAMPLER, pImageInfo = imageInfo,
		}, a), 0, nil)
		return set
	end)
end

-- rgba: buffer of width*height*4 bytes (non-premultiplied RGBA8).
function methods:createTexture(width: number, height: number, rgba: buffer): any
	const size = width * height * 4
	assert(buffer.len(rgba) >= size, "createTexture: rgba buffer too small")
	const L = self.L
	const staging = self:_makeBuffer(size, C.BUFFER_TRANSFER_SRC, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	staging.mapped:write(0, rgba, 0, size)

	const img = self:_makeImage(width, height, C.FORMAT_R8G8B8A8_UNORM, C.IMAGE_TRANSFER_DST + C.IMAGE_SAMPLED, C.MEM_DEVICE_LOCAL)
	const view = self:_makeView(img.image, C.FORMAT_R8G8B8A8_UNORM, C.ASPECT_COLOR)

	self:_oneTime(function(cb)
		self:_barrier(cb, img.image, C.LAYOUT_UNDEFINED, C.LAYOUT_TRANSFER_DST, 0, C.ACCESS_TRANSFER_WRITE,
			C.STAGE_TOP_OF_PIPE, C.STAGE_TRANSFER, C.ASPECT_COLOR)
		ffi.scope(function(a)
			const region = vk.new("VkBufferImageCopy", { aspectMask = C.ASPECT_COLOR, layerCount = 1, width = width, height = height, depth = 1 }, a)
			L.vkCmdCopyBufferToImage(cb, staging.buffer, img.image, C.LAYOUT_TRANSFER_DST, 1, region)
		end)
		self:_barrier(cb, img.image, C.LAYOUT_TRANSFER_DST, C.LAYOUT_SHADER_READ_ONLY, C.ACCESS_TRANSFER_WRITE, C.ACCESS_SHADER_READ,
			C.STAGE_TRANSFER, C.STAGE_FRAGMENT_SHADER, C.ASPECT_COLOR)
	end)
	self:_destroyBuffer(staging)

	const set = self:_makeSet(view, self.sampler)

	const tex = setmetatable({ renderer = self, width = width, height = height, image = img, view = view, set = set }, Texture)
	self.textures[tex] = true
	return tex
end

-- data: PNG or SVG file contents (string or buffer). PNG needs zune.serde.zlib.
-- options (SVG only): { width =, height =, scale =, color =, background =, preserveAspectRatio =, bleed = }, see image/svg
function methods:loadImage(data: string | buffer, options: { [string]: any }?): any
	const w, h, rgba = imageLib.decode(data, options)
	return self:createTexture(w, h, rgba)
end

function methods:loadImageFile(path: string, options: { [string]: any }?): any
	return self:loadImage(zune.fs.readFile(path, true), options)
end

-- Rasterizes SVG markup into a texture of width x height pixels (omit one for the aspect ratio, both for the intrinsic size).
function methods:loadSvg(markup: string | buffer, width: number?, height: number?, options: { [string]: any }?): any
	const w, h, rgba = imageLib.libs.svg.rasterize(markup, width, height, options)
	return self:createTexture(w, h, rgba)
end

function methods:loadSvgFile(path: string, width: number?, height: number?, options: { [string]: any }?): any
	return self:loadSvg(zune.fs.readFile(path, true), width, height, options)
end

-- Overwrites a sub-rectangle of an existing texture (RGBA8, tightly packed w*h*4 bytes).
-- Waits for the GPU queue to go idle first, so call it sparingly (the text engine batches its uploads).
function methods:updateTexture(tex: any, x: number, y: number, w: number, h: number, rgba: buffer)
	const L = self.L
	const size = w * h * 4
	assert(buffer.len(rgba) >= size, "updateTexture: rgba buffer too small")
	vk.check(L.vkQueueWaitIdle(self.queue), "vkQueueWaitIdle")
	const staging = self:_makeBuffer(size, C.BUFFER_TRANSFER_SRC, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	staging.mapped:write(0, rgba, 0, size)
	self:_oneTime(function(cb)
		self:_barrier(cb, tex.image.image, C.LAYOUT_SHADER_READ_ONLY, C.LAYOUT_TRANSFER_DST, C.ACCESS_SHADER_READ, C.ACCESS_TRANSFER_WRITE,
			C.STAGE_FRAGMENT_SHADER, C.STAGE_TRANSFER, C.ASPECT_COLOR)
		ffi.scope(function(a)
			const region = vk.new("VkBufferImageCopy", {
				aspectMask = C.ASPECT_COLOR, layerCount = 1, ox = x, oy = y, width = w, height = h, depth = 1,
			}, a)
			L.vkCmdCopyBufferToImage(cb, staging.buffer, tex.image.image, C.LAYOUT_TRANSFER_DST, 1, region)
		end)
		self:_barrier(cb, tex.image.image, C.LAYOUT_TRANSFER_DST, C.LAYOUT_SHADER_READ_ONLY, C.ACCESS_TRANSFER_WRITE, C.ACCESS_SHADER_READ,
			C.STAGE_TRANSFER, C.STAGE_FRAGMENT_SHADER, C.ASPECT_COLOR)
	end)
	self:_destroyBuffer(staging)
end

-- Descriptor set that samples this texture with nearest-neighbour filtering (created on first use).
function Texture:nearestSet(): any
	if not self.setNearest then
		self.setNearest = self.renderer:_makeSet(self.view, self.renderer.samplerNearest)
	end
	return self.setNearest
end

function Texture:destroy()
	const r = self.renderer
	if not r.textures[self] then
		return
	end
	r.textures[self] = nil
	const L = r.L
	L.vkDeviceWaitIdle(r.dev)
	ffi.scope(function(a)
		L.vkFreeDescriptorSets(r.dev, r.descPool, 1, vk.ptrArray({ self.set }, a))
		if self.setNearest then
			L.vkFreeDescriptorSets(r.dev, r.descPool, 1, vk.ptrArray({ self.setNearest }, a))
		end
	end)
	L.vkDestroyImageView(r.dev, self.view, nil)
	L.vkDestroyImage(r.dev, self.image.image, nil)
	L.vkFreeMemory(r.dev, self.image.memory, nil)
end

-- mesh: a buffer / string holding an .obj file (parsed with meshOptions), or the result of obj.parse / mesh.fromIndexed { vertices: buffer(pos+normal+uv f32, 32 bytes/vertex), vertexCount, center, radius },
-- or a raw parser result { vertices = {{ position = {x,y,z}, normal = {x,y,z}, uv = {u,v} }}, faces = {{ a = i, b = j, c = k }} } (meshOptions -> mesh.fromIndexed)
function methods:createModel(mesh: any, meshOptions: any?): any
	if type(mesh) == "buffer" or type(mesh) == "string" then
		mesh = require("../obj").parse(mesh)
	end
	if mesh.faces and not mesh.vertexCount then -- indexed {vertices, faces} from a parser
		mesh = require("./mesh").fromIndexed(mesh, meshOptions)
	end
	const size = mesh.vertexCount * MODEL_STRIDE
	const b = self:_makeBuffer(size, C.BUFFER_VERTEX, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	b.mapped:write(0, mesh.vertices, 0, size)
	const model = setmetatable({
		renderer = self, buf = b, vertexCount = mesh.vertexCount, center = mesh.center, radius = mesh.radius,
	}, Model)
	self.models[model] = true
	return model
end

function Model:destroy()
	const r = self.renderer
	if not r.models[self] then
		return
	end
	r.models[self] = nil
	r.L.vkDeviceWaitIdle(r.dev)
	r:_destroyBuffer(self.buf)
end

return {
	methods = methods,
}
