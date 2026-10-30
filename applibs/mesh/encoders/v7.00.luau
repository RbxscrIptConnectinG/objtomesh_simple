local meshTypes = require("@applibs/mesh/types")
local mesh = require("@applibs/mesh")
local advanced = mesh.advanced
local Draco = require("@applibs/draco")
local RBXM = require("@pkgs/RBXM")
local bones_to_RBXM = require("@applibs/mesh/tools/bones_to_rbmx")
local Cryptography = require("@pkgs/Cryptography")
local smbios = require("@libs/luau/WinLibs/smbios")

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
	local mark = buffer.fromstring(
		Cryptography.Utilities.Conversions.ToHex(
			buffer.fromstring(
				smbios.motherboardSerial() or "opsec level math.huge: using OS that doesn't have anything but CMD"
			)
		)
	)

	local timeStamp = zune.time.date.now():toUniversalTime()

	timeStamp = string.format(
		"%sh:%sm:%ss:%sms %sd,%sm,%sy",
		timeStamp.hour,
		timeStamp.minute,
		timeStamp.second,
		timeStamp.millisecond,
		timeStamp.day,
		timeStamp.month,
		timeStamp.year
	)
	timeStamp = buffer.fromstring(timeStamp)

	shell:write():chunk("IMPRINT", 2, mark)
	shell:write():chunk("UNITIME", 2, timeStamp)

	local RBXM_output = bones_to_RBXM(shell)

	return shell:build(), RBXM_output
end
