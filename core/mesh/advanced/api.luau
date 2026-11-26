--!strict
-- mesh/api.luau - Public interface types of the mesh class (Reader, Writer,
-- Mesh and the chunk overloads). Types only: the implementations live in
-- reader.luau / writer.luau / object.luau.

local Types = require("@core/mesh/types")
local Spec = require("./spec")

export type Version = Spec.Version

export type ChunkReader =
	((self: Reader, name: "COREMESH") -> Spec.CoreMeshChunk?)
	& ((self: Reader, name: "LODS") -> Spec.LodsChunk?)
	& ((self: Reader, name: "SKINNING") -> Spec.SkinningChunk?)
	& ((self: Reader, name: "FACS") -> Spec.FacsData?)
	& ((self: Reader, name: string) -> Spec.RawChunk?)

export type ChunkWriter =
	((self: Writer, name: "COREMESH", version: number, data: Spec.CoreMeshChunk) -> Writer)
	& ((self: Writer, name: "LODS", version: number, data: Spec.LodsChunk) -> Writer)
	& ((self: Writer, name: "SKINNING", version: number, data: Spec.SkinningChunk) -> Writer)
	& ((self: Writer, name: "FACS", version: number, data: Spec.FacsData) -> Writer)
	& ((self: Writer, name: string, version: number, data: buffer) -> Writer)

export type Reader = {
	-- Header record for this mesh's version (derived from the data, so counts
	-- are always consistent). Switch on header.version to narrow the type.
	header: (self: Reader) -> Spec.Header,
	vertices: (self: Reader) -> { Types.Vertex },
	faces: (self: Reader) -> { Types.Face },
	-- Always returns something usable: {0, #faces} when the mesh has no LODs.
	lods: (self: Reader) -> Spec.LodsChunk,
	-- nil when the mesh has no skinning data.
	skinning: (self: Reader) -> { Spec.Skin }?,
	bones: (self: Reader) -> { Spec.Bone },
	subsets: (self: Reader) -> { Spec.Subset },
	facs: (self: Reader) -> Spec.FacsData?,
	-- Convenience: { vertices, faces, lodOffsets } for obj/encoder interop.
	meshData: (self: Reader) -> Types.MeshData,
	-- 6.00 / 7.00: the chunks build() would write, in order. {} for other versions.
	chunks: (self: Reader) -> { Spec.ChunkInfo },
	-- 6.00 / 7.00: one chunk's decoded payload (nil if absent / not chunked).
	chunk: ChunkReader,
}

export type Writer = {
	-- Version-specific options (see Spec.HeaderOptions). Counts/sizes in the
	-- header are derived from the data, you never set those.
	header: (self: Writer, options: Spec.HeaderOptions?) -> Writer,
	vertices: (self: Writer, vertices: { Types.Vertex }) -> Writer,
	faces: (self: Writer, faces: { Types.Face }) -> Writer,
	-- vertices + faces + lodOffsets in one go.
	meshData: (self: Writer, data: Types.MeshData) -> Writer,
	-- offsets: {0, a, b, ..., #faces}; nil clears LODs.
	lods: (
		self: Writer,
		offsets: { number }?,
		lodType: number?,
		numHighQualityLODs: number?,
		sizeofLodOffset: number?
	) -> Writer,
	skinning: (self: Writer, skinning: { Spec.Skin }?) -> Writer,
	bones: (self: Writer, bones: { Spec.Bone }) -> Writer,
	subsets: (self: Writer, subsets: { Spec.Subset }) -> Writer,
	facs: (self: Writer, facs: Spec.FacsData?) -> Writer,
	-- 6.00 / 7.00 only. COREMESH/LODS/SKINNING/FACS take typed payloads (they
	-- feed the same data as the methods above); any other name takes raw bytes.
	chunk: ChunkWriter,
	removeChunk: (self: Writer, name: string) -> Writer,
	-- Same as mesh:build().
	build: (self: Writer) -> string,
}

export type Mesh = {
	version: Version,
	-- Bytes of the last decompile()/build(); nil for a fresh mesh.
	buffer: buffer?,
	read: (self: Mesh) -> Reader,
	write: (self: Mesh) -> Writer,
	-- Serializes the mesh (validating it against the version's limits).
	build: (self: Mesh) -> string,
	-- New Mesh in another version. Shares vertex/face tables with this one.
	-- Data the target can't hold is dropped (e.g. bones going to 3.00, LOD
	-- faces going to 2.00 - the main mesh's faces are kept).
	convert: (self: Mesh, version: Version) -> Mesh,
}

return {}
