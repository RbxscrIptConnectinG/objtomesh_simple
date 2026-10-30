local meshTypes = require("@applibs/mesh/types")
local mesh = require("@applibs/mesh")
local advanced = mesh.advanced

local version = "4.00"

export type options = {
	autoLODs: any?,
	lodType: string?,
}

return function(ordinary_meshData: meshTypes.MeshData, options: options?): string
	options = options or {} :: options
	local shell = advanced.new(version)
	shell:write():meshData(ordinary_meshData)
	shell = shell:convert(version)
	return shell:build()
end
