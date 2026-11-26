--!strict
-- mesh/writer.luau - The object behind mesh:write(). Every method returns
-- the writer so calls chain.

local Types = require("@core/mesh/types")
local Spec = require("./spec")
local Api = require("./api")
local Model = require("./model")
local Codec = require("./codec")
local Chunked = require("./formats/chunked")

type Model = Model.Model
type MeshImpl = Model.MeshImpl

local CHUNKED, MODELED_CHUNKS = Model.CHUNKED, Model.MODELED_CHUNKS
local ensureCore = Model.ensureCore
local setRawChunk = Chunked.setRawChunk

type WriterImpl = { _mesh: MeshImpl }

local WriterClass = {}
WriterClass.__index = WriterClass

function WriterClass.header(self: WriterImpl, options: Spec.HeaderOptions?)
	local m = self._mesh._m
	if options then
		if options.lodType ~= nil then
			m.lodType = options.lodType
		end
		local hq = options.numHighQualityLODs
		if hq ~= nil then
			if hq < 0 or hq > 255 or hq ~= math.floor(hq) then
				error("Mesh:write():header - numHighQualityLODs must be an integer 0-255")
			end
			m.numHighQualityLODs = hq
		end
		local vertexSize = options.vertexSize
		if vertexSize ~= nil then
			if vertexSize ~= 36 and vertexSize ~= 40 then
				error("Mesh:write():header - vertexSize must be 36 or 40")
			end
			m.vertexSize = vertexSize
		end
		if options.draco ~= nil then
			m.draco = options.draco
		end
	end
	return self
end

function WriterClass.vertices(self: WriterImpl, vertices: { Types.Vertex })
	local m = self._mesh._m
	ensureCore(m) -- don't lose a still-compressed 7.00 mesh's faces
	m.vertices = vertices
	return self
end

function WriterClass.faces(self: WriterImpl, faces: { Types.Face })
	local m = self._mesh._m
	ensureCore(m)
	m.faces = faces
	return self
end

function WriterClass.meshData(self: WriterImpl, data: Types.MeshData)
	local m = self._mesh._m
	m.lazyCore = nil
	m.vertices = data.vertices
	m.faces = data.faces
	m.lodOffsets = data.lodOffsets
	m.bones = data.bones :: { Types.Bone }
	m.skinning = data.skinning
	m.subsets = data.subsets :: { Types.Subset }
	return self
end

function WriterClass.lods(
	self: WriterImpl,
	offsets: { number }?,
	lodType: number?,
	numHighQualityLODs: number?,
	sizeofLodOffset: number?
)
	local m = self._mesh._m
	m.lodOffsets = offsets
	if lodType ~= nil then
		m.lodType = lodType
	end
	if numHighQualityLODs ~= nil then
		m.numHighQualityLODs = numHighQualityLODs
	end
	if sizeofLodOffset ~= nil then
		m.sizeofLodOffset = sizeofLodOffset
	end
	return self
end

function WriterClass.skinning(self: WriterImpl, skinning: { Spec.Skin }?)
	self._mesh._m.skinning = skinning
	return self
end

function WriterClass.bones(self: WriterImpl, bones: { Spec.Bone })
	self._mesh._m.bones = bones
	return self
end

function WriterClass.subsets(self: WriterImpl, subsets: { Spec.Subset })
	self._mesh._m.subsets = subsets
	return self
end

function WriterClass.facs(self: WriterImpl, facs: Spec.FacsData?)
	self._mesh._m.facs = facs
	return self
end

function WriterClass.chunk(self: WriterImpl, name: string, version: number, data: any)
	local m = self._mesh._m
	if not CHUNKED[m.version] then
		error(`Mesh:write():chunk - {m.version} isn't a chunked format (only 6.00 / 7.00 have chunks)`)
	end
	if #name < 1 or #name > 8 or (string.find(name, "\0", 1, true)) then
		error(`Mesh:write():chunk - chunk name '{name}' must be 1-8 characters [{tostring(#name)}]`)
	end

	if MODELED_CHUNKS[name] and typeof(data) == "buffer" then
		error(`Mesh:write():chunk - '{name}' is a modeled chunk: pass its typed table (see Spec), not raw bytes`)
	end

	if name == "COREMESH" then
		local expected = if m.version == "7.00" then 2 else 1
		if version ~= expected then
			error(`Mesh:write():chunk - {m.version} COREMESH must be chunk version {expected}, got {version}`)
		end
		m.lazyCore = nil
		m.vertices = data.vertices
		m.faces = data.faces
		m.coreVersion = version
	elseif name == "LODS" then
		if version ~= 1 then
			error(`Mesh:write():chunk - LODS must be chunk version 1, got {version}`)
		end
		m.lodType = data.lodType
		m.numHighQualityLODs = data.numHighQualityLODs
		m.lodOffsets = data.offsets
		m.sizeofLodOffset = data.sizeofLodOffset
	elseif name == "SKINNING" then
		if version ~= 1 then
			error(`Mesh:write():chunk - SKINNING must be chunk version 1, got {version}`)
		end
		m.skinning = data.skinning
		m.bones = data.bones
		m.subsets = data.subsets
	elseif name == "FACS" then
		if version ~= 1 then
			error(`Mesh:write():chunk - FACS must be chunk version 1, got {version}`)
		end
		m.facs = data
	else
		if typeof(data) ~= "buffer" then
			error(`Mesh:write():chunk - '{name}' isn't a modeled chunk, pass its raw bytes as a buffer`)
		end
		setRawChunk(m, { name = name, version = version, data = data })
	end
	return self
end

function WriterClass.removeChunk(self: WriterImpl, name: string)
	local m = self._mesh._m
	if name == "COREMESH" then
		error("Mesh:write():removeChunk - COREMESH can't be removed")
	elseif name == "LODS" then
		m.lodOffsets = nil
	elseif name == "SKINNING" then
		m.skinning = nil
		m.bones = {}
		m.subsets = {}
	elseif name == "FACS" then
		m.facs = nil
	else
		for i, raw in m.chunks do
			if raw.name == name then
				table.remove(m.chunks, i)
				break
			end
		end
	end
	return self
end

function WriterClass.build(self: WriterImpl): string
	return Codec.build(self._mesh)
end

local Writer = {}

function Writer.new(mesh: MeshImpl): Api.Writer
	return setmetatable({ _mesh = mesh }, WriterClass) :: any
end

return Writer
