--!strict
-- importers/gltf.luau - glTF 2.0 (.glb, or .gltf with embedded / external
-- buffers) -> MeshData (see types.luau).
--
--   local Gltf = require("@applibs/mesh/importers/gltf")
--   local data = Gltf.parse(zune.fs.readFile("model.glb", true))
--   data.vertices, data.faces                    -- position / normal / uv, tangent + color when present
--   data.bones, data.skinning, data.subsets      -- only for skinned files
--
-- External buffers (a .gltf that points at "model.bin") come through
-- options.resolve, since this module does no file IO:
--
--   local data = Gltf.parse(zune.fs.readFile("model.gltf", true), {
--       resolve = function(uri) return zune.fs.readFile("models/" .. uri, true) end,
--   })
--
-- KHR_draco_mesh_compression files work when @applibs/draco and its native
-- library are available (options.draco can supply another decoder).
--
-- Options: resolve / scene (which glTF scene) / draco, plus the convert options
-- (scale, transform, applyUnits, filter, generateNormals, generateTangents,
-- skeleton) - see convert.luau. Details of what is read: gltfscene.luau.

local meshTypes = require("@applibs/mesh/types")
local Convert = require("@applibs/mesh/tools/convert")
local GltfScene = require("@self/gltfscene")
local Scene = require("@applibs/mesh/tools/scene")

export type MeshData = meshTypes.MeshData
export type Options = GltfScene.Options & Convert.Options

local Gltf = {}

-- Do these bytes look like a binary .glb?
function Gltf.isGlb(data: string | buffer): boolean
	return GltfScene.isGlb(data)
end

function Gltf.parse(data: string | buffer, options: Options?): meshTypes.MeshData
	return Convert.convert(GltfScene.parse(data, options), options)
end

-- Just the format-neutral scene, for editing before Convert.convert.
function Gltf.parseScene(data: string | buffer, options: GltfScene.Options?): Scene.Scene
	return GltfScene.parse(data, options)
end

return Gltf
