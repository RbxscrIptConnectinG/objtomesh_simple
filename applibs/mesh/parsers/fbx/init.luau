--!strict
-- importers/fbx.luau - FBX 7.x (binary or ASCII) -> MeshData (see types.luau).
--
--   local Fbx = require("@applibs/mesh/importers/fbx")
--   local data = Fbx.parse(zune.fs.readFile("model.fbx", true))
--   data.vertices, data.faces                    -- position / normal / uv, tangent + color when present
--   data.bones, data.skinning, data.subsets      -- only for skinned files
--
-- Options: the convert options (scale, transform, applyUnits, filter,
-- generateNormals, generateTangents, skeleton) - see convert.luau. Details of
-- what is read and how: fbxscene.luau.

local meshTypes = require("@applibs/mesh/types")
local Convert = require("@applibs/mesh/tools/convert")
local FbxScene = require("@self/fbxscene")
local Scene = require("@applibs/mesh/tools/scene")

export type MeshData = meshTypes.MeshData
export type Options = Convert.Options

local Fbx = {}

-- Do these bytes look like an FBX file (binary or ASCII)?
function Fbx.isFbx(data: string | buffer): boolean
	return FbxScene.isFbx(data)
end

function Fbx.parse(data: string | buffer, options: Options?): meshTypes.MeshData
	return Convert.convert(FbxScene.parse(data), options)
end

-- Just the format-neutral scene, for editing before Convert.convert.
function Fbx.parseScene(data: string | buffer): Scene.Scene
	return FbxScene.parse(data)
end

return Fbx
