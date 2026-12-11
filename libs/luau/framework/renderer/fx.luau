--[[
	fx.luau - effect shaders ("shaders" / "viewShaders" props): GLSL parsing, settings layout, pipeline cache.

	An effect is a GLSL file that defines ONE function (no #version, no main, no uniforms of your own):

		#pragma setting float intensity 0.5          // settings: type name default...
		#pragma setting color tint 1 0.8 0.6 1
		vec4 effect(vec2 uv) {                        // uv: 0..1 over the whole window, (0,0) = top-left
			return source(uv) * vec4(tint.rgb, 1.0) * intensity;
		}

	Provided to the shader:
		source(uv)    the element drawn so far (or the previous effect's output). PREMULTIPLIED alpha. Return premultiplied rgba too.
		previous(uv)  this effect's own output of the previous frame (premultiplied; transparent at first). Only costs memory if you use it.
		original(uv)  the element as it was drawn, before the first effect (the same image for every effect of the chain), for effects that run in several passes.
		sourceSize()  vec2, size in pixels of the image source() reads    originalSize()  the same for original() (they differ from `resolution` when passes run at different `resolution`s)
		resolution    vec2, size in pixels of the image this pass draws (the window's, unless the `resolution` key below lowers it)
		time          float, seconds (sum of the dt given to gui:update)   dt  float
		mouse         vec2, mouse position in pixels of that image (scaled with it)   frame int, frame counter   pixelSize vec2 = 1 / resolution
		<settings>    every `#pragma setting` is a variable of that name

	Setting types: float, int, bool, vec2, vec3, vec4, color (= vec4). Defaults follow the name (vecN: N numbers; bool: 0/1/true/false).
	An effect file can also come from memory: the key of `shaders` may be a buffer holding the file's text (cached by buffer, so keep one buffer).
	Values from Lua: number | boolean | { x, y, z, w } (arrays), e.g. shaders = { ["datamosh.glsl"] = { blockSize = 24 } }.
	Reserved keys in the settings table: enabled (false = skip), order (number, default 0; effects run by order, then by file name),
	resolution (see below).

	resolution: the size this effect works at, to save GPU time on weak machines. It is a CAP, never a target: the effect is never run above the window's size.
	  resolution = 0.5            a scale factor: half the window's width and height
	  resolution = { 1280, 720 }  a box: the window is scaled down (keeping its aspect ratio) until it fits inside it, so a 3840x2160 window is worked at 1280x720
	                              and a 1280x720 or smaller window at its own size. { 720, 720 } on a 16:9 window gives 720 x 405.
	  resolution = false | 1      the window's size (the default). The effect reads source() / original() with the normal texture filter and its result is
	                              stretched back over the window when it is drawn, so lowering it makes soft (and, for effects that need sharp pixels, blurry) output.
	An effect without a `resolution` works at the size of the layer it belongs to (the window's, unless that layer has a resolution of its own, as the highlight and
	the ambient occlusion layers can). Time-dependent shaders (previous()) keep one history image of the size they run at.
	All settings together must fit 96 bytes (std430 layout; vec3 takes 16).
]]

const shaderLoader = require("./shader")

const M = {}

-- A buffer key (the bytes of an effect file) gets a stable label for sorting, history keys and messages.
const bufferLabels: { [buffer]: string } = setmetatable({}, { __mode = "k" }) :: any
local bufferCount = 0
const function labelOf(path: string | buffer): string
	if type(path) == "string" then
		return path
	end
	local label = bufferLabels[path]
	if not label then
		bufferCount += 1
		label = `<buffer {bufferCount}>`
		bufferLabels[path] = label
	end
	return label
end

const TYPES: { [string]: { n: number, size: number, align: number, glsl: string } } = {
	float = { n = 1, size = 4, align = 4, glsl = "float" },
	int = { n = 1, size = 4, align = 4, glsl = "int" },
	bool = { n = 1, size = 4, align = 4, glsl = "uint" },
	vec2 = { n = 2, size = 8, align = 8, glsl = "vec2" },
	vec3 = { n = 3, size = 12, align = 16, glsl = "vec3" },
	vec4 = { n = 4, size = 16, align = 16, glsl = "vec4" },
	color = { n = 4, size = 16, align = 16, glsl = "vec4" },
}

const RESERVED = { enabled = true, order = true, resolution = true }
const TAKEN = {
	resolution = true, time = true, dt = true, mouse = true, frame = true, pixelSize = true,
	source = true, previous = true, original = true, effect = true, main = true, fx = true, sourceSize = true, originalSize = true,
}

M.PUSH_SIZE = 128
const SETTINGS_START = 32 -- builtins: resolution @0, time @8, dt @12, mouse @16, frame @24

const function parseValue(kind: string, tokens: { string }, first: number, where: string): any
	const t = TYPES[kind]
	if kind == "bool" then
		const tok = tokens[first]
		return tok == "1" or tok == "true"
	end
	const list = {}
	for i = 1, t.n do
		const tok = tokens[first + i - 1]
		const n = if tok then tonumber(tok) else nil
		if tok ~= nil and n == nil then
			error(`{where}: default "{tok}" is not a number`, 0)
		end
		list[i] = n or (if kind == "color" and i == 4 then 1 else 0)
	end
	if t.n == 1 then
		return list[1]
	end
	return list
end

-- Returns { settings = {{ name, kind, default, offset }}, body = text for the compiler, usesPrevious }
function M.parse(source: string, where: string): any
	const settings: { any } = {}
	const seen: { [string]: boolean } = {}
	const out: { string } = {}
	local usesShadow = false
	for _, line in string.split(source, "\n") do
		if string.match(line, "^%s*#pragma%s+shadow%s*$") then
			usesShadow = true -- the effect reads the sun's shadow maps (set 3, see SHADOW_BLOCK); only made for the volumetric light (Renderer:drawVolumetric)
			table.insert(out, "")
			continue
		end
		local pragma = string.match(line, "^%s*#pragma%s+setting%s+(.-)%s*$")
		if pragma then
			pragma = string.gsub(pragma, "//.*$", "")
			const tokens = {}
			for tok in string.gmatch(pragma, "%S+") do
				table.insert(tokens, tok)
			end
			const kind, name = tokens[1], tokens[2]
			if not kind or not TYPES[kind] then
				error(`{where}: unknown setting type "{tostring(kind)}" (float int bool vec2 vec3 vec4 color)`, 0)
			end
			if not name or not string.match(name, "^[%a_][%w_]*$") or TAKEN[name] or RESERVED[name] or seen[name] then
				error(`{where}: bad or reserved setting name "{tostring(name)}"`, 0)
			end
			seen[name] = true
			table.insert(settings, { name = name, kind = kind, default = parseValue(kind, tokens, 3, `{where} ({name})`) })
			table.insert(out, "")
		elseif string.match(line, "^%s*#version") then
			table.insert(out, "")
		else
			table.insert(out, line)
		end
	end
	local offset = SETTINGS_START
	for _, s in settings do
		const t = TYPES[s.kind]
		offset = math.ceil(offset / t.align) * t.align
		s.offset = offset
		offset += t.size
	end
	if offset > M.PUSH_SIZE then
		error(`{where}: settings need {offset - SETTINGS_START} bytes, the limit is {M.PUSH_SIZE - SETTINGS_START}`, 0)
	end
	const body = table.concat(out, "\n")
	return { settings = settings, body = body, usesPrevious = string.find(body, "previous%s*%(") ~= nil, usesShadow = usesShadow }
end

-- `#pragma shadow`: the sun and its shadow maps of the draw, the block of shaders/shadow.glsl (keep both in step) in set 3 instead of 5. The mat4s map the space of the
-- effect's own choosing to the clip space of the maps (Renderer:drawVolumetric passes view space).
const SHADOW_BLOCK = table.concat({
	"layout(set = 3, binding = 0, std140) uniform ShadowBlock { mat4 dyn; mat4 baked; vec4 sunColor; vec4 ambient; vec4 params; vec4 params2; vec4 params3; vec4 params4; vec4 params5; } sh;",
	"layout(set = 3, binding = 1) uniform sampler2D shadowDynTex;",
	"layout(set = 3, binding = 2) uniform sampler2D shadowBakedTex;",
}, "\n")

const function prologue(settings: { any }, usesShadow: boolean): string
	const members, defines = {}, {}
	for _, s in settings do
		const t = TYPES[s.kind]
		table.insert(members, `{t.glsl} u_{s.name};`)
		table.insert(defines, if s.kind == "bool" then `#define {s.name} (fx.u_{s.name} != 0u)` else `#define {s.name} fx.u_{s.name}`)
	end
	return table.concat({
		"#version 450",
		"layout(set = 0, binding = 0) uniform sampler2D u_source;",
		"layout(set = 1, binding = 0) uniform sampler2D u_previous;",
		"layout(set = 2, binding = 0) uniform sampler2D u_original;",
		"layout(push_constant) uniform FX { vec2 u_resolution; float u_time; float u_dt; vec2 u_mouse; uint u_frame; float u_pad0; "
			.. table.concat(members, " ") .. " } fx;",
		if usesShadow then SHADOW_BLOCK else "",
		"layout(location = 0) in vec2 vUV;",
		"layout(location = 0) out vec4 outColor;",
		"#define resolution fx.u_resolution",
		"#define time fx.u_time",
		"#define dt fx.u_dt",
		"#define mouse fx.u_mouse",
		"#define frame int(fx.u_frame)",
		"#define pixelSize (1.0 / fx.u_resolution)",
		table.concat(defines, "\n"),
		"vec4 source(vec2 uv) { return texture(u_source, uv); }",
		"vec4 previous(vec2 uv) { return texture(u_previous, uv); }",
		"vec4 original(vec2 uv) { return texture(u_original, uv); }",
		"vec2 sourceSize() { return vec2(textureSize(u_source, 0)); }",
		"vec2 originalSize() { return vec2(textureSize(u_original, 0)); }",
		"vec4 effect(vec2 uv);",
		"void main() { outColor = effect(vUV); }",
		"#line 1",
		"",
	}, "\n")
end

-- Checks a `resolution` value (nil | false | number | { width, height }); errors with a message that names where it was found.
function M.checkResolution(v: any, where: string)
	if v == nil or v == false then
		return
	end
	if type(v) == "number" then
		if not (v > 0) then
			error(where .. ": resolution = " .. tostring(v) .. " must be above 0 (a scale factor, e.g. 0.5), or a box { width, height }", 0)
		end
		return
	end
	if type(v) == "table" and type(v[1]) == "number" and type(v[2]) == "number" and v[1] > 0 and v[2] > 0 then
		return
	end
	error(where .. ": resolution must be a number above 0 (scale factor), { width, height } (a box in pixels) or false", 0)
end

--[[
	The size (in pixels) a pass works at for a `resolution` value and the window size W x H: never above the window's. A number is a scale factor; a box { bw, bh } is
	the biggest scale (same on both axes, so the aspect ratio is kept) that fits inside it. nil / false = the window's size.
]]
function M.workSize(spec: any, W: number, H: number): (number, number)
	if spec == nil or spec == false then
		return W, H
	end
	local s = 1.0
	if type(spec) == "number" then
		s = spec
	elseif type(spec) == "table" then
		s = math.min(spec[1] / math.max(W, 1), spec[2] / math.max(H, 1))
	end
	if s >= 1 then
		return W, H
	end
	return math.max(1, math.floor(W * s + 0.5)), math.max(1, math.floor(H * s + 0.5))
end

-- Finds, compiles and caches an effect file. Search: the path as given, then each folder in renderer.fxDirs.
function M.load(renderer: any, path: string | buffer): any
	const cached = renderer.fxCache[path]
	if cached then
		return cached
	end
	local text: string? = nil
	local found: string = labelOf(path)
	const candidates: { string } = {}
	if type(path) == "buffer" then
		text = buffer.tostring(path) -- the bytes of an effect file
	elseif renderer.embedFiles ~= nil then
		-- embedMode: no folders, the file is one of the embedded buffers (found by its file name)
		const name = string.match(path, "([^/\\]+)$") or path
		const data = renderer.embedFiles[name]
		if data == nil then
			error(`vkui shaders: effect shader "{path}" is not embedded (embedMode: add "{name}" to shadersBuffers)`, 0)
		end
		text, found = if type(data) == "buffer" then buffer.tostring(data) else data, name
	else
		table.insert(candidates, path)
		for _, dir in renderer.fxDirs do
			table.insert(candidates, zune.fs.path.join(dir, path))
		end
	end
	for _, candidate in candidates do
		const ok, data = pcall(function()
			return zune.fs.readFileSync(candidate, false)
		end)
		if ok and type(data) == "string" then
			text, found = data, candidate
			break
		end
	end
	if not text then
		error(`vkui shaders: cannot find effect shader "{path}" (looked in: {table.concat(candidates, ", ")})`, 0)
	end
	const parsed = M.parse(text, found)
	const source = prologue(parsed.settings, parsed.usesShadow) .. parsed.body
	const ok, pipeline = pcall(renderer._compileEffect, renderer, source, found) -- the renderer turns the GLSL into its pipeline (SPIR-V for Vulkan, a linked program for OpenGL)
	if not ok then
		error(`vkui shaders: {tostring(pipeline)}`, 0)
	end
	const entry = {
		path = found, settings = parsed.settings, usesPrevious = parsed.usesPrevious, usesShadow = parsed.usesShadow, byName = {},
		pipeline = pipeline, warned = {},
	}
	for _, s in parsed.settings do
		entry.byName[s.name] = s
	end
	renderer.fxCache[path] = entry
	return entry
end

-- shaders: { [file] = { setting = value, enabled = bool?, order = number?, resolution = number | { w, h } | false | nil } } -> ordered list { { fx = entry, values = table } }
function M.build(renderer: any, shaders: any): { any }
	const list: { any } = {}
	if type(shaders) ~= "table" then
		return list
	end
	for path, values in shaders do
		if type(path) ~= "string" and type(path) ~= "buffer" then
			error("vkui shaders: keys must be effect file names (or buffers holding an effect file), e.g. shaders = { [\"datamosh.glsl\"] = { ... } }", 0)
		end
		const settings = if type(values) == "table" then values else {}
		if values ~= false and settings.enabled ~= false then
			M.checkResolution(settings.resolution, `vkui shaders: "{labelOf(path)}"`)
			table.insert(list, { path = labelOf(path), order = settings.order or 0, values = settings, fx = M.load(renderer, path), resolution = settings.resolution })
		end
	end
	table.sort(list, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return a.path < b.path
	end)
	return list
end

-- Writes the settings of one effect into the push-constant buffer (builtins are written by the renderer).
function M.pack(buf: buffer, entry: any, values: { [string]: any })
	for key in values do
		if not entry.byName[key] and not RESERVED[key] and not entry.warned[key] then
			entry.warned[key] = true
			warn(`vkui shaders: "{entry.path}" has no setting "{tostring(key)}"`)
		end
	end
	for _, s in entry.settings do
		local v = values[s.name]
		if v == nil then
			v = s.default
		end
		const off = s.offset
		if s.kind == "float" then
			buffer.writef32(buf, off, tonumber(v) or s.default)
		elseif s.kind == "int" then
			buffer.writei32(buf, off, math.floor(tonumber(v) or s.default))
		elseif s.kind == "bool" then
			buffer.writeu32(buf, off, if v == true or v == 1 then 1 else 0)
		else
			const n = TYPES[s.kind].n
			const d = s.default
			for i = 1, n do
				const c = if type(v) == "table" then v[i] else nil
				buffer.writef32(buf, off + (i - 1) * 4, c or d[i])
			end
		end
	end
end

return M
