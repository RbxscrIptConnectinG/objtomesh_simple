--[[
	renderer/gl/programs.luau - the OpenGL backend's shaders: GLSL text of the stock files (or the embedded / overridden ones), translation (translate.luau), programs, and the pipeline tables.

	A "pipeline" here is a table { program, blend = "alpha" | "premult" | nil, depth = boolean, colorWrite = boolean?, cull = boolean?, offset = boolean? }; the replay applies
	its state with Renderer:_bindPipeline. The OpenGL backend compiles GLSL itself, so the stock shaders, the `shaders` overrides and `shadersBuffers` must be GLSL text (not SPIR-V).
]]

const glapi = require("./glapi")
const translate = require("./translate")
const shaderLoader = require("../shader")
const GL = glapi.C
const ffi = zune.ffi

const SHADER_FILES: { [string]: string } = require("../../configs/shaders")

-- The texture unit of every sampler, by "set:binding" of its declaration (the Vulkan descriptor layout): the model sets 0..4 are the base colour, normal, roughness, metalness and
-- occlusion maps, set 5 is the sun block (the shadow maps and the lightmap), 6 the ambient occlusion image. The effect shaders use sets 0..2 (source, previous, original) and
-- set 3 for the shadow maps, which sit on the same units as in the model shaders.
const UNITS: { [string]: number } = {
	["0:0"] = 0,
	["1:0"] = 1,
	["2:0"] = 2,
	["3:0"] = 3,
	["4:0"] = 4,
	["5:1"] = 5,
	["5:2"] = 6,
	["5:3"] = 7,
	["5:4"] = 8,
	["6:0"] = 9,
	["3:1"] = 5,
	["3:2"] = 6,
}

-- Uniform block binding points: the push constants of the vertex stage = 0, of the fragment stage = 1; the named blocks:
const POINTS: { [string]: number } = { ShadowBlock = 2, SkinPalette = 3 }

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

local function isSpirv(data: any): boolean
	return type(data) == "buffer" and buffer.len(data) >= 4 and buffer.readu32(data, 0) == 0x07230203
end

-- The GLSL of a stock shader (key of configs/shaders.luau, or an effect-side file name), `#include`s resolved.
function methods:_glslOf(key: string, file: string): string
	if self.shaderEmbed then
		const files: { [string]: any } = self.embedFiles or {}
		const stock: { [string]: any } = self.embedStock or {}
		const data = stock[key] or files[file] or files[key] or files[string.lower(key)] or files[(string.gsub(file, "%.", "_"))]
		if data == nil then
			error(`opengl: embedMode: shadersBuffers lacks "{file}"`, 0)
		end
		if isSpirv(data) then
			error(`opengl: shadersBuffers["{file}"] is SPIR-V: the OpenGL backend compiles GLSL text`, 0)
		end
		return shaderLoader.expandMemory(if type(data) == "buffer" then buffer.tostring(data) else data, files, 0, file)
	end
	const custom: { [string]: any } = self.shaderCustom or {}
	const entry = custom[key] or zune.fs.path.join(self.shaderDir, file)
	if type(entry) == "string" then
		if string.lower(string.match(entry, "%.(%w+)$") or "") == "spv" then
			error(`opengl: "{entry}" is SPIR-V: the OpenGL backend compiles GLSL text`, 0)
		end
		return shaderLoader.expand(entry, {}, 0)
	elseif type(entry) == "buffer" then
		if isSpirv(entry) then
			error(`opengl: the shader override "{key}" is SPIR-V: the OpenGL backend compiles GLSL text`, 0)
		end
		return shaderLoader.expandMemory(buffer.tostring(entry), self.embedFiles or {}, 0, file)
	end
	error(`opengl: cannot use the shader override "{key}"`, 0)
end

const function compileStage(self: any, stage: "vert" | "frag", text: string, label: string): (number, any)
	const gl = self.gl
	const out = translate.run(text, stage, self.glsl)
	const id = gl.glCreateShader(if stage == "vert" then GL.VERTEX_SHADER else GL.FRAGMENT_SHADER)
	ffi.scope(function(a)
		const src = a:cstring(out.text)
		const arr = a:alloc(8, 8)
		arr:writeptr(0, src)
		gl.glShaderSource(id, 1, arr, nil)
	end)
	gl.glCompileShader(id)
	gl.glGetShaderiv(id, GL.COMPILE_STATUS, self.out)
	if self.out:readu32(0) == 0 then
		const log = ffi.alloc(8192, 8)
		gl.glGetShaderInfoLog(id, 8192, self.out, log)
		const n = self.out:readu32(0)
		const msg = buffer.tostring(log:read(0, buffer.create(n), 0, n))
		gl.glDeleteShader(id)
		error(`{label} ({stage}): {msg}\n--- translated GLSL ---\n{out.text}`, 0)
	end
	return id, out
