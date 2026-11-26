const fs = zune.fs
const serde = zune.serde

const join = fs.path.join
const basename = fs.path.basename

const sift = require("@pkgs/Sift")
const env = require("@core/environment")
const coordination = require("./coordination")
const system = {}
system.__index = system

function system:init()
	fs.makeDir(coordination.root, true)
end

system.write = require("@self/write")
system.unpack = require("@self/unpack")
system.read = require("@self/read")
return system
