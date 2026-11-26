--!strict
-- mesh/object.luau - The Mesh object itself: read() / write() / build() /
-- convert(). Wraps a Model; see model.luau.

local Types = require("@core/mesh/types")
local Api = require("./api")
local Model = require("./model")
local Codec = require("./codec")
local Reader = require("./reader")
local Writer = require("./writer")

type Model = Model.Model
type MeshImpl = Model.MeshImpl
type Version = Model.Version

local VALID, CHUNKED = Model.VALID, Model.CHUNKED
local supportsLods, supportsSkeleton, supportsFacs = Model.supportsLods, Model.supportsSkeleton, Model.supportsFacs
local newModel, ensureCore = Model.newModel, Model.ensureCore

local MeshClass = {}
MeshClass.__index = MeshClass

local function wrap(m: Model): Api.Mesh
	local obj: MeshImpl = { version = m.version, buffer = nil, _m = m }
	return setmetatable(obj, MeshClass) :: any
end

function MeshClass.read(self: MeshImpl): Api.Reader
	return Reader.new(self)
end

function MeshClass.write(self: MeshImpl): Api.Writer
	return Writer.new(self)
end

function MeshClass.build(self: MeshImpl): string
	return Codec.build(self)
end

function MeshClass.convert(self: MeshImpl, version: Version): any
	if not VALID[version] then
		error(`Mesh:convert - unknown version '{version}'`)
	end
	local m = self._m
	ensureCore(m)

	local n = newModel(version)
	n.vertexSize = m.vertexSize
	n.lodType = m.lodType
	n.numHighQualityLODs = m.numHighQualityLODs
	n.sizeofLodOffset = m.sizeofLodOffset
	n.draco = m.draco
	n.vertices = table.clone(m.vertices)
	n.faces = table.clone(m.faces)

	local lods = m.lodOffsets

	if supportsLods(version) then
		n.lodOffsets = if lods then table.clone(lods) else nil
	elseif lods and #lods > 2 then
		-- LOD faces are appended after the main mesh's faces: keep the main level only.
		local main: { Types.Face } = table.create(lods[2])
		for i = 1, lods[2] do
			main[i] = m.faces[i]
		end
		n.faces = main
	end

	if supportsSkeleton(version) then
		local skinning = m.skinning
		n.skinning = if skinning then table.clone(skinning) else nil
		n.bones = table.clone(m.bones or {})
		n.subsets = table.clone(m.subsets or {})
	end
	if supportsFacs(version) then
		n.facs = m.facs
	end
	if CHUNKED[version] then
		n.chunks = table.clone(m.chunks)
	end
	return wrap(n)
end

-- print(mesh) -> "Mesh<6.00 | 3 verts, 1 faces>"; never forces a pending Draco decode.
function MeshClass.__tostring(self: MeshImpl): string
	local m = self._m
	if m.lazyCore then
		return `Mesh<{m.version} | Draco-compressed, not decoded yet>`
	end
	return `Mesh<{m.version} | {#m.vertices} verts, {#m.faces} faces>`
end

return {
	wrap = wrap,
}
