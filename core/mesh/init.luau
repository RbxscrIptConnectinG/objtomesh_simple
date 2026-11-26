local meshTypes = require("@self/types")
local Sift = require("@pkgs/Sift")
local DracoTypes = require("@core/draco/types")
const advanced = require("@self/advanced")
export type advancedMesh = advanced.Mesh

local mesh = {}
mesh.utils = require("@self/utils")
mesh.parsers = {
	["obj"] = require("@self/parsers/obj"),
	["fbx"] = require("@self/parsers/fbx"),
	["gltf"] = require("@self/parsers/gltf"),
}
mesh.lodType = {
	None = 0,
	Unknown = 1,
	RbxSimplifier = 2,
	ZeuxMeshOptimizer = 3,
}
mesh.advanced = advanced

-- questionable.
mesh.lodType = Sift.Dictionary.map(mesh.lodType, function(value: number, key: string, dictionary)
	return value, key:lower()
end)

function mesh.decodeMesh(data: string): meshTypes.MeshData
	local lineEnd = data:find("\n")
	if not lineEnd then
		error("Invalid mesh file: missing header newline")
	end
	local decompiled = mesh.advanced.decompile(data)
	return {
		header = decompiled:read():header(),
		vertices = decompiled:read():vertices(),
		faces = decompiled:read():faces(),
		lodOffsets = decompiled:read():lods().offsets,
		bones = decompiled:read():bones(),
		skinning = decompiled:read():skinning(),
		subsets = decompiled:read():subsets(),
	}
end

--[[function mesh.meshToOBJ(mesh: meshTypes.MeshData): string
	local lines = { "# Exported from Roblox FileMesh" }

	for _, v in ipairs(mesh.vertices) do
		table.insert(lines, string.format("v %.6f %.6f %.6f", v.vx or 0, v.vy or 0, v.vz or 0))
	end
	for _, v in ipairs(mesh.vertices) do
		table.insert(lines, string.format("vt %.6f %.6f", v.tu, v.tv))
	end
	for _, v in ipairs(mesh.vertices) do
		table.insert(lines, string.format("vn %.6f %.6f %.6f", v.nx, v.ny, v.nz))
	end
	for _, f in ipairs(mesh.faces) do
		table.insert(lines, string.format("f %d/%d/%d %d/%d/%d %d/%d/%d", f.a, f.a, f.a, f.b, f.b, f.b, f.c, f.c, f.c))
	end

	return table.concat(lines, "\n")
end]]

--[[function mesh.objToMesh(version: string, objData: string, ...: DracoTypes.EncodeOptions? | any?): string
	if not mesh.encoders[version] then
		error(`Version "{version}" encoder isn't implemented yet!`)
	end
	return mesh.encoders[version](mesh, objData, ...)
end]]

--[[function mesh.convertMeshToOBJ(data: string): string
	local decodedmesh = mesh.decodeMesh(data)
	return mesh.meshToOBJ(decodedmesh)
end]]

return mesh
