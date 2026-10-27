--!strict
-- mesh/formats/chunked.luau - Versions 6.00 / 7.00: after the version line,
-- a sequence of chunks (8-byte NUL-padded name, u32 version, u32 size, data)
-- until EOF. COREMESH is plain in 6.00 and Draco-compressed in 7.00.

local Types = require("@applibs/mesh/types")
local Spec = require("../spec")
local meshUtils = require("@applibs/mesh/utils")
local Draco = require("@applibs/draco")
local Model = require("../model")
local IO = require("../binary/io")
local Structs = require("../binary/structs")
local Facs = require("../binary/facs")

type Model = Model.Model

local resolveLods, hasSkeleton = Model.resolveLods, Model.hasSkeleton
local need, buildNameTable = IO.need, IO.buildNameTable
local BONE_SIZE, SUBSET_SIZE, SKIN_SIZE = Structs.BONE_SIZE, Structs.SUBSET_SIZE, Structs.SKIN_SIZE
local readVertex, writeVertex = Structs.readVertex, Structs.writeVertex
local readSkin, writeSkin = Structs.readSkin, Structs.writeSkin
local readBone, writeBone = Structs.readBone, Structs.writeBone
local readSubset, writeSubset = Structs.readSubset, Structs.writeSubset
local decodeFacs, encodeFacs = Facs.decode, Facs.encode

local function cleanName(raw: string): string
	local z = string.find(raw, "\0", 1, true)
	return if z then string.sub(raw, 1, z - 1) else raw
end

local function chunkString(name: string, version: number, payload: buffer): string
	local header = buffer.create(16) -- zero-filled, so the name is NUL-padded to 8 bytes
	buffer.writestring(header, 0, name)
	buffer.writeu32(header, 8, version)
	buffer.writeu32(header, 12, buffer.len(payload))
	return buffer.tostring(header) .. buffer.tostring(payload)
end

-- COREMESH v1: u32 numVerts, FileMeshVertex[numVerts], u32 numFaces,
-- FileMeshFace[numFaces]. The vertex stride isn't stored, so work it out
-- from the chunk size (40 first, then 36).
local function decodeCoreV1(m: Model, buf: buffer, start: number, size: number)
	need(start + size, start, 4, "COREMESH vertex count")
	local numVerts = buffer.readu32(buf, start)

	local function fits(vertexSize: number): boolean
		local faceCountAt = start + 4 + numVerts * vertexSize
		if faceCountAt + 4 > start + size then
			return false
		end
		local numFaces = buffer.readu32(buf, faceCountAt)
		return 4 + numVerts * vertexSize + 4 + numFaces * meshUtils.FACE_SIZE == size
	end

	local vertexSize = 40
	if not fits(40) then
		if fits(36) then
			vertexSize = 36
		else
			error("Mesh.decompile: COREMESH v1 sizes don't match a 36- or 40-byte vertex layout")
		end
	end
	m.vertexSize = vertexSize

	local o = start + 4
	local vertices: { Types.Vertex } = table.create(numVerts)
	for i = 1, numVerts do
		vertices[i] = readVertex(buf, o, vertexSize)
		o += vertexSize
	end
	local numFaces = buffer.readu32(buf, o)
	o += 4
	local faces: { Types.Face } = table.create(numFaces)
	for i = 1, numFaces do
		faces[i] = meshUtils.readFace(buf, o)
		o += meshUtils.FACE_SIZE
	end
	m.vertices = vertices
	m.faces = faces
end

-- SKINNING v1: u32 numSkin, Skin[], u32 numBones, Bone[], u32 nameTableSize,
-- bytes, u32 numSubsets, Subset[]. (No sample file for this one - spec only.)
local function decodeSkinningChunk(buf: buffer, start: number, size: number): Spec.SkinningChunk
	local limit = start + size
	local o = start

	need(limit, o, 4, "SKINNING skin count")
	local numSkin = buffer.readu32(buf, o)
	o += 4
	need(limit, o, numSkin * SKIN_SIZE, "SKINNING skin data")
	local skinning: { Spec.Skin } = table.create(numSkin)
	for i = 1, numSkin do
		skinning[i] = readSkin(buf, o)
		o += SKIN_SIZE
	end

	need(limit, o, 4, "SKINNING bone count")
	local numBones = buffer.readu32(buf, o)
	o += 4
	local bonesStart = o
	need(limit, o, numBones * BONE_SIZE, "SKINNING bones")
	o += numBones * BONE_SIZE

	need(limit, o, 4, "SKINNING name table size")
	local nameSize = buffer.readu32(buf, o)
	o += 4
	need(limit, o, nameSize, "SKINNING name table")
	local namesStart = o
	o += nameSize

	local bones: { Spec.Bone } = table.create(numBones)
	for i = 1, numBones do
		bones[i] = readBone(buf, bonesStart + (i - 1) * BONE_SIZE, namesStart, namesStart + nameSize)
	end

	need(limit, o, 4, "SKINNING subset count")
	local numSubsets = buffer.readu32(buf, o)
	o += 4
	need(limit, o, numSubsets * SUBSET_SIZE, "SKINNING subsets")
	local subsets: { Spec.Subset } = table.create(numSubsets)
	for i = 1, numSubsets do
		subsets[i] = readSubset(buf, o)
		o += SUBSET_SIZE
	end

	if o ~= limit then
		error("Mesh.decompile: SKINNING chunk has unaccounted trailing bytes")
	end
	return { skinning = skinning, bones = bones, subsets = subsets }
