--[[
	shader.luau - load GLSL (.vert / .frag) or precompiled SPIR-V (.spv) files

	const shader = require("./shader")

	const spirv = shader.load("libs/luau/framework/renderer/shaders/model.frag")             -- -> buffer of SPIR-V (compiled on the fly)
	const spirv = shader.load(fileBytes, { stage = "frag" })             -- from a buffer holding a .spv (returned as is) or GLSL text (compiled)
	const spirv, err = shader.compile(glslSource, "frag")       -- from a string; returns nil, err on failure
	shader.load("libs/luau/framework/renderer/shaders/custom.vert", { cache = true })        -- also writes libs/luau/framework/renderer/shaders/custom.vert.spv and reuses it while it is newer than the source

	`#include "other.glsl"` lines are expanded by this module (relative to the including file); error line numbers refer to the expanded text.

	Embedded shaders (no files at all): shader.load(buffer, { stage = "frag", includes = { ["material.glsl"] = buffer }, name = "model.frag" }) - `#include "x/material.glsl"` lines are
	then taken from `includes` by file name (the folders of the include are ignored), and nothing is read from or written to disk. See `embedMode` of ui.createApp.

	Extensions: .vert / .frag (also .vs / .fs, .glsl needs `stage = "vert" | "frag"` in the options) are compiled; .spv is read as is.

	How it works: GLSL -> SPIR-V needs a compiler, and Vulkan itself only accepts SPIR-V. This module loads Google's shaderc
	library (shaderc_shared - it ships with the Vulkan SDK and most Linux packages: libshaderc / shaderc) through zune.ffi and calls
	shaderc_compile_into_spv. Call `shader.setLibraryPath("path/to/shaderc_shared.dll")` if it is not found automatically
	(the VULKAN_SDK environment variable is searched too). Without shaderc, .spv files and the built-in modules still work.

	Use it with the renderer:
		ui.createApp({ shaders = { libraryPath = "libs/shaderc_shared.dll", shaders = "path/to/shaders" } })    -- loads ui.vert ui.frag model.vert model.frag model_dither.frag
		ui.createApp({ shaders = { shaders = { modelFrag = "my/water.frag", modelVert = "my/model.vert" } } })  -- any subset, per file

]]

const ffi = zune.ffi
const T = ffi.types

-- Function definitions are plain tables in zune.ffi: { returns = type, args = { types } }
const function fn(returns: any, args: { any }): any
	return { returns = returns, args = args }
end

const KIND: { [string]: number } = { vert = 0, frag = 1 } -- shaderc_vertex_shader, shaderc_fragment_shader
const VULKAN_1_0 = 4194304 -- (1 << 22), shaderc_env_version_vulkan_1_0; Luau has no << operator
const STAGE_OF_EXT: { [string]: string } = { vert = "vert", vs = "vert", frag = "frag", fs = "frag" }

const ptr, u32, i32, u64, void = T.pointer, T.u32, T.i32, T.u64, T.void
const SIGNATURES: { [string]: any } = {
	shaderc_compiler_initialize = fn(ptr, {}),
	shaderc_compiler_release = fn(void, { ptr }),
	shaderc_compile_options_initialize = fn(ptr, {}),
	shaderc_compile_options_release = fn(void, { ptr }),
	shaderc_compile_options_set_target_env = fn(void, { ptr, u32, u32 }),
	shaderc_compile_options_set_optimization_level = fn(void, { ptr, u32 }),
	shaderc_compile_into_spv = fn(ptr, { ptr, ptr, u64, i32, ptr, ptr, ptr }),
	shaderc_result_release = fn(void, { ptr }),
	shaderc_result_get_length = fn(u32, { ptr }),
	shaderc_result_get_bytes = fn(ptr, { ptr }),
	shaderc_result_get_compilation_status = fn(i32, { ptr }),
	shaderc_result_get_error_message = fn(ptr, { ptr }),
}

local libraryPath: string? = nil

