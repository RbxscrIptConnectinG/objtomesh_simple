const fs = zune.fs
const env = require("@core/environment")
const shared = require("@core/shared_coordination")

const join = fs.path.join

return {
	bin = shared.bin,
	root = join(env.RootPath, "toMesh"),
}
