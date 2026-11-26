--!strict
-- mesh/model.luau - The in-memory representation every codec reads and
-- writes (Model), the per-version capability tables, and a few helpers that
-- work on a Model.

local Types = require("@core/mesh/types")
local dracoTypes = require("@core/draco/types")
local Spec = require("./spec")
local meshUtils = require("@core/mesh/utils")

export type Version = Spec.Version

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

export type Model = {
	version: Version,
	vertices: { Types.Vertex },
	faces: { Types.Face },
	lodOffsets: { number }?,
	lodType: number,
	numHighQualityLODs: number?,
	sizeofLodOffset: number?,
	vertexSize: number,
	skinning: { Spec.Skin }?,
	bones: { Spec.Bone },
	subsets: { Spec.Subset },
	facs: Spec.FacsData?,
	chunks: { Spec.RawChunk },
	draco: dracoTypes.EncodeOptions?,
	coreVersion: number,
	-- 7.00: pending Draco decode; fills m.vertices / m.faces when called.
	lazyCore: (() -> ())?,
}

export type MeshImpl = {
	version: Version,
	buffer: buffer?,
	_m: Model,
}

-- ---------------------------------------------------------------------------
-- Version tables
-- ---------------------------------------------------------------------------

local VALID: { [string]: boolean } = {}
for _, v in Spec.VERSIONS do
	VALID[v] = true
end

local TEXT: { [string]: boolean } = { ["1.00"] = true, ["1.01"] = true }
local FLAT: { [string]: boolean } = {
	["2.00"] = true,
	["3.00"] = true,
	["3.01"] = true,
	["4.00"] = true,
	["4.01"] = true,
	["5.00"] = true,
}
local CHUNKED: { [string]: boolean } = { ["6.00"] = true, ["7.00"] = true }

-- Chunks the class decodes into typed tables (everything else stays raw bytes).
local MODELED_CHUNKS: { [string]: boolean } = { COREMESH = true, LODS = true, SKINNING = true, FACS = true }

local HEADER_SIZE: { [string]: number } = {
	["2.00"] = 12,
	["3.00"] = 16,
	["3.01"] = 16,
	["4.00"] = 24,
	["4.01"] = 24,
	["5.00"] = 32,
}

local function supportsLods(v: string): boolean
	return not (TEXT[v] or v == "2.00")
end

local function supportsSkeleton(v: string): boolean
	return not (TEXT[v] or v == "2.00" or v == "3.00" or v == "3.01")
end

local function supportsFacs(v: string): boolean
	return v == "5.00" or CHUNKED[v] == true
end

local function newModel(version: Version): Model
	return {
		version = version,
		vertices = {},
		faces = {},
		lodOffsets = nil,
		lodType = 0,
		numHighQualityLODs = nil,
		sizeofLodOffset = 4,
		vertexSize = 40,
		skinning = nil,
		bones = {},
		subsets = {},
		facs = nil,
		chunks = {},
		draco = nil,
		coreVersion = if version == "7.00" then 2 else 1,
		lazyCore = nil,
	}
end

-- 7.00 decodes its Draco stream on first use.
local function ensureCore(m: Model)
	local load = m.lazyCore
	if load then
		m.lazyCore = nil -- clear first so a failing decode isn't retried in a loop
		load()
	end
end

-- Resolved LOD boundaries (validated), or the default {0, #faces}.
local function resolveLods(m: Model): { number }
	return meshUtils.resolveLodOffsets({ vertices = m.vertices, faces = m.faces, lodOffsets = m.lodOffsets })
end

local function hasSkeleton(m: Model): boolean
	return #m.bones > 0 or #m.subsets > 0 or m.skinning ~= nil
end

return {
	VALID = VALID,
	TEXT = TEXT,
	FLAT = FLAT,
	CHUNKED = CHUNKED,
	MODELED_CHUNKS = MODELED_CHUNKS,
	HEADER_SIZE = HEADER_SIZE,
	supportsLods = supportsLods,
	supportsSkeleton = supportsSkeleton,
	supportsFacs = supportsFacs,
	newModel = newModel,
	ensureCore = ensureCore,
	resolveLods = resolveLods,
	hasSkeleton = hasSkeleton,
}
