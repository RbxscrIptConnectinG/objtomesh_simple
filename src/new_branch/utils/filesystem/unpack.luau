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

const unpacker = {}
unpacker.__index = unpacker

function unpacker:bin()
	if not fs.exists(coordination.bin) then
		fs.makeDir(coordination.bin)
	end
	if env.IsCompiled then
		const entries = sift.Dictionary.map(fs.embeddedFiles(), function(value: string, key: number)
			if string.match(value, "^libs\\bin\\") then
				value = value:gsub("\\", "/")
				return value, key
			end
			return nil, nil
		end)
		for index, filePath in pairs(entries) do
			const data = getEmbed(filePath)
			fs.writeFileSync(join(coordination.bin, basename(filePath)), data)
		end
	else
		const entries = fs.entries("./libs/bin")
		for index, file in pairs(entries) do
			if file.kind == "file" then
				const completePath = join("./libs/bin", file.name)
				const data = fs.readFileSync(completePath)
				fs.writeFileSync(join(coordination.bin, file.name), data)
			end
		end
	end
end

function unpacker:settings()
	const settingsRoute = join(coordination.root, "settings.json")
	if not fs.exists(settingsRoute) then
		--
		fs.writeFileSync(settingsRoute, getEmbed("assets/toMesh/json/settings.json") or "dude, we are so fucked.")
	else
		print(`"{settingsRoute}" already exists`)
	end
end

return function(fileSystem)
	return unpacker
end