const function candidates(): { string }
	const list: { string } = {}
	if libraryPath then
		table.insert(list, libraryPath)
	end
	const sdk: string? = zune.process.env.VULKAN_SDK
	const os = string.lower(zune.platform.os)
	if os == "windows" then
		if sdk then
			table.insert(list, sdk .. "\\Bin\\shaderc_shared.dll")
		end
		table.insert(list, "shaderc_shared.dll")
	elseif os == "macos" then
		if sdk then
			table.insert(list, sdk .. "/lib/libshaderc_shared.1.dylib")
			table.insert(list, sdk .. "/lib/libshaderc_shared.dylib")
		end
		for _, p in
			{
				"libshaderc_shared.1.dylib",
				"libshaderc_shared.dylib",
				"/usr/local/lib/libshaderc_shared.dylib",
				"/opt/homebrew/lib/libshaderc_shared.dylib",
			}
		do
			table.insert(list, p)
		end
	else
		if sdk then
			table.insert(list, sdk .. "/lib/libshaderc_shared.so.1")
			table.insert(list, sdk .. "/lib/libshaderc_shared.so")
		end
		for _, p in { "libshaderc_shared.so.1", "libshaderc_shared.so", "libshaderc.so.1", "libshaderc.so" } do
			table.insert(list, p)
		end
	end
	return list
end

local lib: any = nil
local libError: string? = nil

const function openLibrary(): any
	if lib then
		return lib
	end
	local last: any = nil
	for _, path in candidates() do
		const ok, result = pcall(ffi.dlopen, path, SIGNATURES)
		if ok then
			lib = result
			return lib
		end
		last = result
	end
	libError = "shader: could not load the shaderc library (install the Vulkan SDK, or call shader.setLibraryPath(path)). Last error: "
		.. tostring(last)
	return nil
end

-- true when GLSL files can be compiled on this machine
const function available(): boolean
	return openLibrary() ~= nil
end

-- source: GLSL text; stage: "vert" | "frag"; name: only used in error messages
const function compile(source: string, stage: string, name: string?): (buffer?, string?)
	const kind = KIND[stage]
	if not kind then
		return nil, `shader: unknown stage "{stage}" (use "vert" or "frag")`
	end
	const L = openLibrary()
	if not L then
		return nil, libError
	end

	-- the arena frees the source / name / entry point strings when the function ends, also when a call raises
	return ffi.scope(function(arena)
		const compiler = L.shaderc_compiler_initialize()
		const options = L.shaderc_compile_options_initialize()
		L.shaderc_compile_options_set_target_env(options, 0, VULKAN_1_0) -- Vulkan 1.0
		L.shaderc_compile_options_set_optimization_level(options, 2) -- performance

		const result = L.shaderc_compile_into_spv(
			compiler,
			arena:cstring(source),
			#source,
			kind,
			arena:cstring(name or "shader"),
			arena:cstring("main"),
			options
		)

		local out: buffer? = nil
		local err: string? = nil
		if L.shaderc_result_get_compilation_status(result) == 0 then
			const len = L.shaderc_result_get_length(result)
			const bytes = L.shaderc_result_get_bytes(result)
			const data = buffer.create(len)
			for i = 0, len // 4 - 1 do
				buffer.writeu32(data, i * 4, bytes:readu32(i * 4))
			end
			out = data
		else
			const msg = L.shaderc_result_get_error_message(result)
			local n = 0
			while n < 65536 and msg:readu8(n) ~= 0 do
				n += 1
			end
			const raw = buffer.create(n)
			for i = 0, n - 1 do
				buffer.writeu8(raw, i, msg:readu8(i))
			end
			err = `shader: {name or "shader"} failed to compile:\n` .. buffer.tostring(raw)
		end

		L.shaderc_result_release(result)
		L.shaderc_compile_options_release(options)
		L.shaderc_compiler_release(compiler)
		return out, err
	end)
end

const function extension(path: string): string
	return string.lower(string.match(path, "%.([%w]+)$") or "")
end

