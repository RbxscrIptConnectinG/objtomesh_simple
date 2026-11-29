--!strict
--[[
	renderer/skeleton.luau - the bones of a skinned model and the Pose that moves them.

	const model = renderer:createModel(parsedMesh)      -- a mesh with bones (see mesh.luau)
	const pose = model:newPose()
	pose:setTransform("Bone.003", CFrame.Angles(0, 0, math.rad(30)))    -- turns that bone (and everything below it) by 30 degrees
	world:addModel(model, 1, CFrame.new(0, 0, 0), { pose = pose })      -- or renderer:drawModel(..., { pose = pose })

	A bone's transform works like Roblox's Bone.Transform: it is a CFrame relative to the bone's REST position in the space of its parent bone. CFrame.identity (the default)
	leaves the bone where the mesh has it (the bind pose), a rotation turns the bone around its own origin, and children follow their parent. The mesh stores the bones in
	model space (the space of the vertices); every transform below is expressed in the space of the parent bone, like Roblox does.

	Pose methods
	  pose:setTransform(bone, cframe)   bone: the bone's name or its number (1 = first bone of the mesh)
	  pose:getTransform(bone) -> CFrame
	  pose:reset()                      every bone back to the bind pose
	  pose:getBoneCFrame(bone) -> CFrame     where the bone is now, in model space (to attach something to it); an up to date result needs no update() call
	  pose:getBindCFrame(bone) -> CFrame     where the mesh has the bone (bind pose), in model space
	  pose:findBone(name) -> number?
	  pose:update() -> buffer           the palette (3 x 4 floats per bone) the renderer uploads; recalculated only after a change
	Pose fields: skeleton (bones: { name, parent, ... }, count, index[name]).
	At most SKIN_MAX_BONES (128) bones, see configs/renderer.luau.
]]

const CFrame = require("@core/cframe")
const SKIN_MAX_BONES = require("../configs/renderer").SKIN_MAX_BONES

-- A rigid transform as 12 numbers: the 3x3 rotation row by row with the translation after each row: { r00, r01, r02, x, r10, r11, r12, y, r20, r21, r22, z }
export type Affine = { number }

export type BoneInput = { name: string?, parent: number?, position: { number }, rotation: { number }? }

export type Bone = { name: string, parent: number? }

export type Skeleton = {
	bones: { Bone },
	count: number,
	index: { [string]: number },
	bind: { Affine }, -- bone -> model space in the bind pose
	inverse: { Affine }, -- model space -> bone, bind pose
	rest: { Affine }, -- bone relative to its parent bone (to the model for a root), bind pose
	order: { number }, -- bone numbers, parents before children
}

const IDENTITY: Affine = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 }

const function multiply(a: Affine, b: Affine): Affine
	return {
		a[1] * b[1] + a[2] * b[5] + a[3] * b[9], a[1] * b[2] + a[2] * b[6] + a[3] * b[10], a[1] * b[3] + a[2] * b[7] + a[3] * b[11], a[1] * b[4] + a[2] * b[8] + a[3] * b[12] + a[4],
		a[5] * b[1] + a[6] * b[5] + a[7] * b[9], a[5] * b[2] + a[6] * b[6] + a[7] * b[10], a[5] * b[3] + a[6] * b[7] + a[7] * b[11], a[5] * b[4] + a[6] * b[8] + a[7] * b[12] + a[8],
		a[9] * b[1] + a[10] * b[5] + a[11] * b[9], a[9] * b[2] + a[10] * b[6] + a[11] * b[10], a[9] * b[3] + a[10] * b[7] + a[11] * b[11], a[9] * b[4] + a[10] * b[8] + a[11] * b[12] + a[12],
	}
end

-- inverse of a rigid transform (rotation transposed, translation turned back)
const function invert(a: Affine): Affine
	return {
		a[1], a[5], a[9], -(a[1] * a[4] + a[5] * a[8] + a[9] * a[12]),
		a[2], a[6], a[10], -(a[2] * a[4] + a[6] * a[8] + a[10] * a[12]),
		a[3], a[7], a[11], -(a[3] * a[4] + a[7] * a[8] + a[11] * a[12]),
	}
end

const function fromCFrame(cf: CFrame.CFrame): Affine
	const x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf:GetComponents()
	return { r00 or 1, r01 or 0, r02 or 0, x or 0, r10 or 0, r11 or 1, r12 or 0, y or 0, r20 or 0, r21 or 0, r22 or 1, z or 0 }
end

const function toCFrame(a: Affine): CFrame.CFrame
	return CFrame.new(a[4], a[8], a[12], a[1], a[2], a[3], a[5], a[6], a[7], a[9], a[10], a[11])
end

const SkeletonModule = {}