end

-- Compiles and links a program from two GLSL texts (Vulkan style, see translate.luau). Returns { id, pushBlocks = { { point, base, size } } }.
function methods:_program(vsText: string, fsText: string, label: string): any
	const gl = self.gl
	const vs, vout = compileStage(self, "vert", vsText, label)
	const ok, fs, fout = pcall(compileStage, self, "frag", fsText, label)
	if not ok then
		gl.glDeleteShader(vs)
		error(fs, 0)
	end
	const prog = gl.glCreateProgram()
	gl.glAttachShader(prog, vs)
	gl.glAttachShader(prog, fs)
	gl.glLinkProgram(prog)
	gl.glDeleteShader(vs)
	gl.glDeleteShader(fs)
	gl.glGetProgramiv(prog, GL.LINK_STATUS, self.out)
	if self.out:readu32(0) == 0 then
		const log = ffi.alloc(8192, 8)
		gl.glGetProgramInfoLog(prog, 8192, self.out, log)
		const n = self.out:readu32(0)
		const msg = buffer.tostring(log:read(0, buffer.create(n), 0, n))
		gl.glDeleteProgram(prog)
		error(`{label}: link failed: {msg}`, 0)
	end
	-- samplers -> units
	gl.glUseProgram(prog)
	self.st.program = prog
	for _, t in { vout, fout } do
		for _, s in t.samplers do
			const unit = UNITS[`{s.set}:{s.binding}`]
			if unit == nil then
				error(`{label}: sampler "{s.name}" (set {s.set}, binding {s.binding}) has no texture unit`, 0)
			end
			const loc = ffi.scope(function(a)
				return gl.glGetUniformLocation(prog, a:cstring(s.name))
			end)
			if loc >= 0 then
				gl.glUniform1i(loc, unit)
			end
		end
	end
	-- uniform blocks -> binding points (a push block is read from the CPU copy of the push constants)
	const pushBlocks: { any } = {}
	for stage, t in { vert = vout, frag = fout } do
		for _, b in t.blocks do
			const index = ffi.scope(function(a)
				return gl.glGetUniformBlockIndex(prog, a:cstring(b.glName))
			end)
			if index ~= GL.INVALID_INDEX then
				local point: number? = nil
				if b.kind == "push" then
					point = if stage == "vert" then 0 else 1
				else
					point = POINTS[b.name]
				end
				if point == nil then
					error(`{label}: uniform block "{b.name}" has no binding point`, 0)
				end
				gl.glUniformBlockBinding(prog, index, point)
				if b.kind == "push" then
					gl.glGetActiveUniformBlockiv(prog, index, GL.UNIFORM_BLOCK_DATA_SIZE, self.out)
					table.insert(pushBlocks, { point = point, base = b.base, size = self.out:readu32(0) })
				end
			end
		end
	end
	const program = { id = prog, pushBlocks = pushBlocks, label = label }
	table.insert(self.programs, program)
	return program
end

-- A pipeline table (see the header).
function methods:_pipe(program: any, state: { [string]: any }?): any
	const p: any = table.clone(state or {})
	p.program = program
	return p
end

-- The pipeline of an effect: fx.vert + the effect's GLSL (the prologue of fx.luau + the file).
function methods:_compileEffect(source: string, label: string): any
	return self:_pipe(self:_program(self:_glslOf("fxVert", SHADER_FILES.fxVert), source, label))
end