-- Replaces `#include "file"` lines with the file's text (relative to the including file; GLSL has no include support of its own).
-- Every file read is appended to `deps` (the cache is stale when any of them is newer).
const function expand(path: string, deps: { string }, depth: number): string
	if depth > 8 then
		error(`shader: #include nesting too deep at {path}`, 0)
	end
	table.insert(deps, path)
	const source = zune.fs.readFileSync(path) :: string
	const dir = zune.fs.path.dirname(path) or "."
	const out: { string } = {}
	for line in string.gmatch(source .. "\n", "([^\n]*)\n") do
		const name = string.match(line, '^%s*#include%s+"([^"]+)"%s*$')
		if name then
			table.insert(out, expand(zune.fs.path.join(dir, name), deps, depth + 1))
		else
			table.insert(out, line)
		end
	end
	return table.concat(out, "\n")
end

-- Same as expand, for text that is in memory: the included files come from `includes` (file name -> buffer | string).
const function expandMemory(source: string, includes: { [string]: any }, depth: number, label: string): string
	if depth > 8 then
		error(`shader: #include nesting too deep at {label}`, 0)
	end
	const out: { string } = {}
	for line in string.gmatch(source .. "\n", "([^\n]*)\n") do
		const name = string.match(line, '^%s*#include%s+"([^"]+)"%s*$')
		if name then
			const key = string.match(name, "([^/\\]+)$") or name
			const included = includes[key]
			if included == nil then
				error(
					`shader: {label} includes "{name}", which is not among the embedded files (add "{key}" to shadersBuffers)`,
					0
				)
			end
			table.insert(
				out,
				expandMemory(
					if type(included) == "buffer" then buffer.tostring(included) else included,
					includes,
					depth + 1,
					key
				)
			)
		else
			table.insert(out, line)
		end
	end
	return table.concat(out, "\n")
end

-- Reads a shader file and returns SPIR-V as a buffer. Raises an error with the compiler output when it fails.
-- options: stage (for .glsl or unusual extensions), cache (write/use "<path>.spv"),
--   for a buffer: includes (file name -> buffer | string, makes `#include` lines work) and name (for error messages)
const function load(
	path: string | buffer,
	options: { stage: string?, cache: boolean?, includes: { [string]: any }?, name: string? }?
): buffer
	const o = options or {}
	if type(path) == "buffer" then
		-- bytes of a shader file: SPIR-V is returned as is, GLSL text is compiled (options.stage is required; #include lines work only with options.includes)
		if buffer.len(path) >= 4 and buffer.readu32(path, 0) == 0x07230203 then
			return path
		end
		if not o.stage then
			error(`shader: a GLSL buffer needs options.stage ("vert" | "frag")`, 2)
		end
		const label = o.name or "<buffer>"
		const text = buffer.tostring(path)
		const out, err =
			compile(if o.includes ~= nil then expandMemory(text, o.includes, 0, label) else text, o.stage, label)
		if not out then
			error(err or "shader: compilation failed", 2)
		end
		return out
	end
	const ext = extension(path)
	if ext == "spv" then
		return zune.fs.readFileSync(path, true) :: buffer
	end
	const stage = o.stage or STAGE_OF_EXT[ext]
	if not stage then
		error(`shader: cannot tell the stage of "{path}" - use .vert/.frag/.spv or pass options.stage`, 2)
	end

	const deps: { string } = {}
	const source = expand(path, deps, 0)

	const cachePath = path .. ".spv"
	if o.cache then
		const okC, cacheStat: any = pcall(zune.fs.metadata, cachePath)
		if okC then
			local fresh = true
			for _, dep in deps do
				const okD, depStat: any = pcall(zune.fs.metadata, dep)
				if not okD or depStat.modified_at > cacheStat.modified_at then
					fresh = false
					break
				end
			end
			if fresh then
				return zune.fs.readFileSync(cachePath, true) :: buffer
			end
		end
	end

	const spirv, err = compile(source, stage, path)
	if not spirv then
		error(err or "shader: compilation failed", 2)
	end
	if o.cache then
		pcall(zune.fs.writeFileSync, cachePath, spirv)
	end
	return spirv
end

const shader = {
	available = available,
	compile = compile,
	load = load,
	expand = expand, -- (path, deps, depth) -> text with every `#include` resolved (the OpenGL backend compiles text, see renderer/gl/translate.luau)
	expandMemory = expandMemory, -- (source, includes, depth, label) -> the same for text in memory
	setLibraryPath = function(path: string?)
		libraryPath = path
		lib = nil
	end,
}

return shader
