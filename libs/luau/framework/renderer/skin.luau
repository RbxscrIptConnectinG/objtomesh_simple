--[[
	renderer/skin.luau - the bone palette of skinned models and the detail (LOD, pose) of a model draw.

	A skinned draw (drawModel(..., { pose = pose })) needs the 3x4 matrix of every bone of its pose in the GPU: they are written into a uniform buffer entry of the frame
	(descriptor set 7 of the model pipelines, set 0 of the shadow pipeline, bound with a dynamic offset; shaders/skin.glsl reads them). A pose is uploaded ONCE per frame
	however many passes draw it (colour, shadow map, ambient occlusion depth, highlight mask): the entry is remembered on the pose. Draws without a pose bind the first entry
	of the frame, which is never read.
	At most SKIN_DRAWS - 1 poses per frame (configs/renderer.luau); more are drawn in the bind pose, with a warning.

]]

const vk = require("./vk")
const ffi = zune.ffi
const C = vk.C

const rendererConfig = require("../configs/renderer")
const FRAMES = rendererConfig.FRAMES
const SKIN_DRAWS = rendererConfig.SKIN_DRAWS
const SKIN_STRIDE = rendererConfig.SKIN_ENTRY_STRIDE
const SKIN_BLOCK = rendererConfig.SKIN_BLOCK_SIZE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

-- Descriptor set layout (one dynamic uniform buffer, vertex stage), the set, and the buffer. Before _createPipelines.
function methods:_createSkinObjects()
	ffi.scope(function(a)
		const binding = vk.new("VkDescriptorSetLayoutBinding", {
			binding = 0,
			descriptorType = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC,
			descriptorCount = 1,
			stageFlags = C.SHADER_VERTEX,
		}, a)
		self.skinDsl = self:_create(
			"vkCreateDescriptorSetLayout",
			vk.new("VkDescriptorSetLayoutCreateInfo", {
				sType = C.ST_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
				bindingCount = 1,
				pBindings = binding,
			}, a)
		)
		const size =
			vk.new("VkDescriptorPoolSize", { type = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC, descriptorCount = 1 }, a)
		self.skinPool = self:_create(
			"vkCreateDescriptorPool",
			vk.new("VkDescriptorPoolCreateInfo", {
				sType = C.ST_DESCRIPTOR_POOL_CREATE_INFO,
				maxSets = 1,
				poolSizeCount = 1,
				pPoolSizes = size,
			}, a)
		)
		vk.check(
			self.L.vkAllocateDescriptorSets(
				self.dev,
				vk.new("VkDescriptorSetAllocateInfo", {
					sType = C.ST_DESCRIPTOR_SET_ALLOCATE_INFO,
					descriptorPool = self.skinPool,
					descriptorSetCount = 1,
					pSetLayouts = vk.ptrArray({ self.skinDsl }, a),
				}, a),
				self.out
			),
			"vkAllocateDescriptorSets (skin)"
		)
		self.skinSet = self.out:readptr(0)
	end)
	-- one region of SKIN_DRAWS entries per frame in flight (the CPU writes the entries of the frame it records while the GPU reads the others)
	self.skinUbo =
		self:_makeBuffer(FRAMES * SKIN_DRAWS * SKIN_STRIDE, C.BUFFER_UNIFORM, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	ffi.scope(function(a)
		const bufInfo =
			vk.new("VkDescriptorBufferInfo", { buffer = self.skinUbo.buffer, offset = 0, range = SKIN_BLOCK }, a)
		self.L.vkUpdateDescriptorSets(
			self.dev,
			1,
			vk.new("VkWriteDescriptorSet", {
				sType = C.ST_WRITE_DESCRIPTOR_SET,
				dstSet = self.skinSet,
				dstBinding = 0,
				descriptorCount = 1,
				descriptorType = C.DESCRIPTOR_UNIFORM_BUFFER_DYNAMIC,
				pBufferInfo = bufInfo,
			}, a),
			0,
			nil
		)
	end)
	self.skinSetArr = ffi.alloc(8, 8) -- the set, as the array vkCmdBindDescriptorSets wants
	self.skinSetArr:writeptr(0, self.skinSet)
	self.skinOffArr = ffi.alloc(8, 8) -- its dynamic offset
	self.skinCount = 0
end

function methods:_destroySkin()
	const L, dev = self.L, self.dev
	L.vkDestroyDescriptorPool(dev, self.skinPool, nil)
	L.vkDestroyDescriptorSetLayout(dev, self.skinDsl, nil)
	self:_destroyBuffer(self.skinUbo)
end

-- Dynamic offset of the entry of the current frame that is never read (draws without a pose).
function methods:_skinNullOffset(): number
	return (self.frame - 1) * SKIN_DRAWS * SKIN_STRIDE
end

-- Writes the palette of `pose` into this frame's region (once per frame per pose) and returns the dynamic offset of its entry; nil when this frame's entries are used up.
function methods:_skinEntry(pose: any): number?
	if pose.uploadRenderer == self and pose.uploadFrame == self.shadowFrame then
		return pose.uploadOffset
	end
	if self.skinCount >= SKIN_DRAWS - 1 then
		if not self.skinWarned then
			self.skinWarned = true
			warn(
				`vkui: more than {SKIN_DRAWS - 1} posed models in one frame - the rest is drawn in the bind pose (SKIN_DRAWS in configs/renderer.luau)`
			)
		end
		return nil
	end
	self.skinCount += 1
	const palette: buffer = pose:update()
	const offset = ((self.frame - 1) * SKIN_DRAWS + self.skinCount) * SKIN_STRIDE
	self.skinUbo.mapped:write(offset, palette, 0, buffer.len(palette))
	pose.uploadRenderer, pose.uploadFrame, pose.uploadOffset = self, self.shadowFrame, offset
	return offset
end

--[[
	What one draw of a model shows: the vertex range of the LOD (lod: 0 = the best, clamped to the model's last LOD; nil = 0) and the dynamic offset of its pose's palette
	(nil without a pose, or when the poses of the frame are used up). Returns first vertex, vertex count, palette offset.
]]
function methods:_detail(model: any, lod: number?, pose: any?): (number?, number?, number?)
	local first: number = 0
	local count: number = model.vertexCount
	const ranges = model.lods
	if ranges ~= nil then
		const r = ranges[math.clamp(math.floor(lod or 0), 0, #ranges - 1) + 1]
		first, count = r.first, r.count
	end
	local offset: number? = nil
	if pose ~= nil then
		if model.skeleton == nil or pose.skeleton ~= model.skeleton then
			error("renderer: the pose belongs to another model (use model:newPose())", 3)
		end
		offset = self:_skinEntry(pose)
	end
	return first, count, offset
end

return {
	methods = methods,
}
