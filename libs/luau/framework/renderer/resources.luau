--[[
	renderer/resources.luau - Textures (create / load / update / destroy) and models.
]]

const vk = require("./vk")
const ffi = zune.ffi
const imageLib = require("../image")
const skeletonLib = require("./skeleton")
const C = vk.C

const MODEL_STRIDE = require("../configs/renderer").MODEL_STRIDE
const SOURCE_STRIDE = 32 -- bytes per vertex of the mesh tables the parsers produce: position, normal, uv (the model buffer adds the bone numbers and weights)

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

-- The texture of a pixel buffer in `format` (bytesPerPixel each, top row first); createTexture / createHdrTexture.
function methods:_uploadTexture(width: number, height: number, data: buffer, format: number, bytesPerPixel: number, what: string): any
	const size = width * height * bytesPerPixel
	assert(buffer.len(data) >= size, what .. ": pixel buffer too small")
	const L = self.L
	const staging = self:_makeBuffer(size, C.BUFFER_TRANSFER_SRC, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	staging.mapped:write(0, data, 0, size)

	const img = self:_makeImage(width, height, format, C.IMAGE_TRANSFER_DST + C.IMAGE_SAMPLED, C.MEM_DEVICE_LOCAL)
	const view = self:_makeView(img.image, format, C.ASPECT_COLOR)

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

-- rgba: buffer of width*height*4 bytes (non-premultiplied RGBA8).
function methods:createTexture(width: number, height: number, rgba: buffer): any
	return self:_uploadTexture(width, height, rgba, C.FORMAT_R8G8B8A8_UNORM, 4, "createTexture")
end

-- A high dynamic range texture: half = buffer of width*height*8 bytes, four 16-bit floats (IEEE half: r, g, b, a) per pixel, linear values that may be above 1.
-- It samples with filtering like any texture (scene/skybox.luau uses it); updateTexture is for RGBA8 textures only.
function methods:createHdrTexture(width: number, height: number, half: buffer): any
	return self:_uploadTexture(width, height, half, C.FORMAT_R16G16B16A16_SFLOAT, 8, "createHdrTexture")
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

-- mesh: a buffer / string holding an .obj file (parsed with meshOptions), or the result of obj.parse / mesh.fromIndexed { vertices: buffer(pos+normal+uv f32, 32 bytes/vertex), vertexCount, center, radius,
--   lods = { { first, count } }? (vertex ranges of the levels of detail, best first), skin = buffer? (8 bytes per vertex: 4 bone numbers, 4 weights), bones = { { name, parent, position, rotation } }? (see skeleton.luau) },
-- or a raw parser result { vertices = {{ position = {x,y,z}, normal = {x,y,z}, uv = {u,v} }}, faces = {{ a = i, b = j, c = k }}, lodOffsets, bones, subsets, skinning } (meshOptions -> mesh.fromIndexed)
-- The model has: vertexCount (all LODs together), lods (the vertex ranges), lodCount, skeleton (nil without bones) and model:newPose().
function methods:createModel(mesh: any, meshOptions: any?): any
	if type(mesh) == "buffer" or type(mesh) == "string" then
		mesh = require("../obj").parse(mesh)
	end
	if mesh.faces and not mesh.vertexCount then -- indexed {vertices, faces} from a parser
		mesh = require("./mesh").fromIndexed(mesh, meshOptions)
	end
	const count: number = mesh.vertexCount
	const size = count * MODEL_STRIDE
	-- the vertex buffer: the 32 bytes of the mesh, then 8 bytes of bone numbers and weights (zero for a model without bones)
	const data = buffer.create(size)
	const source: buffer = mesh.vertices
	const skin: buffer? = mesh.skin
	const uv2: buffer? = mesh.uv2 -- lightmap uv (2 x f32 per vertex), see createLightmappedModel
	for i = 0, count - 1 do
		buffer.copy(data, i * MODEL_STRIDE, source, i * SOURCE_STRIDE, SOURCE_STRIDE)
		if skin ~= nil then
			buffer.copy(data, i * MODEL_STRIDE + SOURCE_STRIDE, skin, i * 8, 8)
		end
		if uv2 ~= nil then
			buffer.copy(data, i * MODEL_STRIDE + SOURCE_STRIDE + 8, uv2, i * 8, 8)
		end
	end
	local skeleton: any = mesh.skeleton -- (a skeleton that exists already: createLightmappedModel shares it)
	if skeleton == nil and mesh.bones ~= nil then
		skeleton = skeletonLib.new(mesh.bones)
	end
	const lods = mesh.lods or { { first = 0, count = count } }
	for _, r in lods do
		if r.first < 0 or r.count < 0 or r.first + r.count > count then
			error("createModel: a LOD range reaches outside the vertices of the mesh", 2)
		end
	end
	const b = self:_makeBuffer(size, C.BUFFER_VERTEX, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	b.mapped:write(0, data, 0, size)
	const model = setmetatable({
		renderer = self, buf = b, vertexCount = count, center = mesh.center, radius = mesh.radius,
		cpu = source, -- the vertices as the mesh had them (32 bytes each: position, normal, uv): scene/raycast.luau reads them
		cpuSkin = skin, -- (for createLightmappedModel)
		lods = lods, lodCount = #lods, skeleton = skeleton,
	}, Model)
	self.models[model] = true
	return model
end

--[[
	A copy of `model` whose vertices also carry a second uv set for a lightmap (scene/lightmap.luau makes it for the static models of a baked scene). uv2: buffer of
	model.vertexCount * 8 bytes (u, v as f32 per vertex, 0..1 over the atlas). The copy has its own vertex buffer (48 bytes per vertex, like every model), the same LODs and skeleton.
	Draw it with a `shadow` argument that has `lightmap` (see shadows.luau); drawn without, it looks like the original.
]]
function methods:createLightmappedModel(model: any, uv2: buffer): any
	if model.cpu == nil then
		error("createLightmappedModel: the model has no CPU copy of its vertices", 2)
	end
	if buffer.len(uv2) < model.vertexCount * 8 then
		error("createLightmappedModel: uv2 needs 8 bytes per vertex", 2)
	end
	return self:createModel({
		vertexCount = model.vertexCount, vertices = model.cpu, skin = model.cpuSkin, uv2 = uv2, skeleton = model.skeleton,
		center = model.center, radius = model.radius, lods = model.lods,
	})
end

-- A new Pose (every bone in its bind pose) for a model with bones, see skeleton.luau.
function Model:newPose(): any
	if self.skeleton == nil then
		error("model:newPose(): this model has no bones (its mesh has no skinning data)", 2)
	end
	return skeletonLib.newPose(self.skeleton)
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
