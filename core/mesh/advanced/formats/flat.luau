--!strict
-- mesh/formats/flat.luau - Versions 2.00 - 5.00: a fixed header followed by
-- vertices, skinning, faces, LOD offsets, bones, bone names, subsets and
-- (5.00) the FACS blob.

local Types = require("@core/mesh/types")
local Spec = require("../spec")
local meshUtils = require("@core/mesh/utils")
local Model = require("../model")
local IO = require("../binary/io")
local Structs = require("../binary/structs")
local Facs = require("../binary/facs")

type Model = Model.Model

local HEADER_SIZE, resolveLods = Model.HEADER_SIZE, Model.resolveLods
local need, buildNameTable = IO.need, IO.buildNameTable
local BONE_SIZE, SUBSET_SIZE, SKIN_SIZE = Structs.BONE_SIZE, Structs.SUBSET_SIZE, Structs.SKIN_SIZE
local readVertex, writeVertex = Structs.readVertex, Structs.writeVertex
local readSkin, writeSkin = Structs.readSkin, Structs.writeSkin
local readBone, writeBone = Structs.readBone, Structs.writeBone
local readSubset, writeSubset = Structs.readSubset, Structs.writeSubset
local decodeFacs, encodeFacs = Facs.decode, Facs.encode

local function decodeFlat(m: Model, str: string, headerOffset: number)
	local buf = buffer.fromstring(str)
	local size = buffer.len(buf)
	local version = m.version
	local p = headerOffset

	need(size, p, 2, "header")
	local sizeofHeader = buffer.readu16(buf, p)
	local minHeader = HEADER_SIZE[version]
	if sizeofHeader < minHeader then
		error(`Mesh.decompile: {version} header claims {sizeofHeader} bytes, expected at least {minHeader}`)
	end
	need(size, p, sizeofHeader, "header")

	local vertexSize = 40
	local faceSize = 12
	local numVerts, numFaces = 0, 0
	local sizeofLodOffset, numLodOffsets, numBones, boneNamesSize, numSubsets = 0, 0, 0, 0, 0
	local facsFormat, facsSize = 0, 0

	if version == "2.00" then
		vertexSize = buffer.readu8(buf, p + 2)
		faceSize = buffer.readu8(buf, p + 3)
		numVerts = buffer.readu32(buf, p + 4)
		numFaces = buffer.readu32(buf, p + 8)
	elseif version == "3.00" or version == "3.01" then
		vertexSize = buffer.readu8(buf, p + 2)
		faceSize = buffer.readu8(buf, p + 3)
		sizeofLodOffset = buffer.readu16(buf, p + 4)
		if sizeofLodOffset ~= 4 then
			error("Mesh.decompile: sizeof_LodOffset isn't 4")
		end
		numLodOffsets = buffer.readu16(buf, p + 6)
		numVerts = buffer.readu32(buf, p + 8)
		numFaces = buffer.readu32(buf, p + 12)
	else
		m.lodType = buffer.readu16(buf, p + 2)
		numVerts = buffer.readu32(buf, p + 4)
		numFaces = buffer.readu32(buf, p + 8)
		numLodOffsets = buffer.readu16(buf, p + 12)
		numBones = buffer.readu16(buf, p + 14)
		boneNamesSize = buffer.readu32(buf, p + 16)
		numSubsets = buffer.readu16(buf, p + 20)
		m.numHighQualityLODs = buffer.readu8(buf, p + 22)
		if version == "5.00" then
			facsFormat = buffer.readu32(buf, p + 24)
			facsSize = buffer.readu32(buf, p + 28)
		end
	end

	if vertexSize ~= 36 and vertexSize ~= 40 then
		error(`Mesh.decompile: unsupported sizeof_vertex {vertexSize} (expected 36 or 40)`)
	end
	if faceSize ~= meshUtils.FACE_SIZE then
		error(`Mesh.decompile: unsupported sizeof_face {faceSize} (expected 12)`)
	end
	m.vertexSize = vertexSize

	local o = p + sizeofHeader
	local skinBytes = if numBones > 0 then numVerts * SKIN_SIZE else 0
	need(
		size,
		o,
		numVerts * vertexSize
			+ skinBytes
			+ numFaces * faceSize
			+ numLodOffsets * sizeofLodOffset
			+ numBones * BONE_SIZE
			+ boneNamesSize
			+ numSubsets * SUBSET_SIZE
			+ facsSize,
		"mesh data"
	)

	local vertices: { Types.Vertex } = table.create(numVerts)
	for i = 1, numVerts do
		vertices[i] = readVertex(buf, o, vertexSize)
		o += vertexSize
	end

	if numBones > 0 then
		local skinning: { Spec.Skin } = table.create(numVerts)
		for i = 1, numVerts do
			skinning[i] = readSkin(buf, o)
			o += SKIN_SIZE
		end
		m.skinning = skinning
	end

	local faces: { Types.Face } = table.create(numFaces)
	for i = 1, numFaces do
		faces[i] = meshUtils.readFace(buf, o)
		o += faceSize
	end

	if numLodOffsets > 0 then
		local offsets: { number } = table.create(numLodOffsets)
		for i = 1, numLodOffsets do
			offsets[i] = buffer.readu32(buf, o)
			o += 4
		end
		m.lodOffsets = offsets
	end

	local bones: { Spec.Bone } = table.create(numBones)
	local namesStart = o + numBones * BONE_SIZE
	for i = 1, numBones do
		bones[i] = readBone(buf, o, namesStart, namesStart + boneNamesSize)
		o += BONE_SIZE
	end
	o += boneNamesSize

	local subsets: { Spec.Subset } = table.create(numSubsets)
	for i = 1, numSubsets do
		subsets[i] = readSubset(buf, o)
		o += SUBSET_SIZE
	end

	if version == "5.00" and facsFormat == 1 and facsSize > 0 then
		m.facs = decodeFacs(buf, o, facsSize)
	end

	m.vertices = vertices
	m.faces = faces
	m.bones = bones
	m.subsets = subsets
