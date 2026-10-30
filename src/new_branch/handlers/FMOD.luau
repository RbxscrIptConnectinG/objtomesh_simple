local fmod = require("@libs/luau/FMOD")

local handler = {}
handler.__index = handler

function handler.new()
	local self = setmetatable({}, handler)
	self.system = fmod.new({ logging = false, library = "./libs/bin/fmod.dll" })

	return self
end

return handler
