--!strict
-- mesh - Typed, spec-level reader/writer for Roblox .mesh files (versions
-- 1.00 - 7.00).
--
--   local Mesh = require("@applibs/mesh")
--
-- ── WRITE ────────────────────────────────────────────────────────────────
--
--   local mesh = Mesh.new("6.00")
--   mesh:write()
--       :header({ lodType = Mesh.LodType.ZeuxMeshOptimizer })   -- version-specific options
--       :vertices(vertices)                                     -- Types.Vertex[]
--       :faces(faces)                                           -- Types.Face[]
--       :lods({ 0, 1000, 1500 })                                -- face-count boundaries
--   local bytes: string = mesh:build()
--
--   -- chunked formats (6.00 / 7.00) can also be written chunk by chunk:
--   mesh:write():chunk("COREMESH", 1, { vertices = v, faces = f })      -- 7.00: chunk version 2
--   mesh:write():chunk("LODS", 1, { lodType = 0, numHighQualityLODs = 1, offsets = { 0, #f } })
--   mesh:write():chunk("HSRAVIS", 1, someBuffer)                        -- anything else = raw bytes
--
--   -- 4.00+ extras: :bones(), :skinning(), :subsets(); 5.00 / 6.00 / 7.00: :facs()
--
-- ── READ ─────────────────────────────────────────────────────────────────
--
--   local dec = Mesh.decompile(fs.readFile("model.mesh"))      -- string or buffer
--   local header = dec:read():header()                         -- switch on header.version
--   local vertices = dec:read():vertices()
--   local faces = dec:read():faces()
--   local lods = dec:read():lods()                             -- { lodType, numHighQualityLODs, offsets }
--   local bones, subsets, skin = dec:read():bones(), dec:read():subsets(), dec:read():skinning()
--   local facs = dec:read():facs()
--   for _, info in dec:read():chunks() do ... end              -- 6.00 / 7.00
--   local core = dec:read():chunk("COREMESH")                  -- typed per chunk name
--
-- ── MISC ─────────────────────────────────────────────────────────────────
--
--   mesh:convert("4.01")        -- new Mesh in another version (drops what it can't hold)
--   Mesh.fromObj(objText, 3)    -- OBJ (+ auto LODs, see parsers/obj.luau) -> Mesh
--   Mesh.dequantize(matrix)     -- FACS QuantizedMatrix -> floats
--   print(mesh)                 -- Mesh<6.00 | 3 verts, 1 faces>
--   Mesh.decode(str) / Mesh.encode(data, version)   -- one-shot MeshData <-> bytes
--
-- Reader methods return LIVE tables (edit them in place if you like). 7.00's
-- Draco decode is deferred until you first ask for vertices/faces, so
-- read():header() / read():chunks() work without the Draco DLL.
--
-- Layout of this folder:
--   init.luau        this file: the static API
--   api.luau         public types (Reader, Writer, Mesh, chunk overloads)
--   object.luau      the Mesh object (read / write / build / convert)
--   reader.luau      mesh:read()      writer.luau   mesh:write()
--   model.luau       in-memory model + per-version capability tables
--   codec.luau       whole-file encode / decode   validate.luau   limits check
--   header.luau      derived header records
--   formats/         text (1.xx) · flat (2.00-5.00) · chunked (6.00-7.00)
--   binary/          io helpers · structs (vertex/bone/subset) · facs
--   spec.luau        FileMesh record types + enums   types.luau / utils.luau  shared basics
--   parsers/ encoders/   the original standalone per-version modules (optional)
--
-- Spec: https://devforum.roblox.com/t/roblox-filemesh-format-specification/326114
-- Layouts of 2.00-5.00 (incl. bones/subsets/FACS) were checked byte-for-byte
-- against real files; the 6.00 SKINNING chunk and 1.00/1.01 are spec-only
-- (a SKINNING chunk that fails to parse is kept as a raw chunk).

local root

local Types = require("@applibs/mesh/types")
local dracoTypes = require("@applibs/draco/types")
local Spec = require("@self/spec")
local Api = require("@self/api")
local Model = require("@self/model")
local Codec = require("@self/codec")
local Object = require("@self/object")

export type Version = Spec.Version
export type Mesh = Api.Mesh
export type Reader = Api.Reader
export type Writer = Api.Writer
export type ChunkReader = Api.ChunkReader
export type ChunkWriter = Api.ChunkWriter

local Mesh = {}

Mesh.versions = Spec.VERSIONS
Mesh.NO_PARENT = Spec.NO_PARENT

-- Empty mesh of the given version (default "7.00").
function Mesh.new(version: Version?): Api.Mesh
	local v: Version = version or "7.00"
	if not Model.VALID[v] then
		error(`Mesh.new: unknown version '{v}' (expected one of {table.concat(Spec.VERSIONS, ", ")})`)
	end
	return Object.wrap(Model.newModel(v))
end

-- Parses a whole .mesh file (string or buffer, any supported version).
function Mesh.decompile(data: string | buffer): Api.Mesh
	local str = if typeof(data) == "buffer" then buffer.tostring(data) else data :: string
	local mesh = Object.wrap(Codec.decode(str))
	mesh.buffer = buffer.fromstring(str)
	return mesh
end

-- FACS QuantizedMatrix -> real float values (row-major).
function Mesh.dequantize(matrix: Spec.QuantizedMatrix): { number }
	local out: { number } = table.create(#matrix.data)
	if matrix.version == 2 then
		local min = matrix.min or 0
		local scale = ((matrix.max or 0) - min) / 65535
		for i, q in matrix.data do
			out[i] = min + q * scale
		end
	else
		for i, f in matrix.data do
			out[i] = f
		end
	end
	return out
end

-- options: only used for "7.00" (Draco quantization bits).
function Mesh.encode(data: Types.MeshData, version: Version, options: dracoTypes.EncodeOptions?): string
	local mesh: Api.Mesh = Mesh.new(version) --Mesh.fromMeshData(data, version)
	mesh:write():meshData(data)
	if options then
		mesh:write():header({ draco = options })
	end
	return mesh:build()
end

return Mesh