end

local function encodeFlat(m: Model): string
	local version = m.version
	local headerLine = `version {version}\n`
	local isV4 = HEADER_SIZE[version] >= 24
	local isV3 = version == "3.00" or version == "3.01"
	local headerSize = HEADER_SIZE[version]
	local vertexSize = if isV4 then 40 else m.vertexSize

	local vertices, faces = m.vertices, m.faces
	local numVerts, numFaces = #vertices, #faces
	local lodOffsets = resolveLods(m)
	local numLods = if isV3 or isV4 then #lodOffsets else 0

	local bones, subsets = m.bones, m.subsets
	local numBones, numSubsets = #bones, #subsets
	local names: { string } = {}
	for _, b in bones do
		table.insert(names, b.name)
	end
	local nameTable = buildNameTable(names)
	local nameText, nameOffsets = nameTable.text, nameTable.offsets

	local facsBuf: buffer? = if version == "5.00" and m.facs then encodeFacs(m.facs :: Spec.FacsData) else nil
	local facsSize = if facsBuf then buffer.len(facsBuf) else 0

	local skinBytes = if numBones > 0 then numVerts * SKIN_SIZE else 0
	local total = #headerLine
		+ headerSize
		+ numVerts * vertexSize
		+ skinBytes
		+ numFaces * meshUtils.FACE_SIZE
		+ numLods * 4
		+ numBones * BONE_SIZE
		+ #nameText
		+ numSubsets * SUBSET_SIZE
		+ facsSize

	local out = buffer.create(total)
	buffer.writestring(out, 0, headerLine)
	local p = #headerLine

	buffer.writeu16(out, p, headerSize)
	if version == "2.00" then
		buffer.writeu8(out, p + 2, vertexSize)
		buffer.writeu8(out, p + 3, meshUtils.FACE_SIZE)
		buffer.writeu32(out, p + 4, numVerts)
		buffer.writeu32(out, p + 8, numFaces)
	elseif isV3 then
		buffer.writeu8(out, p + 2, vertexSize)
		buffer.writeu8(out, p + 3, meshUtils.FACE_SIZE)
		buffer.writeu16(out, p + 4, 4)
		buffer.writeu16(out, p + 6, numLods)
		buffer.writeu32(out, p + 8, numVerts)
		buffer.writeu32(out, p + 12, numFaces)
	else
		buffer.writeu16(out, p + 2, m.lodType)
		buffer.writeu32(out, p + 4, numVerts)
		buffer.writeu32(out, p + 8, numFaces)
		buffer.writeu16(out, p + 12, numLods)
		buffer.writeu16(out, p + 14, numBones)
		buffer.writeu32(out, p + 16, #nameText)
		buffer.writeu16(out, p + 20, numSubsets)
		buffer.writeu8(out, p + 22, m.numHighQualityLODs or 1)
		buffer.writeu8(out, p + 23, 0)
		if version == "5.00" then
			buffer.writeu32(out, p + 24, if facsBuf then 1 else 0)
			buffer.writeu32(out, p + 28, facsSize)
		end
	end

	local o = p + headerSize
	for _, v in vertices do
		writeVertex(out, o, v, vertexSize)
		o += vertexSize
	end

	if numBones > 0 then
		for _, s in m.skinning :: { Spec.Skin } do
			writeSkin(out, o, s)
			o += SKIN_SIZE
		end
	end

	for _, f in faces do
		meshUtils.writeFace(out, o, f)
		o += meshUtils.FACE_SIZE
	end

	if numLods > 0 then
		for _, off in lodOffsets do
			buffer.writeu32(out, o, off)
			o += 4
		end
	end

	for i, b in bones do
		writeBone(out, o, b, nameOffsets[i])
		o += BONE_SIZE
	end
	buffer.writestring(out, o, nameText)
	o += #nameText

	for _, s in subsets do
		writeSubset(out, o, s)
		o += SUBSET_SIZE
	end

	if facsBuf then
		buffer.copy(out, o, facsBuf, 0, facsSize)
	end

	return buffer.tostring(out)
end

return {
	decode = decodeFlat,
	encode = encodeFlat,
}
