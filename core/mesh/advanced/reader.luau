--!strict
-- mesh/reader.luau - The object behind mesh:read().

local Types = require("@core/mesh/types")
local Spec = require("./spec")
local Api = require("./api")
local Model = require("./model")
local deriveHeader = require("./header")
local Chunked = require("./formats/chunked")

type Model = Model.Model
type MeshImpl = Model.MeshImpl

local CHUNKED = Model.CHUNKED
local ensureCore, resolveLods, hasSkeleton = Model.ensureCore, Model.resolveLods, Model.hasSkeleton
local generatedChunks = Chunked.generatedChunks

type ReaderImpl = { _mesh: MeshImpl }

local ReaderClass = {}
ReaderClass.__index = ReaderClass

local function lodsOf(m: Model): Spec.LodsChunk
	local stored = m.lodOffsets
	if stored == nil then
		ensureCore(m) -- the default {0, #faces} needs the real face count
	end
	local offsets: { number } = stored or resolveLods(m)
	return {
		lodType = m.lodType,
		numHighQualityLODs = m.numHighQualityLODs or 1,
		sizeofLodOffset = m.sizeofLodOffset or 4,
		offsets = offsets,
	}
end

local function listChunks(m: Model): { Spec.ChunkInfo }
	if not CHUNKED[m.version] then
		return {}
	end
	local out: { Spec.ChunkInfo } = {
		{ name = "COREMESH", version = m.coreVersion },
		{ name = "LODS", version = 1 },
	}
	if hasSkeleton(m) then
		table.insert(out, { name = "SKINNING", version = 1 })
	end
	if m.facs then
		table.insert(out, { name = "FACS", version = 1 })
	end
	local generated = generatedChunks(m)
	for _, raw in m.chunks do
		if not generated[raw.name] then
			table.insert(out, { name = raw.name, version = raw.version })
		end
	end
	return out
end

function ReaderClass.header(self: ReaderImpl)
	-- No ensureCore: the header never needs the Draco-compressed core, so a
	-- 7.00 mesh's header/chunks() can be read without the Draco DLL.
	local m = self._mesh._m
	return deriveHeader(m)
end

function ReaderClass.vertices(self: ReaderImpl)
	local m = self._mesh._m
	ensureCore(m)
	return m.vertices
end

function ReaderClass.faces(self: ReaderImpl)
	local m = self._mesh._m
	ensureCore(m)
	return m.faces
end

function ReaderClass.lods(self: ReaderImpl)
	return lodsOf(self._mesh._m)
end

function ReaderClass.skinning(self: ReaderImpl)
	return self._mesh._m.skinning
end

function ReaderClass.bones(self: ReaderImpl)
	return self._mesh._m.bones
end

function ReaderClass.subsets(self: ReaderImpl)
	return self._mesh._m.subsets
end

function ReaderClass.facs(self: ReaderImpl)
	return self._mesh._m.facs
end

function ReaderClass.meshData(self: ReaderImpl): Types.MeshData
	local m = self._mesh._m
	ensureCore(m)
	return {
		vertices = m.vertices,
		faces = m.faces,
		lodOffsets = m.lodOffsets,

		bones = m.bones,
		skinning = m.skinning,
		subsets = m.subsets,
	}
end

function ReaderClass.chunks(self: ReaderImpl)
	local m = self._mesh._m
	return listChunks(m)
end

function ReaderClass.chunk(self: ReaderImpl, name: string): any
	local m = self._mesh._m
	if not CHUNKED[m.version] then
		return nil
	end
	if name == "COREMESH" then
		ensureCore(m)
		return { vertices = m.vertices, faces = m.faces }
	elseif name == "LODS" then
		return lodsOf(m)
	elseif name == "SKINNING" then
		if not hasSkeleton(m) then
			return nil
		end
		return { skinning = m.skinning or {}, bones = m.bones, subsets = m.subsets }
	elseif name == "FACS" then
		return m.facs
	end
	for _, raw in m.chunks do
		if raw.name == name then
			return raw
		end
	end
	return nil
end

local Reader = {}

function Reader.new(mesh: MeshImpl): Api.Reader
	return setmetatable({ _mesh = mesh }, ReaderClass) :: any
end

return Reader