--[[
	Builds the skeleton of a mesh. bones: list of { name, parent = number of the parent bone (1-based) or nil for a root, position = {x, y, z}, rotation = { r00 ... r22 } (3x3, row by row; default identity) },
	all in model space (bind pose). Errors on more than SKIN_MAX_BONES bones, a parent that does not exist or a loop in the hierarchy.
]]
function SkeletonModule.new(list: { BoneInput }): Skeleton
	const count = #list
	if count == 0 then
		error("skeleton: no bones", 2)
	end
	if count > SKIN_MAX_BONES then
		error(`skeleton: {count} bones, at most {SKIN_MAX_BONES} are supported (SKIN_MAX_BONES in configs/renderer.luau and shaders/skin.glsl)`, 2)
	end
	const bones: { Bone } = {}
	const index: { [string]: number } = {}
	const bind: { Affine } = {}
	for i, b in list do
		const name = b.name or `bone{i}`
		const parent = b.parent
		if parent ~= nil and (parent < 1 or parent > count or parent == i) then
			error(`skeleton: bone {i} ("{name}") has the parent {parent}, which does not exist`, 2)
		end
		bones[i] = { name = name, parent = parent }
		if index[name] == nil then
			index[name] = i
		end
		const p, r = b.position, b.rotation
		if r ~= nil and #r >= 9 then
			bind[i] = { r[1], r[2], r[3], p[1], r[4], r[5], r[6], p[2], r[7], r[8], r[9], p[3] }
		else
			bind[i] = { 1, 0, 0, p[1], 0, 1, 0, p[2], 0, 0, 1, p[3] }
		end
	end

	-- parents before children (the mesh may list them in any order)
	const order: { number } = {}
	const state: { number } = {} -- 0 = not seen, 1 = in progress, 2 = done
	const function visit(i: number)
		if state[i] == 2 then
			return
		end
		if state[i] == 1 then
			error(`skeleton: the bone hierarchy has a loop (at bone {i}, "{bones[i].name}")`, 0)
		end
		state[i] = 1
		const parent = bones[i].parent
		if parent ~= nil then
			visit(parent)
		end
		state[i] = 2
		table.insert(order, i)
	end
	for i = 1, count do
		visit(i)
	end

	const inverse: { Affine } = {}
	const rest: { Affine } = {}
	for i = 1, count do
		inverse[i] = invert(bind[i])
		const parent = bones[i].parent
		rest[i] = if parent ~= nil then multiply(inverse[parent], bind[i]) else bind[i]
	end
	return { bones = bones, count = count, index = index, bind = bind, inverse = inverse, rest = rest, order = order }
end

--------------------------------------------------------------------------
-- Pose
--------------------------------------------------------------------------

const PoseClass = {}
PoseClass.__index = PoseClass

export type PoseData = {
	skeleton: Skeleton,
	locals: { Affine }, -- the transform of every bone (identity = bind pose)
	final: { Affine }, -- bone -> model space as posed (valid when not dirty)
	palette: buffer, -- 12 f32 per bone: bone matrix = final * inverse bind, row by row
	dirty: boolean,
	uploadFrame: number, -- renderer bookkeeping (renderer/skin.luau): the frame this pose was last uploaded in and the offset of its entry
	uploadOffset: number,
	uploadRenderer: any,
}

export type Pose = typeof(setmetatable({} :: PoseData, PoseClass))

function SkeletonModule.newPose(skeleton: Skeleton): Pose
	const data: PoseData = {
		skeleton = skeleton,
		locals = {},
		final = {},
		palette = buffer.create(skeleton.count * 48),
		dirty = true,
		uploadFrame = -1,
		uploadOffset = 0,
		uploadRenderer = nil,
	}
	for i = 1, skeleton.count do
		data.locals[i] = IDENTITY
	end
	return setmetatable(data, PoseClass)
end

function SkeletonModule.isPose(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == PoseClass
end

const function resolve(self: Pose, bone: string | number): number
	if type(bone) == "string" then
		const i = self.skeleton.index[bone]
		if i == nil then
			error(`pose: this model has no bone named "{bone}"`, 3)
		end
		return i
	end
	if bone < 1 or bone > self.skeleton.count or bone ~= math.floor(bone) then
		error(`pose: bone {bone} does not exist (this model has {self.skeleton.count} bones, numbered from 1)`, 3)
	end
	return bone
end

function PoseClass.findBone(self: Pose, name: string): number?
	return self.skeleton.index[name]
end

function PoseClass.setTransform(self: Pose, bone: string | number, transform: CFrame.CFrame)
	self.locals[resolve(self, bone)] = fromCFrame(transform)
	self.dirty = true
end

function PoseClass.getTransform(self: Pose, bone: string | number): CFrame.CFrame
	return toCFrame(self.locals[resolve(self, bone)])
end

function PoseClass.reset(self: Pose)
	for i = 1, self.skeleton.count do
		self.locals[i] = IDENTITY
	end
	self.dirty = true
end

function PoseClass.getBindCFrame(self: Pose, bone: string | number): CFrame.CFrame
	return toCFrame(self.skeleton.bind[resolve(self, bone)])
end

-- Recalculates the palette after a change; returns it. final = final(parent) * rest * transform, palette = final * inverse bind.
function PoseClass.update(self: Pose): buffer
	if self.dirty then
		const sk = self.skeleton
		const final, locals, palette = self.final, self.locals, self.palette
		for _, i in sk.order do
			const mine = multiply(sk.rest[i], locals[i])
			const parent = sk.bones[i].parent
			const f = if parent ~= nil then multiply(final[parent], mine) else mine
			final[i] = f
			const m = multiply(f, sk.inverse[i])
			const o = (i - 1) * 48
			for k = 1, 12 do
				buffer.writef32(palette, o + (k - 1) * 4, m[k])
			end
		end
		self.dirty = false
	end
	return self.palette
end

function PoseClass.getBoneCFrame(self: Pose, bone: string | number): CFrame.CFrame
	const i = resolve(self, bone)
	self:update()
	return toCFrame(self.final[i])
end

return SkeletonModule
