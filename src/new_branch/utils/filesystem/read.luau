const fs = zune.fs
const serde = zune.serde

const join = fs.path.join
const basename = fs.path.basename
const extension = fs.path.extension
const dirname = fs.path.dirname

const getEmbed = fs.embedFile
const bts = buffer.tostring

const sift = require("@pkgs/Sift")
const env = require("@core/environment")
const coordination = require("../coordination")

const shared = require("./shared")

const read = {}
read.__index = read

function read:settings()
	const settingsRoute = join(coordination.root, "settings.json")
	local out
	if fs.exists(settingsRoute) then
		out = fs.readFileSync(settingsRoute)
	else
		print(`there's no settings present in "{settingsRoute}", falling back to embedded settings.`)
		out = bts(getEmbed("assets/toMesh/json/settings.json")) or '{"failed": "yes"}'
	end

	return serde.json5.decode(out)
end

return function(fileSystem)
	return read
end
