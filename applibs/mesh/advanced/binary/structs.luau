--!strict
-- mesh/binary/structs.luau - FileMesh's fixed-size binary structs: vertex,
-- skinning entry, bone and subset.

local Types = require("@applibs/mesh/types")
local Spec = require("../spec")
local IO = require("./io")

local toI8, toU8, readCString = IO.toI8, IO.toU8, IO.readCString

local BONE_SIZE = 60
local SUBSET_SIZE = 72
local SKIN_SIZE = 8

local DEFAULT_TANGENT: Types.Tangent = { x = 127, y = 0, z = 0, s = 127 }

local function readVertex(buf: buffer, o: number, size: number): Types.Vertex
	local v: Types.Vertex = {
		position = {
			x = buffer.readf32(buf, o),
			y = buffer.readf32(buf, o + 4),
			z = buffer.readf32(buf, o + 8),
		},
		normal = {
			x = buffer.readf32(buf, o + 12),
			y = buffer.readf32(buf, o + 16),
			z = buffer.readf32(buf, o + 20),
		},
		uv = {
			u = buffer.readf32(buf, o + 24),
			v = 1 - buffer.readf32(buf, o + 28), -- stored flipped, like everywhere else in this library
			w = 0,
		},

		tangent = {
			x = buffer.readi8(buf, o + 32),
			y = buffer.readi8(buf, o + 33),
			z = buffer.readi8(buf, o + 34),
			s = buffer.readi8(buf, o + 35),
		},
	}
	if size >= 40 then
		v.color = {
			r = buffer.readu8(buf, o + 36),
			g = buffer.readu8(buf, o + 37),
			b = buffer.readu8(buf, o + 38),
			a = buffer.readu8(buf, o + 39),
		}
	end
	return v
end

local function writeVertex(out: buffer, o: number, v: Types.Vertex, size: number)
	buffer.writef32(out, o, v.position.x)
	buffer.writef32(out, o + 4, v.position.y)
	buffer.writef32(out, o + 8, v.position.z)
	buffer.writef32(out, o + 12, v.normal.x)
	buffer.writef32(out, o + 16, v.normal.y)
	buffer.writef32(out, o + 20, v.normal.z)
	buffer.writef32(out, o + 24, v.uv.u)
	buffer.writef32(out, o + 28, 1 - v.uv.v)
	local t = v.tangent or DEFAULT_TANGENT
	buffer.writei8(out, o + 32, toI8(t.x))
	buffer.writei8(out, o + 33, toI8(t.y))
	buffer.writei8(out, o + 34, toI8(t.z))
	buffer.writei8(out, o + 35, toI8(t.s))
	if size >= 40 then
		local c = v.color
		buffer.writeu8(out, o + 36, if c then toU8(c.r) else 255)
		buffer.writeu8(out, o + 37, if c then toU8(c.g) else 255)
		buffer.writeu8(out, o + 38, if c then toU8(c.b) else 255)
		buffer.writeu8(out, o + 39, if c then toU8(c.a) else 255)
	end
end

local function readSkin(buf: buffer, o: number): Spec.Skin
	return {
		subsetIndices = {
			buffer.readu8(buf, o),
			buffer.readu8(buf, o + 1),
			buffer.readu8(buf, o + 2),
			buffer.readu8(buf, o + 3),
		},
		boneWeights = {
			buffer.readu8(buf, o + 4),
			buffer.readu8(buf, o + 5),
			buffer.readu8(buf, o + 6),
			buffer.readu8(buf, o + 7),
		},
	}
end

local function writeSkin(out: buffer, o: number, s: Spec.Skin)
	for i = 1, 4 do
		buffer.writeu8(out, o + i - 1, toU8(s.subsetIndices[i] or 0))
		buffer.writeu8(out, o + 3 + i, toU8(s.boneWeights[i] or 0))
	end
end

-- FileMeshBone (60 bytes): u32 nameIndex, u16 parent, u16 lodParent, f32
-- culling, f32 rotation[9], f32 position[3]. nameIndex is a byte offset into
-- the name table located at [namesStart, namesEnd).
local function readBone(buf: buffer, o: number, namesStart: number, namesEnd: number): Spec.Bone
	local nameIndex = buffer.readu32(buf, o)
	local rotation: { number } = table.create(9)
	for i = 0, 8 do
		rotation[i + 1] = buffer.readf32(buf, o + 12 + i * 4)
	end
	return {
		name = readCString(buf, namesStart + nameIndex, namesEnd),
		parentIndex = buffer.readu16(buf, o + 4),
		lodParentIndex = buffer.readu16(buf, o + 6),
		culling = buffer.readf32(buf, o + 8),
		rotation = rotation,
		position = {
			buffer.readf32(buf, o + 48),
			buffer.readf32(buf, o + 52),
			buffer.readf32(buf, o + 56),
		},
	}
end

local function writeBone(out: buffer, o: number, b: Spec.Bone, nameIndex: number)
	buffer.writeu32(out, o, nameIndex)
	buffer.writeu16(out, o + 4, b.parentIndex)
	buffer.writeu16(out, o + 6, b.lodParentIndex)
	buffer.writef32(out, o + 8, b.culling)
	for i = 0, 8 do
		buffer.writef32(out, o + 12 + i * 4, b.rotation[i + 1] or 0)
	end
	for i = 0, 2 do
		buffer.writef32(out, o + 48 + i * 4, b.position[i + 1] or 0)
	end
end

-- FileMeshSubset (72 bytes): 5 x u32, u16 boneIndices[26] (0xFFFF = unused).
local function readSubset(buf: buffer, o: number): Spec.Subset
	local count = math.min(buffer.readu32(buf, o + 16), Spec.MAX_SUBSET_BONES)
	local boneIndices: { number } = table.create(count)
	for i = 0, count - 1 do
		boneIndices[i + 1] = buffer.readu16(buf, o + 20 + i * 2)
	end
	return {
		facesBegin = buffer.readu32(buf, o),
		facesLength = buffer.readu32(buf, o + 4),
		vertsBegin = buffer.readu32(buf, o + 8),
		vertsLength = buffer.readu32(buf, o + 12),
		boneIndices = boneIndices,
	}
end

local function writeSubset(out: buffer, o: number, s: Spec.Subset)
	local count = #s.boneIndices
	if count > Spec.MAX_SUBSET_BONES then
		error(`Mesh.build: a subset has {count} boneIndices (max {Spec.MAX_SUBSET_BONES})`)
	end
	buffer.writeu32(out, o, s.facesBegin)
	buffer.writeu32(out, o + 4, s.facesLength)
	buffer.writeu32(out, o + 8, s.vertsBegin)
	buffer.writeu32(out, o + 12, s.vertsLength)
	buffer.writeu32(out, o + 16, count)
	for i = 0, Spec.MAX_SUBSET_BONES - 1 do
		buffer.writeu16(out, o + 20 + i * 2, s.boneIndices[i + 1] or 0xFFFF)
	end
end

return {
	BONE_SIZE = BONE_SIZE,
	SUBSET_SIZE = SUBSET_SIZE,
	SKIN_SIZE = SKIN_SIZE,
	readVertex = readVertex,
	writeVertex = writeVertex,
	readSkin = readSkin,
	writeSkin = writeSkin,
	readBone = readBone,
	writeBone = writeBone,
	readSubset = readSubset,
	writeSubset = writeSubset,
}
