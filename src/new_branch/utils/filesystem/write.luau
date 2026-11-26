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

const write = {}
write.__index = write

return function(fileSystem)
	return write
end
