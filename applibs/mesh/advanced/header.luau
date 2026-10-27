--!strict
-- mesh/header.luau - Derives the header record of a Model's version (counts
-- and sizes are computed from the data, never stored).

local Spec = require("./spec")
local meshUtils = require("@applibs/mesh/utils")
local Model = require("./model")
local IO = require("./binary/io")
local Facs = require("./binary/facs")

type Model = Model.Model

local TEXT, FLAT, CHUNKED, HEADER_SIZE = Model.TEXT, Model.FLAT, Model.CHUNKED, Model.HEADER_SIZE
local resolveLods = Model.resolveLods
local buildNameTable = IO.buildNameTable
local encodeFacs = Facs.encode

local function deriveHeader(m: Model): Spec.Header
	local v = m.version
	if TEXT[v] then
		return { version = v :: any, numFaces = #m.faces }
	elseif CHUNKED[v] then
		return { version = v :: any }
	end

	local numVerts, numFaces = #m.vertices, #m.faces
	local vertexSize = if FLAT[v] and HEADER_SIZE[v] >= 24 then 40 else m.vertexSize

	if v == "2.00" then
		return {
			version = "2.00",
			sizeofHeader = 12,
			sizeofVertex = vertexSize,
			sizeofFace = meshUtils.FACE_SIZE,
			numVerts = numVerts,
			numFaces = numFaces,
		}
	elseif v == "3.00" or v == "3.01" then
		return {
			version = v :: any,
			sizeofHeader = 16,
			sizeofVertex = vertexSize,
			sizeofFace = meshUtils.FACE_SIZE,
			sizeofLodOffset = 4,
			numLodOffsets = #resolveLods(m),
			numVerts = numVerts,
			numFaces = numFaces,
		}
	end

	local names: { string } = {}
	for _, b in m.bones do
		table.insert(names, b.name)
	end
	local nameBytes = #buildNameTable(names).text

	if v == "5.00" then
		local facs = m.facs
		return {
			version = "5.00",
			sizeofHeader = 32,
			lodType = m.lodType,
			numVerts = numVerts,
			numFaces = numFaces,
			numLodOffsets = #resolveLods(m),
			numBones = #m.bones,
			sizeofBoneNames = nameBytes,
			numSubsets = #m.subsets,
			numHighQualityLODs = m.numHighQualityLODs or 1,
			facsDataFormat = if facs then 1 else 0,
			facsDataSize = if facs then buffer.len(encodeFacs(facs)) else 0,
		}
	end

	return {
		version = v :: any,
		sizeofHeader = 24,
		lodType = m.lodType,
		numVerts = numVerts,
		numFaces = numFaces,
		numLodOffsets = #resolveLods(m),
		numBones = #m.bones,
		sizeofBoneNames = nameBytes,
		numSubsets = #m.subsets,
		numHighQualityLODs = m.numHighQualityLODs or 1,
	}
end

return deriveHeader
