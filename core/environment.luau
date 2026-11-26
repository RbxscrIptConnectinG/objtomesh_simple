const debug_env_path = zune.fs.path.join(zune.process.cwd(), ".DEBUG_ENV")
if not zune.compiled then
	if zune.fs.stat(debug_env_path).kind == "none" then
		zune.fs.makeDir(debug_env_path)
	end
end
return {
	IsNotCompiled = not zune.compiled,
	IsCompiled = zune.compiled,
	IsDebug = zune.compiled and zune.compiled.mode == "debug" or false,
	RootPath = zune.compiled and zune.process.cwd() or debug_env_path,
}
