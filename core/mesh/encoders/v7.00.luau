local meshTypes = require("@core/mesh/types")
local mesh = require("@core/mesh")
local advanced = mesh.advanced
local Draco = require("@core/draco")
local RBXM = require("@pkgs/RBXM")
local bones_to_RBXM = require("@core/mesh/tools/bones_to_rbmx")

local version = "7.00"

export type options = {
	draco: Draco.EncodeOptions?,
	autoLODs: any?,
	lodType: string?,
}

return function(ordinary_meshData: meshTypes.MeshData, options: options?): string
	options = options or {} :: options

	local shell = advanced.new(version)
	shell:write():meshData(ordinary_meshData)
	shell:write():header({ draco = options })
	shell = shell:convert(version)

	const RBXM_output = bones_to_RBXM(shell)

	return shell:build(), RBXM_output
end
