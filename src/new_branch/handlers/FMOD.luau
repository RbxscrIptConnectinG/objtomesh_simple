const fmod = require("@libs/luau/framework/fmod")
const env = require("@core/environment")
const coordination = require("@toMesh/utils/coordination")

const handler = {}
handler.__index = handler

function handler.new()
	const self = setmetatable({}, handler)
	self.system = fmod.new({
		logging = false,
		library = env.IsNotCompiled and "./libs/bin/fmod.dll" or zune.fs.path.join(coordination.bin, "fmod.dll"),
	})

	return self
end

return handler