-- Normalised names of shadersBuffers keys (same rules as the Vulkan renderer's embedMode).
const function normalizeKey(key: string): string
	return (string.lower((string.gsub(key, "[^%w]", ""))))
end

function methods:_createPipelines(overrides: any, options: any?)
	const embed = options ~= nil and options.embedMode == true
	self.embedFiles, self.embedStock = nil, nil
	if embed then
		if type(options.shadersBuffers) ~= "table" then
			error("opengl: embedMode needs shadersBuffers = { uiVert = <GLSL text>, ... }", 0)
		end
		const byKey: { [string]: string } = {}
		for name, file in SHADER_FILES do
			byKey[normalizeKey(name)] = name
			byKey[normalizeKey(file)] = name
		end
		const stock: { [string]: any } = {}
		const files: { [string]: any } = {}
		for key, value in options.shadersBuffers do
			const name = byKey[normalizeKey(key)]
			if name ~= nil then
				stock[name] = value
			else
				files[string.match(key, "([^/\\]+)$") or key] = value
			end
		end
		self.embedStock, self.embedFiles = stock, files
	end
	local shaders = overrides
	if type(overrides) == "table" and (overrides.libraryPath ~= nil or overrides.shaders ~= nil) then
		shaders = overrides.shaders -- (libraryPath is the shaderc library of the Vulkan renderer: not used here)
	end
	if embed and shaders ~= nil then
		warn("vkui: embedMode ignores the `shaders` folder / file overrides (use shadersBuffers)")
		shaders = nil
	end
	const dir = if type(shaders) == "string" then shaders else self:_defaultShaderDir()
	const custom: { [string]: any } = if type(shaders) == "table" then shaders else {}
	self.shaderDir, self.shaderCustom, self.shaderEmbed = dir, custom, embed
	self.fxDirs = {}
	if not embed then
		if self.effectDirOpt then
			table.insert(self.fxDirs, self.effectDirOpt)
		end
		table.insert(self.fxDirs, zune.fs.path.join(dir, "effects"))
		table.insert(self.fxDirs, zune.fs.path.join(dir, "glsl"))
		table.insert(self.fxDirs, zune.fs.path.join(dir, "addons", "effects"))
	end

	const function glsl(key: string): string
		return self:_glslOf(key, SHADER_FILES[key])
	end
	const uiVert = glsl("uiVert")
	const ui = self:_program(uiVert, glsl("uiFrag"), "ui")
	const uiDither = self:_program(uiVert, glsl("uiFragDither"), "ui_dither")
	self.uiPipeline = self:_pipe(ui, { blend = "alpha" })
	self.uiPipelineDither = self:_pipe(uiDither, {})
	self.fxCompositePipeline = self:_pipe(self:_program(glsl("fxVert"), glsl("fxComposite"), "fx_composite"), { blend = "premult" })

	const modelVert = glsl("modelVert")
	const model = self:_program(modelVert, glsl("modelFrag"), "model")
	const modelDither = self:_program(modelVert, glsl("modelFragDither"), "model_dither")
	self.modelPipeline = self:_pipe(model, { blend = "alpha", depth = true })
	self.modelPipelineCull = self:_pipe(model, { blend = "alpha", depth = true, cull = true })
	self.modelPipelineDither = self:_pipe(modelDither, { depth = true })
	self.modelPipelineDitherCull = self:_pipe(modelDither, { depth = true, cull = true })
	self.modelPipelineDepth = self:_pipe(model, { depth = true, colorWrite = false })
	self.modelPipelineDepthCull = self:_pipe(model, { depth = true, colorWrite = false, cull = true })
	const highlightVert = glsl("highlightVert")
	const mask = self:_program(highlightVert, glsl("highlightFrag"), "highlight")
	self.hlMaskPipeline = self:_pipe(mask, { depth = true })
	self.hlMaskPipelineCull = self:_pipe(mask, { depth = true, cull = true })
	const ao = self:_program(highlightVert, glsl("aoDepthFrag"), "ao_depth")
	self.aoPipeline = self:_pipe(ao, { depth = true })
	self.aoPipelineCull = self:_pipe(ao, { depth = true, cull = true })
	self:_createShadowPipeline()
end

-- Folder of the stock shader sources: "shaders" next to the renderer files.
function methods:_defaultShaderDir(): string
	const source = debug.info(1, "s")
	const dir = zune.fs.path.dirname((string.gsub(source, "^@", "")))
	-- this file is renderer/gl/programs.luau: the shaders are in renderer/shaders
	return zune.fs.path.join(if dir and dir ~= "" then dir else ".", "..", "shaders")
end

-- The pipeline that draws the skybox (Renderer:drawSky), made on the first use: (pipeline, nil).
function methods:_skyPipeline(): (any, any)
	if self.skyPipeline == nil then
		const p = self:_program(self:_glslOf("fxVert", SHADER_FILES.fxVert), self:_glslOf("skyFrag", "sky.frag"), "sky")
		self.skyPipeline = self:_pipe(p, {})
	end
	return self.skyPipeline, nil
end

-- What blurs the shadow maps (shadows.luau): the three fullscreen pipelines.
function methods:_shadowBlurObjects()
	if self.shadowBlurFormat ~= nil then
		return
	end
	self.shadowBlurFormat = GL.RGBA32F
	const vert = self:_glslOf("fxVert", SHADER_FILES.fxVert)
	self.shadowCovPipeline = self:_pipe(self:_program(vert, self:_glslOf("shadowCovFrag", "shadow_cov.frag"), "shadow_cov"), {})
	self.shadowBlurPipeline = self:_pipe(self:_program(vert, self:_glslOf("shadowBlurFrag", "shadow_blur.frag"), "shadow_blur"), {})
	self.shadowKawasePipeline = self:_pipe(self:_program(vert, self:_glslOf("shadowKawaseFrag", "shadow_kawase.frag"), "shadow_kawase"), {})
end

return {
	methods = methods,
}
