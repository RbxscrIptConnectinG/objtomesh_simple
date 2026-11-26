--!strict
-- mesh/validate.luau - Checks a Model against the limits of its version
-- before it is serialized.

local Model = require("./model")

type Model = Model.Model

local FLAT = Model.FLAT
local supportsLods, supportsSkeleton, supportsFacs = Model.supportsLods, Model.supportsSkeleton, Model.supportsFacs
local resolveLods, hasSkeleton = Model.resolveLods, Model.hasSkeleton

local function validate(m: Model)
	local v = m.version
	local numVerts = #m.vertices

	for i, f in m.faces do
		if f.a < 1 or f.a > numVerts or f.b < 1 or f.b > numVerts or f.c < 1 or f.c > numVerts then
			error(`Mesh.build: face {i} references a vertex outside 1..{numVerts}`)
		end
	end

	local lods = resolveLods(m)
	if not supportsLods(v) and #lods > 2 then
		error(`Mesh.build: {v} has no LOD support ({#lods - 1} levels set) - use mesh:convert() to drop them`)
	end

	if hasSkeleton(m) and not supportsSkeleton(v) then
		error(`Mesh.build: {v} has no bones/skinning/subsets - use mesh:convert() to drop them`)
	end
	if m.facs and not supportsFacs(v) then
		error(`Mesh.build: {v} has no FACS data - use mesh:convert() to drop it`)
	end

	local skinning = m.skinning
	if skinning and #skinning ~= numVerts then
		error(`Mesh.build: skinning has {#skinning} entries but the mesh has {numVerts} vertices`)
	end
	if FLAT[v] and supportsSkeleton(v) then
		if #m.bones > 0 and not skinning then
			error("Mesh.build: bones need skinning data (one Skin per vertex) - call :skinning(...)")
		end
		if #m.bones == 0 and skinning then
			error("Mesh.build: skinning data given but there are no bones")
		end
	end

	local hq = m.numHighQualityLODs
	if hq ~= nil and (hq < 0 or hq > 255 or hq ~= math.floor(hq)) then
		error("Mesh.build: numHighQualityLODs must be an integer 0-255")
	end
end

return validate