end

local function encodeSkinningChunk(m: Model): buffer
	local skinning: { Spec.Skin } = m.skinning or {}
	local names: { string } = {}
	for _, b in m.bones do
		table.insert(names, b.name)
	end
	local nameTable = buildNameTable(names)
	local nameText, nameOffsets = nameTable.text, nameTable.offsets

	local numBones, numSubsets = #m.bones, #m.subsets
	local out = buffer.create(
		4 + #skinning * SKIN_SIZE + 4 + numBones * BONE_SIZE + 4 + #nameText + 4 + numSubsets * SUBSET_SIZE
	)
	local o = 0
	buffer.writeu32(out, o, #skinning)
	o += 4
	for _, s in skinning do
		writeSkin(out, o, s)
		o += SKIN_SIZE
	end
	buffer.writeu32(out, o, numBones)
	o += 4
	for i, b in m.bones do
		writeBone(out, o, b, nameOffsets[i])
		o += BONE_SIZE
	end
	buffer.writeu32(out, o, #nameText)
	o += 4
	buffer.writestring(out, o, nameText)
	o += #nameText
	buffer.writeu32(out, o, numSubsets)
	o += 4
	for _, s in m.subsets do
		writeSubset(out, o, s)
		o += SUBSET_SIZE
	end
	return out
end

local function setRawChunk(m: Model, chunk: Spec.RawChunk)
	for i, existing in m.chunks do
		if existing.name == chunk.name then
			m.chunks[i] = chunk
			return
		end
	end
	table.insert(m.chunks, chunk)
end

local function decodeChunked(m: Model, str: string, headerOffset: number)
	local buf = buffer.fromstring(str)
	local size = buffer.len(buf)
	local sawCore = false

	local offset = headerOffset
	while offset + 16 <= size do
		local name = cleanName(buffer.readstring(buf, offset, 8))
		local chunkVersion = buffer.readu32(buf, offset + 8)
		local chunkSize = buffer.readu32(buf, offset + 12)
		local dataStart = offset + 16
		if dataStart + chunkSize > size then
			error(`Mesh.decompile: chunk '{name}' claims {chunkSize} bytes but only {size - dataStart} remain`)
		end

		local function keepRaw()
			local copy = buffer.create(chunkSize)
			buffer.copy(copy, 0, buf, dataStart, chunkSize)
			setRawChunk(m, { name = name, version = chunkVersion, data = copy })
		end

		if name == "COREMESH" then
			sawCore = true
			if m.version == "6.00" then
				if chunkVersion ~= 1 then
					error(`Mesh.decompile: 6.00 COREMESH chunk version {chunkVersion} (expected 1)`)
				end
				decodeCoreV1(m, buf, dataStart, chunkSize)
			else
				if chunkVersion ~= 2 then
					error(`Mesh.decompile: 7.00 COREMESH chunk version {chunkVersion} (expected 2, Draco)`)
				end
				need(dataStart + chunkSize, dataStart, 4, "COREMESH Draco size")
				local dracoSize = buffer.readu32(buf, dataStart)
				if 4 + dracoSize > chunkSize then
					error("Mesh.decompile: dracoBitStreamSize exceeds the COREMESH chunk")
				end
				local dracoBytes = buffer.create(dracoSize)
				buffer.copy(dracoBytes, 0, buf, dataStart + 4, dracoSize)
				m.lazyCore = function()
					local vertices, faces = Draco.decodeMeshFull(dracoBytes)
					m.vertices = vertices
					m.faces = faces
				end
			end
			m.coreVersion = chunkVersion
		elseif name == "LODS" and chunkVersion == 1 and chunkSize >= 7 then
			m.lodType = buffer.readu16(buf, dataStart)
			m.numHighQualityLODs = buffer.readu8(buf, dataStart + 2)
			local count = buffer.readu32(buf, dataStart + 3)
			if 7 + count * 4 > chunkSize then
				error("Mesh.decompile: LODS chunk offsets exceed the chunk size")
			end
			local offsets: { number } = table.create(count)
			for i = 1, count do
				offsets[i] = buffer.readu32(buf, dataStart + 7 + (i - 1) * 4)
			end
			if count > 0 then
				m.lodOffsets = offsets
			end
		elseif name == "SKINNING" and chunkVersion == 1 then
			local ok, result = pcall(decodeSkinningChunk, buf, dataStart, chunkSize)
			if ok then
				local parsed = result :: Spec.SkinningChunk
				m.skinning = parsed.skinning
				m.bones = parsed.bones
				m.subsets = parsed.subsets
			else
				keepRaw() -- layout not as expected: preserve the bytes untouched
			end
		elseif name == "FACS" and chunkVersion == 1 and chunkSize >= 4 then
			local facsSize = buffer.readu32(buf, dataStart)
			local ok, result = pcall(decodeFacs, buf, dataStart + 4, facsSize)
			if ok and 4 + facsSize == chunkSize then
				m.facs = result :: Spec.FacsData
			else
				keepRaw()
			end
		else
			keepRaw()
		end

		offset = dataStart + chunkSize
	end

	if not sawCore then
		error("Mesh.decompile: no COREMESH chunk found in file")
	end
end

-- Names of the chunks build() writes from the model (as opposed to raw ones).
local function generatedChunks(m: Model): { [string]: boolean }
	return {
		COREMESH = true,
		LODS = true,
		SKINNING = hasSkeleton(m),
		FACS = m.facs ~= nil,
	}
end

local function encodeChunked(m: Model): string
	local parts: { string } = { `version {m.version}\n` }

	-- COREMESH
	if m.version == "6.00" then
		local numVerts, numFaces = #m.vertices, #m.faces
		local vertexSize = m.vertexSize
		local payload = buffer.create(4 + numVerts * vertexSize + 4 + numFaces * meshUtils.FACE_SIZE)
		local o = 0
		buffer.writeu32(payload, o, numVerts)
		o += 4
		for _, v in m.vertices do
			writeVertex(payload, o, v, vertexSize)
			o += vertexSize
		end
		buffer.writeu32(payload, o, numFaces)
		o += 4
		for _, f in m.faces do
			meshUtils.writeFace(payload, o, f)
			o += meshUtils.FACE_SIZE
		end
		table.insert(parts, chunkString("COREMESH", 1, payload))
	else
		local dracoBytes = Draco.encodeMeshFull(m.vertices, m.faces, m.draco)
		local dracoSize = buffer.len(dracoBytes)
		local payload = buffer.create(4 + dracoSize)
		buffer.writeu32(payload, 0, dracoSize)
		buffer.copy(payload, 4, dracoBytes, 0, dracoSize)
		table.insert(parts, chunkString("COREMESH", 2, payload))
	end

	-- LODS (real Roblox files always carry one - Studio rejects 7.00 without it)
	local lodOffsets = resolveLods(m)
	local lods = buffer.create(2 + 1 + 4 + #lodOffsets * 4)
	buffer.writeu16(lods, 0, m.lodType)
	buffer.writeu8(lods, 2, m.numHighQualityLODs or 1)
	buffer.writeu32(lods, 3, #lodOffsets)
	for i, off in lodOffsets do
		buffer.writeu32(lods, 7 + (i - 1) * 4, off)
	end
	table.insert(parts, chunkString("LODS", 1, lods))

	if hasSkeleton(m) then
		table.insert(parts, chunkString("SKINNING", 1, encodeSkinningChunk(m)))
	end

	if m.facs then
		local facs = encodeFacs(m.facs)
		local payload = buffer.create(4 + buffer.len(facs))
		buffer.writeu32(payload, 0, buffer.len(facs))
		buffer.copy(payload, 4, facs, 0, buffer.len(facs))
		table.insert(parts, chunkString("FACS", 1, payload))
	end

	-- Unmodeled chunks (HSRAVIS, ...) and any modeled chunk that failed to
	-- parse on decompile are written back untouched - unless build() just
	-- generated that chunk itself (then the raw copy would be a duplicate).
	local generated = generatedChunks(m)
	for _, raw in m.chunks do
		if not generated[raw.name] then
			table.insert(parts, chunkString(raw.name, raw.version, raw.data))
		end
	end

	return table.concat(parts)
end

return {
	decode = decodeChunked,
	encode = encodeChunked,
	generatedChunks = generatedChunks,
	setRawChunk = setRawChunk,
}
