const fs = zune.fs
const env = require("@core/environment")

const join = fs.path.join

return {
	bin = join(env.RootPath, "bin"),
}
