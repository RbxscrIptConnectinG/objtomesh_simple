local meshTypes = require("@applibs/mesh/types")
local mesh = require("@applibs/mesh")
local advanced = mesh.advanced
local Draco = require("@applibs/draco")
local RBXM = require("@pkgs/RBXM")
local bones_to_RBXM = require("@applibs/mesh/tools/bones_to_rbmx")
local Cryptography = require("@pkgs/Cryptography")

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
	shell = shell:convert(version)

	local mark = buffer.fromstring("t10_kol")
	mark = Cryptography.Hashing.MD5(mark)

	print(#"SKINNING", #"IMPRINT")

	shell:write():chunk("IMPRINT", 2, buffer.fromstring(mark))

	local RBXM_output = bones_to_RBXM(shell)

	return shell:build(), RBXM_output
end
