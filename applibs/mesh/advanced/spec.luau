--!strict
-- mesh/spec.luau - Typed model of the Roblox FileMesh format specification
-- (https://devforum.roblox.com/t/roblox-filemesh-format-specification/326114):
-- headers per version, the shared binary structs, chunk payloads, and the
-- enums/constants. Used by mesh/class.luau; types only plus a few constants.
--
-- Every record here is what you get back from mesh:read():xxx() and what you
-- hand to mesh:write():xxx().

local dracoTypes = require("@applibs/draco/types")
local meshTypes = require("@applibs/mesh/types")

export type Version = "1.00" | "1.01" | "2.00" | "3.00" | "3.01" | "4.00" | "4.01" | "5.00" | "6.00" | "7.00"

-- ---------------------------------------------------------------------------
-- Headers (read-only views derived from the mesh; counts are always
-- consistent with the actual data)
-- ---------------------------------------------------------------------------

-- 1.00 / 1.01 - ASCII; "header" is just the version line + face count.
export type HeaderText = {
	version: "1.00" | "1.01",
	numFaces: number,
}

-- 2.00 - FileMeshHeaderV2 (12 bytes)
export type HeaderV2 = {
	version: "2.00",
	sizeofHeader: number,
	sizeofVertex: number, -- 36 (no color) or 40
	sizeofFace: number, -- always 12
	numVerts: number,
	numFaces: number,
}

-- 3.00 / 3.01 - FileMeshHeaderV3 (16 bytes)
export type HeaderV3 = {
	version: "3.00" | "3.01",
	sizeofHeader: number,
	sizeofVertex: number,
	sizeofFace: number,
	sizeofLodOffset: number, -- always 4
	numLodOffsets: number,
	numVerts: number,
	numFaces: number,
}

-- 4.00 / 4.01 - FileMeshHeaderV4 (24 bytes)
export type HeaderV4 = {
	version: "4.00" | "4.01",
	sizeofHeader: number,
	lodType: number,
	numVerts: number,
	numFaces: number,
	numLodOffsets: number,
	numBones: number,
	sizeofBoneNames: number,
	numSubsets: number,
	numHighQualityLODs: number,
}

-- 5.00 - FileMeshHeaderV5 (32 bytes): V4 + FACS info
export type HeaderV5 = {
	version: "5.00",
	sizeofHeader: number,
	lodType: number,
	numVerts: number,
	numFaces: number,
	numLodOffsets: number,
	numBones: number,
	sizeofBoneNames: number,
	numSubsets: number,
	numHighQualityLODs: number,
	facsDataFormat: number, -- 1 = FACS data present, 0 = none
	facsDataSize: number,
}

-- 6.00 / 7.00 - no binary header: just the version line, then chunks until
-- EOF (see mesh:read():chunks()).
export type HeaderChunked = {
	version: "6.00" | "7.00",
}

export type Header = HeaderText | HeaderV2 | HeaderV3 | HeaderV4 | HeaderV5 | HeaderChunked

-- Options for mesh:write():header(...). Anything left nil keeps its default;
-- options a version has no use for are ignored.
export type HeaderOptions = {
	-- 4.00+ header / LODS chunk. See Spec.LodType. Default 0 (None).
	lodType: number?,
	-- 4.00+ header / LODS chunk. Default 1 (what Roblox's own files use).
	numHighQualityLODs: number?,
	-- 2.00 / 3.00 / 3.01 (and 6.00 COREMESH): 36 = no vertex colors, 40 = with.
	-- Default 40.
	vertexSize: number?,
	-- 7.00 only: Draco quantization.
	draco: dracoTypes.EncodeOptions?,
}

-- ---------------------------------------------------------------------------
-- Shared structs (4.00+)
-- ---------------------------------------------------------------------------

-- FileMeshSkinning: which subset-local bone each of up to 4 influences uses,
-- and its weight. 4 raw bytes each.
export type Skin = {
	subsetIndices: { number },
	boneWeights: { number },
}

-- FileMeshBone. `name` is resolved from the bone-name buffer for you (and the
-- buffer is rebuilt when writing). parentIndex/lodParentIndex use
-- Spec.NO_PARENT (0xFFFF) for "no parent".
export type Bone = {
	name: string,
	parentIndex: number,
	lodParentIndex: number,
	culling: number,
	rotation: { number }, -- 9 floats: r00 r01 r02 r10 r11 r12 r20 r21 r22
	position: { number }, -- 3 floats: x y z
}

-- FileMeshSubset. boneIndices holds only the used entries (numBoneIndices ==
-- #boneIndices, max 26); the on-disk 0xFFFF padding is handled for you.
export type Subset = {
	facesBegin: number,
	facesLength: number,
	vertsBegin: number,
	vertsLength: number,
	boneIndices: { number },
}

-- ---------------------------------------------------------------------------
-- FACS (5.00 trailing blob / FACS chunk)
-- ---------------------------------------------------------------------------

-- QuantizedMatrix. version 1: `data` holds raw floats. version 2: min/max are
-- set and `data` holds raw ushorts - real value = min + q * (max - min) / 65535
-- (see Mesh.dequantize).
export type QuantizedMatrix = {
	version: number,
	rows: number,
	cols: number,
	min: number?,
	max: number?,
	data: { number }, -- row-major, rows * cols entries
}

export type FacsData = {
	faceBoneNames: { string },
	faceControlNames: { string },
	quantizedTransforms: {
		px: QuantizedMatrix,
		py: QuantizedMatrix,
		pz: QuantizedMatrix,
		rx: QuantizedMatrix,
		ry: QuantizedMatrix,
		rz: QuantizedMatrix,
	},
	twoPoseCorrectives: { { number } }, -- entries of 2 ushorts (control indices)
	threePoseCorrectives: { { number } }, -- entries of 3 ushorts
}

-- ---------------------------------------------------------------------------
-- Chunks (6.00 / 7.00)
-- ---------------------------------------------------------------------------

export type ChunkInfo = {
	name: string,
	version: number,
}

-- Any chunk the library doesn't model (HSRAVIS, future chunks) is kept as
-- raw bytes so a decompile -> build round trip doesn't drop it.
export type RawChunk = {
	name: string,
	version: number,
	data: buffer,
}

-- COREMESH: v1 = plain vertex/face arrays (6.00), v2 = Draco-compressed (7.00).
export type CoreMeshChunk = {
	vertices: { meshTypes.Vertex },
	faces: { meshTypes.Face },
}

-- LODS v1.
export type LodsChunk = {
	lodType: number,
	numHighQualityLODs: number,
	offsets: { number },
}

-- SKINNING v1. skinning has one entry per vertex.
export type SkinningChunk = {
	skinning: { Skin },
	bones: { Bone },
	subsets: { Subset },
}

return {
	NO_PARENT = 0xFFFF,
	MAX_SUBSET_BONES = 26,
	VERSIONS = { "1.00", "1.01", "2.00", "3.00", "3.01", "4.00", "4.01", "5.00", "6.00", "7.00" } :: { Version },
}
