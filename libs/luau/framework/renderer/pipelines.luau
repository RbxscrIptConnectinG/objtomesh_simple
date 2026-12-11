--[[
	renderer/pipelines.luau - Render passes, shader modules and graphics pipelines.
]]

const vk = require("./vk")
const ffi = zune.ffi
const shaderLoader = require("./shader")
const fxLoader = require("./fx")
const C = vk.C

const rendererConfig = require("../configs/renderer")
const MODEL_STRIDE = rendererConfig.MODEL_STRIDE
const UI_STRIDE = rendererConfig.UI_STRIDE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

--------------------------------------------------------------------------
-- Render pass + pipelines
--------------------------------------------------------------------------

-- Three compatible-where-needed passes: the swapchain pass, an offscreen pass with the same attachments (layers; ends in
-- SHADER_READ_ONLY so the result can be sampled) and a colour-only pass for the effect shaders.
function methods:_makePass(colorFinal: number, depth: boolean): any
	return ffi.scope(function(a)
		const descs: { { [string]: number } } = {
			{ format = self.format, samples = 1, loadOp = 1, storeOp = 0, stencilLoadOp = 2, stencilStoreOp = 1,
			  initialLayout = C.LAYOUT_UNDEFINED, finalLayout = colorFinal },
		}
		if depth then
			table.insert(descs, { format = self.depthFormat, samples = 1, loadOp = 1, storeOp = 1, stencilLoadOp = if self.hasStencil then 1 else 2, stencilStoreOp = 1,
				initialLayout = C.LAYOUT_UNDEFINED, finalLayout = C.LAYOUT_DEPTH_ATTACHMENT })
		end
		const attachments = vk.newArray("VkAttachmentDescription", descs, a)
		const colorRef = vk.new("VkAttachmentReference", { attachment = 0, layout = C.LAYOUT_COLOR_ATTACHMENT }, a)
		const sub: { [string]: any } = { pipelineBindPoint = 0, colorAttachmentCount = 1, pColorAttachments = colorRef }
		if depth then
			sub.pDepthStencilAttachment = vk.new("VkAttachmentReference", { attachment = 1, layout = C.LAYOUT_DEPTH_ATTACHMENT }, a)
		end
		const subpass = vk.new("VkSubpassDescription", sub, a)
		const out = C.STAGE_COLOR_ATTACHMENT_OUTPUT
		const early = C.STAGE_EARLY_FRAGMENT_TESTS
		const deps = vk.newArray("VkSubpassDependency", {
			-- before: wait for earlier uses of the images (previous passes, shaders still reading them), make them writable
			{ srcSubpass = C.SUBPASS_EXTERNAL, dstSubpass = 0, srcStageMask = out + early + 0x200 + C.STAGE_FRAGMENT_SHADER, dstStageMask = out + early,
			  srcAccessMask = C.ACCESS_COLOR_WRITE + C.ACCESS_DEPTH_WRITE, dstAccessMask = C.ACCESS_COLOR_WRITE + C.ACCESS_DEPTH_WRITE },
			-- after: the colour result may be sampled by later fragment shaders
			{ srcSubpass = 0, dstSubpass = C.SUBPASS_EXTERNAL, srcStageMask = out, dstStageMask = C.STAGE_FRAGMENT_SHADER,
			  srcAccessMask = C.ACCESS_COLOR_WRITE, dstAccessMask = C.ACCESS_SHADER_READ },
		}, a)
		const pass = self:_create("vkCreateRenderPass", vk.new("VkRenderPassCreateInfo", {
			sType = C.ST_RENDER_PASS_CREATE_INFO, attachmentCount = #descs, pAttachments = attachments,
			subpassCount = 1, pSubpasses = subpass, dependencyCount = 2, pDependencies = deps,
		}, a))
		return pass
	end)
end

function methods:_createRenderPass()
	self.renderPass = self:_makePass(C.LAYOUT_PRESENT_SRC, true)
	self.layerPass = self:_makePass(C.LAYOUT_SHADER_READ_ONLY, true)
	self.fxPass = self:_makePass(C.LAYOUT_SHADER_READ_ONLY, false)
	self.shadowPass = self:_makeShadowPass() -- depth only, see shadows.luau
end

function methods:_shaderModule(code: any): any
	return ffi.scope(function(a)
		local mem, size
		if type(code) == "buffer" then
			size = buffer.len(code)
			mem = a:alloc(size, 8)
			mem:write(0, code, 0, size)
		else
			size = #code * 4
			mem = a:alloc(size, 4)
			for i, word in code do
				mem:writeu32((i - 1) * 4, word)
			end
		end
		const module = self:_create("vkCreateShaderModule", vk.new("VkShaderModuleCreateInfo", {
			sType = C.ST_SHADER_MODULE_CREATE_INFO, codeSize = size, pCode = mem,
		}, a))
		return module
	end)
end

function methods:_createPipeline(vs: any, fs: any, layout: any, stride: number, attrs: { { [string]: number } }, blend: boolean, depth: boolean, cullMode: number?, depthStencil: { [string]: number }?, colorMask: number?): any
	return ffi.scope(function(a)
		const L = self.L
		const entry = a:cstring("main")
		const stages = vk.newArray("VkPipelineShaderStageCreateInfo", {
			{ sType = C.ST_PIPELINE_SHADER_STAGE, stage = C.SHADER_VERTEX, module = vs, pName = entry },
			{ sType = C.ST_PIPELINE_SHADER_STAGE, stage = C.SHADER_FRAGMENT, module = fs, pName = entry },
		}, a)
		const bindingDesc = vk.new("VkVertexInputBindingDescription", { binding = 0, stride = stride, inputRate = 0 }, a)
		const attrDescs = vk.newArray("VkVertexInputAttributeDescription", attrs, a)
		const vertexInput = vk.new("VkPipelineVertexInputStateCreateInfo", {
			sType = C.ST_PIPELINE_VERTEX_INPUT, vertexBindingDescriptionCount = 1, pVertexBindingDescriptions = bindingDesc,
			vertexAttributeDescriptionCount = #attrs, pVertexAttributeDescriptions = attrDescs,
		}, a)
		const assembly = vk.new("VkPipelineInputAssemblyStateCreateInfo", { sType = C.ST_PIPELINE_INPUT_ASSEMBLY, topology = 3 }, a)
		const viewport = vk.new("VkPipelineViewportStateCreateInfo", { sType = C.ST_PIPELINE_VIEWPORT, viewportCount = 1, scissorCount = 1 }, a)
		const rasterFields: { [string]: number } = {
			sType = C.ST_PIPELINE_RASTERIZATION, polygonMode = 0, cullMode = cullMode or 0, frontFace = 0, lineWidth = 1.0, -- frontFace 0 = counter-clockwise
		}
		const overrides: { [string]: number } = depthStencil or {}
		for k, v in overrides do -- depthBias* entries of the override table belong to the rasterizer state
			if string.sub(k, 1, 9) == "depthBias" then
				rasterFields[k] = v
			end
		end
		const raster = vk.new("VkPipelineRasterizationStateCreateInfo", rasterFields, a)
		const ms = vk.new("VkPipelineMultisampleStateCreateInfo", { sType = C.ST_PIPELINE_MULTISAMPLE, rasterizationSamples = 1 }, a)
		const dsFields: { [string]: number } = {
			sType = C.ST_PIPELINE_DEPTH_STENCIL, depthTestEnable = if depth then 1 else 0,
			depthWriteEnable = if depth then 1 else 0, depthCompareOp = 1, maxDepthBounds = 1.0,
		}
		for k, v in overrides do -- overrides: depth compare op, stencil state (f0..f6 = front, b0..b6 = back)
			if string.sub(k, 1, 9) ~= "depthBias" then
				dsFields[k] = v
			end
		end
		const ds = vk.new("VkPipelineDepthStencilStateCreateInfo", dsFields, a)
		const att = vk.new("VkPipelineColorBlendAttachmentState", if blend then {
			blendEnable = 1, srcColorBlendFactor = 6, dstColorBlendFactor = 7, colorBlendOp = 0,
			srcAlphaBlendFactor = 1, dstAlphaBlendFactor = 7, alphaBlendOp = 0, colorWriteMask = 15,
		} else { blendEnable = 0, colorWriteMask = colorMask or 15 }, a)
		const cb = vk.new("VkPipelineColorBlendStateCreateInfo", { sType = C.ST_PIPELINE_COLOR_BLEND, attachmentCount = 1, pAttachments = att }, a)
		const dyn = vk.new("VkPipelineDynamicStateCreateInfo", {
			sType = C.ST_PIPELINE_DYNAMIC, dynamicStateCount = 2, pDynamicStates = vk.u32Array({ 0, 1 }, a), -- VIEWPORT, SCISSOR
		}, a)
		const info = vk.new("VkGraphicsPipelineCreateInfo", {
			sType = C.ST_GRAPHICS_PIPELINE_CREATE_INFO, stageCount = 2, pStages = stages, pVertexInputState = vertexInput,
			pInputAssemblyState = assembly, pViewportState = viewport, pRasterizationState = raster, pMultisampleState = ms,
			pDepthStencilState = ds, pColorBlendState = cb, pDynamicState = dyn, layout = layout, renderPass = self.renderPass,
			subpass = 0, basePipelineIndex = -1,
		}, a)
		vk.check(L.vkCreateGraphicsPipelines(self.dev, nil, 1, info, nil, self.out), "vkCreateGraphicsPipelines")
		const pipeline = self.out:readptr(0)
		return pipeline
	end)
end

-- Full-screen-triangle pipeline without vertex input (effects and layer compositing). premult: blend with ONE, ONE_MINUS_SRC_ALPHA;
-- withDepth: the pass has a depth attachment (depth test off).
function methods:_createFxPipeline(vs: any, fs: any, layout: any, pass: any, premult: boolean, withDepth: boolean): any
	return ffi.scope(function(a)
		const entry = a:cstring("main")
		const stages = vk.newArray("VkPipelineShaderStageCreateInfo", {
			{ sType = C.ST_PIPELINE_SHADER_STAGE, stage = C.SHADER_VERTEX, module = vs, pName = entry },
			{ sType = C.ST_PIPELINE_SHADER_STAGE, stage = C.SHADER_FRAGMENT, module = fs, pName = entry },
		}, a)
		const vertexInput = vk.new("VkPipelineVertexInputStateCreateInfo", { sType = C.ST_PIPELINE_VERTEX_INPUT }, a)
		const assembly = vk.new("VkPipelineInputAssemblyStateCreateInfo", { sType = C.ST_PIPELINE_INPUT_ASSEMBLY, topology = 3 }, a)
		const viewport = vk.new("VkPipelineViewportStateCreateInfo", { sType = C.ST_PIPELINE_VIEWPORT, viewportCount = 1, scissorCount = 1 }, a)
		const raster = vk.new("VkPipelineRasterizationStateCreateInfo", { sType = C.ST_PIPELINE_RASTERIZATION, polygonMode = 0, cullMode = 0, frontFace = 0, lineWidth = 1.0 }, a)
		const ms = vk.new("VkPipelineMultisampleStateCreateInfo", { sType = C.ST_PIPELINE_MULTISAMPLE, rasterizationSamples = 1 }, a)
		const att = vk.new("VkPipelineColorBlendAttachmentState", if premult then {
			blendEnable = 1, srcColorBlendFactor = 1, dstColorBlendFactor = 7, colorBlendOp = 0,
			srcAlphaBlendFactor = 1, dstAlphaBlendFactor = 7, alphaBlendOp = 0, colorWriteMask = 15,
		} else { blendEnable = 0, colorWriteMask = 15 }, a)
		const cb = vk.new("VkPipelineColorBlendStateCreateInfo", { sType = C.ST_PIPELINE_COLOR_BLEND, attachmentCount = 1, pAttachments = att }, a)
		const dyn = vk.new("VkPipelineDynamicStateCreateInfo", {
			sType = C.ST_PIPELINE_DYNAMIC, dynamicStateCount = 2, pDynamicStates = vk.u32Array({ 0, 1 }, a),
		}, a)
		const fields: { [string]: any } = {
			sType = C.ST_GRAPHICS_PIPELINE_CREATE_INFO, stageCount = 2, pStages = stages, pVertexInputState = vertexInput,
			pInputAssemblyState = assembly, pViewportState = viewport, pRasterizationState = raster, pMultisampleState = ms,
			pColorBlendState = cb, pDynamicState = dyn, layout = layout, renderPass = pass, subpass = 0, basePipelineIndex = -1,
		}
		if withDepth then
			fields.pDepthStencilState = vk.new("VkPipelineDepthStencilStateCreateInfo", { sType = C.ST_PIPELINE_DEPTH_STENCIL, maxDepthBounds = 1.0 }, a)
		end
		vk.check(self.L.vkCreateGraphicsPipelines(self.dev, nil, 1, vk.new("VkGraphicsPipelineCreateInfo", fields, a), nil, self.out), "vkCreateGraphicsPipelines (effect)")
		const pipeline = self.out:readptr(0)
		return pipeline
	end)
end

-- The pipeline of an effect from its GLSL text (the prologue of fx.luau + the file); raises an error with the compiler output.
function methods:_compileEffect(source: string, label: string): any
	const spirv, err = shaderLoader.compile(source, "frag", label)
	if not spirv then
		error(err or "compilation failed", 0)
	end
	return self:_createEffectPipeline(spirv)
end

-- spirv: compiled fragment shader of an effect (see fx.luau)
function methods:_createEffectPipeline(spirv: any): any
	const fs = self:_shaderModule(spirv)
	const pipeline = self:_createFxPipeline(self.mods.fxVert, fs, self.fxLayout, self.fxPass, false, false)
	self.L.vkDestroyShaderModule(self.dev, fs, nil)
	return pipeline
end

const SHADER_FILES: { [string]: string } = require("../configs/shaders")

-- Folder of the stock shader sources: "shaders" next to this file (found through the module's own path).
const function defaultShaderDir(): string
	const source = debug.info(1, "s")
	const dir = zune.fs.path.dirname((string.gsub(source, "^@", "")))
	return zune.fs.path.join(if dir and dir ~= "" then dir else ".", "shaders")
end

-- Keys of `shadersBuffers` that name a stock shader: the name of configs/shaders.luau ("highlightVert"), in any capitalisation or spelling ("highlightvert", "highlight_vert")
-- or the stock file name ("highlight.vert"). Every other key is a file by its name ("material.glsl", "ssao.glsl"): an `#include` target or an effect file.
const function normalizeKey(key: string): string
	return (string.lower((string.gsub(key, "[^%w]", ""))))
end
const STOCK_BY_KEY: { [string]: string } = {}
for name, file in SHADER_FILES do
	STOCK_BY_KEY[normalizeKey(name)] = name
	STOCK_BY_KEY[normalizeKey(file)] = name
end

-- shadersBuffers -> (stock: { [name]: buffer }, files: { [file name]: buffer | string }). Errors name every stock shader that is missing.
const function collectEmbedded(buffers: any): ({ [string]: buffer }, { [string]: any })
	if type(buffers) ~= "table" then
		error("vkui: embedMode needs shadersBuffers = { uiVert = <buffer>, ... } (GLSL text or SPIR-V of every stock shader)", 0)
	end
	const stock: { [string]: buffer } = {}
	const files: { [string]: any } = {}
	for key, value in buffers do
		if type(key) ~= "string" or (type(value) ~= "buffer" and type(value) ~= "string") then
			error(`vkui: shadersBuffers[{tostring(key)}] must be a buffer (or a string) with the shader file's bytes`, 0)
		end
		const name = STOCK_BY_KEY[normalizeKey(key)]
		if name ~= nil then
			stock[name] = if type(value) == "string" then buffer.fromstring(value) else value
		else
			files[string.match(key, "([^/\\]+)$") or key] = value
		end
	end
	const missing: { string } = {}
	for name in SHADER_FILES do
		if stock[name] == nil then
			table.insert(missing, name)
		end
	end
	if #missing > 0 then
		table.sort(missing)
		error(`vkui: embedMode: shadersBuffers lacks {table.concat(missing, ", ")}`, 0)
	end
	return stock, files
end

-- overrides: nil | "folder" holding the standard shader files | { [name]: "path" | buffer holding a .spv or GLSL text } (any subset; the rest come from the default folder)
--   or { libraryPath = ..., shaders = <either of the above> }
-- Shaders are GLSL (.vert / .frag, compiled by shader.luau) or precompiled .spv files.
-- With `options.embedMode` the stock shaders come from `options.shadersBuffers` instead (see collectEmbedded): no folder is read, no .spv is written, and the effect files
-- ("ssao.glsl", "outline.glsl", ...) are looked up by name in the same table (self.embedFiles, used by fx.luau). `overrides` then only matters for its libraryPath.
function methods:_createPipelines(overrides: any, options: any?)
	const embed = options ~= nil and options.embedMode == true
	local embedded: { [string]: buffer } = {}
	if embed then
		embedded, self.embedFiles = collectEmbedded(options.shadersBuffers)
	else
		self.embedFiles = nil
	end
	-- accepted: "folder" | { libraryPath = "shaderc library", shaders = "folder" | { name = "file" } } | { name = "file" } (per shader)
	local shaders = overrides
	if type(overrides) == "table" and (overrides.libraryPath ~= nil or overrides.shaders ~= nil) then
		if overrides.libraryPath then
			shaderLoader.setLibraryPath(overrides.libraryPath)
		end
		shaders = overrides.shaders
	end
	if embed and shaders ~= nil then
		warn("vkui: embedMode ignores the `shaders` folder / file overrides (use shadersBuffers)")
		shaders = nil
	end
	const dir = if type(shaders) == "string" then shaders else defaultShaderDir()
	const custom: { [string]: any } = if type(shaders) == "table" then shaders else {}
	self.shaderDir, self.shaderCustom, self.shaderEmbed = dir, custom, embed -- (the sky pipeline is made on first use, see _skyPipeline)
	const function code(name: string): any
		if embed then
			return shaderLoader.load(embedded[name], { stage = if string.find(name, "Vert") then "vert" else "frag", includes = self.embedFiles, name = SHADER_FILES[name] })
		end
		const entry = custom[name] or zune.fs.path.join(dir, SHADER_FILES[name])
		if type(entry) == "string" then
			return shaderLoader.load(entry, { cache = true })
		elseif type(entry) == "buffer" then
			return shaderLoader.load(entry, { stage = if string.find(name, "Vert") then "vert" else "frag" }) -- SPIR-V, or GLSL text
		end
		return entry
	end
	ffi.scope(function(a)
		self.mods = {
			uiVert = self:_shaderModule(code("uiVert")), uiFrag = self:_shaderModule(code("uiFrag")),
			modelVert = self:_shaderModule(code("modelVert")), modelFrag = self:_shaderModule(code("modelFrag")),
			modelFragDither = self:_shaderModule(code("modelFragDither")), uiFragDither = self:_shaderModule(code("uiFragDither")),
			highlightVert = self:_shaderModule(code("highlightVert")), highlightFrag = self:_shaderModule(code("highlightFrag")),
			aoDepthFrag = self:_shaderModule(code("aoDepthFrag")),
			fxVert = self:_shaderModule(code("fxVert")), fxComposite = self:_shaderModule(code("fxComposite")),
			shadowVert = self:_shaderModule(code("shadowVert")), shadowFrag = self:_shaderModule(code("shadowFrag")),
		}
		self.fxDirs = {}
		if not embed then
			if self.effectDirOpt then
				table.insert(self.fxDirs, self.effectDirOpt)
			end
			table.insert(self.fxDirs, zune.fs.path.join(dir, "effects"))
			-- the built-in outline.glsl (`outlineContent`) is found in any of these shader folders, wherever the shader root is laid out
			table.insert(self.fxDirs, zune.fs.path.join(dir, "glsl"))
			table.insert(self.fxDirs, zune.fs.path.join(dir, "addons", "effects"))
		end

		self.uiLayout = self:_create("vkCreatePipelineLayout", vk.new("VkPipelineLayoutCreateInfo", {
			sType = C.ST_PIPELINE_LAYOUT_CREATE_INFO, setLayoutCount = 1, pSetLayouts = vk.ptrArray({ self.dsl }, a),
			pushConstantRangeCount = 2, -- vertex: screen scale (8 bytes); fragment: interpolation mode (4 bytes)
			pPushConstantRanges = vk.newArray("VkPushConstantRange", {
				{ stageFlags = C.SHADER_VERTEX, offset = 0, size = 8 }, { stageFlags = C.SHADER_FRAGMENT, offset = 8, size = 4 },
			}, a),
		}, a))
		self.modelLayout = self:_create("vkCreatePipelineLayout", vk.new("VkPipelineLayoutCreateInfo", {
			-- sets: 0 base colour, 1 normal map, 2 roughness map, 3 metalness map, 4 ambient occlusion map (the white texture when there is none),
			-- 5 sun + shadows (dynamic uniform entry + the two shadow maps, see shadows.luau), 6 the ambient occlusion image of the view (the white texture when there is none),
			-- 7 the bone palette of a skinned draw (dynamic uniform entry, see skin.luau)
			sType = C.ST_PIPELINE_LAYOUT_CREATE_INFO, setLayoutCount = 8, pSetLayouts = vk.ptrArray({ self.dsl, self.dsl, self.dsl, self.dsl, self.dsl, self.shadowDsl, self.dsl, self.skinDsl }, a),
			pushConstantRangeCount = 2, -- vertex: MVP + light + skinned flag + colour (96 bytes); fragment: mode, flags, camera, roughness, metalness, occlusion (32 bytes, see material.glsl)
			pPushConstantRanges = vk.newArray("VkPushConstantRange", {
				{ stageFlags = C.SHADER_VERTEX, offset = 0, size = 96 }, { stageFlags = C.SHADER_FRAGMENT, offset = 96, size = 32 },
			}, a),
		}, a))

		self:_createShadowPipeline()

		self.uiPipeline = self:_createPipeline(self.mods.uiVert, self.mods.uiFrag, self.uiLayout, UI_STRIDE, {
			{ location = 0, binding = 0, format = C.FORMAT_R32G32_SFLOAT, offset = 0 },
			{ location = 1, binding = 0, format = C.FORMAT_R32G32_SFLOAT, offset = 8 },
			{ location = 2, binding = 0, format = C.FORMAT_R8G8B8A8_UNORM, offset = 16 },
		}, true, false)
		-- dot-pattern variant for 2D quads (setQuadMethod("dither")): ordered dither with discard, no blending
		self.uiPipelineDither = self:_createPipeline(self.mods.uiVert, self.mods.uiFragDither, self.uiLayout, UI_STRIDE, {
			{ location = 0, binding = 0, format = C.FORMAT_R32G32_SFLOAT, offset = 0 },
			{ location = 1, binding = 0, format = C.FORMAT_R32G32_SFLOAT, offset = 8 },
			{ location = 2, binding = 0, format = C.FORMAT_R8G8B8A8_UNORM, offset = 16 },
		}, false, false)
		-- effect shaders: set 0 = the picture (source), set 1 = this effect's previous output, set 2 = the element before the first effect (original); fragment push constants carry builtins + settings
		self.fxLayout = self:_create("vkCreatePipelineLayout", vk.new("VkPipelineLayoutCreateInfo", {
			sType = C.ST_PIPELINE_LAYOUT_CREATE_INFO, setLayoutCount = 4, pSetLayouts = vk.ptrArray({ self.dsl, self.dsl, self.dsl, self.shadowDsl }, a), -- set 3: the sun's shadow maps, only for effects with `#pragma shadow`
			pushConstantRangeCount = 1,
			pPushConstantRanges = vk.newArray("VkPushConstantRange", { { stageFlags = C.SHADER_FRAGMENT, offset = 0, size = fxLoader.PUSH_SIZE } }, a),
		}, a))
		-- draws a finished layer into the current pass (premultiplied alpha blending)
		self.fxCompositePipeline = self:_createFxPipeline(self.mods.fxVert, self.mods.fxComposite, self.uiLayout, self.renderPass, true, true)
		const modelAttrs = {
			{ location = 0, binding = 0, format = C.FORMAT_R32G32B32_SFLOAT, offset = 0 },
			{ location = 1, binding = 0, format = C.FORMAT_R32G32B32_SFLOAT, offset = 12 },
			{ location = 2, binding = 0, format = C.FORMAT_R32G32_SFLOAT, offset = 24 },
			{ location = 3, binding = 0, format = C.FORMAT_R8G8B8A8_UINT, offset = 32 }, -- bone numbers (shaders/skin.glsl)
			{ location = 4, binding = 0, format = C.FORMAT_R8G8B8A8_UNORM, offset = 36 }, -- bone weights
			{ location = 5, binding = 0, format = C.FORMAT_R32G32_SFLOAT, offset = 40 }, -- lightmap uv (model.vert; zero for models without a lightmap)
		}
		-- two variants: both sides drawn (default) and back-face culling (doubleSided = false)
		self.modelPipeline = self:_createPipeline(self.mods.modelVert, self.mods.modelFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, true, true, 0)
		self.modelPipelineCull = self:_createPipeline(self.mods.modelVert, self.mods.modelFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, true, true, 2)
		-- dot-pattern transparency variants (ordered dither with discard: no blending, so no draw-order problems)
		self.modelPipelineDither = self:_createPipeline(self.mods.modelVert, self.mods.modelFragDither, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 0)
		self.modelPipelineDitherCull = self:_createPipeline(self.mods.modelVert, self.mods.modelFragDither, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 2)
		-- depth-only variants (drawModel pass = "depth"): same shaders, no colour written; used to put the depth of the other models into an effect layer
		self.modelPipelineDepth = self:_createPipeline(self.mods.modelVert, self.mods.modelFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 0, nil, 0)
		self.modelPipelineDepthCull = self:_createPipeline(self.mods.modelVert, self.mods.modelFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 2, nil, 0)
		-- highlight mask (Renderer:drawHighlight): the models of a view drawn with flat data instead of colour (highlight.vert / highlight.frag), depth tested, no blending;
		-- effects/highlight.glsl turns that image into the fill and the outline
		self.hlMaskPipeline = self:_createPipeline(self.mods.highlightVert, self.mods.highlightFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 0)
		self.hlMaskPipelineCull = self:_createPipeline(self.mods.highlightVert, self.mods.highlightFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 2)
		-- depth for ambient occlusion (Renderer:drawOcclusion): highlight.vert + ao_depth.frag, depth tested, no blending; effects/ssao.glsl turns it into the occlusion image
		self.aoPipeline = self:_createPipeline(self.mods.highlightVert, self.mods.aoDepthFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 0)
		self.aoPipelineCull = self:_createPipeline(self.mods.highlightVert, self.mods.aoDepthFrag, self.modelLayout, MODEL_STRIDE, modelAttrs, false, true, 2)
	end)
end

-- The pipeline that draws the skybox (Renderer:drawSky), made on the first use so a program without a sky never needs sky.frag: (pipeline, layout).
-- sky.frag is found like the stock shaders (the shader folder, a `shaders = { skyFrag = ... }` override, or with embedMode in `shadersBuffers` under "skyFrag" / "sky.frag").
function methods:_skyPipeline(): (any, any)
	if self.skyPipeline ~= nil then
		return self.skyPipeline, self.skyLayout
	end
	local source: any
	if self.shaderEmbed then
		const files: { [string]: any } = self.embedFiles or {}
		source = files["sky.frag"] or files["skyFrag"] or files["skyfrag"] or files["sky_frag"]
		if source == nil then
			error('vkui: embedMode: drawing a skybox needs shadersBuffers["sky.frag"] (the GLSL text or SPIR-V of renderer/shaders/sky.frag)', 0)
		end
		if type(source) == "string" then
			source = buffer.fromstring(source)
		end
	else
		const custom: { [string]: any } = self.shaderCustom or {}
		source = custom.skyFrag or zune.fs.path.join(self.shaderDir, "sky.frag")
	end
	const spirv = if type(source) == "string"
		then shaderLoader.load(source, { cache = true })
		elseif type(source) == "buffer"
		then shaderLoader.load(source, { stage = "frag", includes = self.embedFiles, name = "sky.frag" })
		else source
	const fs = self:_shaderModule(spirv)
	ffi.scope(function(a)
		-- set 0 = the sky atlas; fragment push constants: the camera basis, exposure, tone mapping, the sun and the orientation (112 bytes, see sky.frag)
		self.skyLayout = self:_create("vkCreatePipelineLayout", vk.new("VkPipelineLayoutCreateInfo", {
			sType = C.ST_PIPELINE_LAYOUT_CREATE_INFO, setLayoutCount = 1, pSetLayouts = vk.ptrArray({ self.dsl }, a),
			pushConstantRangeCount = 1,
			pPushConstantRanges = vk.newArray("VkPushConstantRange", { { stageFlags = C.SHADER_FRAGMENT, offset = 0, size = 112 } }, a),
		}, a))
	end)
	self.skyPipeline = self:_createFxPipeline(self.mods.fxVert, fs, self.skyLayout, self.renderPass, false, true)
	self.L.vkDestroyShaderModule(self.dev, fs, nil)
	return self.skyPipeline, self.skyLayout
end

-- The stock fragment shader `file` compiled to a module: from the shader folder, a `shaders = { [key] = ... }` override, or (embedMode) `shadersBuffers[file]`. Made on first use.
function methods:_stockFragment(file: string, key: string, what: string): any
	local source: any
	if self.shaderEmbed then
		const files: { [string]: any } = self.embedFiles or {}
		source = files[file] or files[key]
		if source == nil then
			error(`vkui: embedMode: {what} needs shadersBuffers["{file}"] (the GLSL text or SPIR-V of renderer/shaders/{file})`, 0)
		end
		if type(source) == "string" then
			source = buffer.fromstring(source)
		end
	else
		const custom: { [string]: any } = self.shaderCustom or {}
		source = custom[key] or zune.fs.path.join(self.shaderDir, file)
	end
	const spirv = if type(source) == "string"
		then shaderLoader.load(source, { cache = true })
		elseif type(source) == "buffer"
		then shaderLoader.load(source, { stage = "frag", includes = self.embedFiles, name = file })
		else source
	return self:_shaderModule(spirv)
end

-- What blurs the shadow maps (renderer/shadows.luau), made when the first map is: the colour format (RGBA, 32 bit floats: the second moment of the depth needs the precision;
-- it has to be drawable and filterable), the render pass, the descriptor-set layout is the renderer's single-texture one, and three pipelines (shadow_cov.frag,
-- shadow_blur.frag = Gaussian, shadow_kawase.frag = dual Kawase).
function methods:_shadowBlurObjects()
	if self.shadowBlurPass ~= nil then
		return
	end
	local format = 0
	ffi.scope(function(a)
		const fp = a:alloc(16)
		self.L.vkGetPhysicalDeviceFormatProperties(self.pd, C.FORMAT_R32G32B32A32_SFLOAT, fp)
		if bit32.band(fp:readu32(4), 0x1081) == 0x1081 then -- SAMPLED_IMAGE | SAMPLED_IMAGE_FILTER_LINEAR | COLOR_ATTACHMENT
			format = C.FORMAT_R32G32B32A32_SFLOAT
		end
	end)
	if format == 0 then
		error("renderer: blurred shadow maps need R32G32B32A32_SFLOAT to be drawable and sampled with filtering, which this device does not allow", 3)
	end
	self.shadowBlurFormat = format
	const cov = self:_stockFragment("shadow_cov.frag", "shadowCovFrag", "blurred shadow maps")
	const blur = self:_stockFragment("shadow_blur.frag", "shadowBlurFrag", "blurred shadow maps")
	const kawase = self:_stockFragment("shadow_kawase.frag", "shadowKawaseFrag", "blurred shadow maps")
	ffi.scope(function(a)
		const attachment = vk.new("VkAttachmentDescription", {
			format = format, samples = 1, loadOp = 2, storeOp = 0, stencilLoadOp = 2, stencilStoreOp = 1,
			initialLayout = C.LAYOUT_UNDEFINED, finalLayout = C.LAYOUT_SHADER_READ_ONLY,
		}, a)
		const colorRef = vk.new("VkAttachmentReference", { attachment = 0, layout = C.LAYOUT_COLOR_ATTACHMENT }, a)
		const subpass = vk.new("VkSubpassDescription", { pipelineBindPoint = 0, colorAttachmentCount = 1, pColorAttachments = colorRef }, a)
		const deps = vk.newArray("VkSubpassDependency", {
			-- before: earlier readers of this image (the model shaders of the last frame, the next blur pass) must be done before it is drawn again
			{ srcSubpass = C.SUBPASS_EXTERNAL, dstSubpass = 0, srcStageMask = C.STAGE_FRAGMENT_SHADER + C.STAGE_COLOR_ATTACHMENT_OUTPUT, dstStageMask = C.STAGE_COLOR_ATTACHMENT_OUTPUT,
			  srcAccessMask = C.ACCESS_COLOR_WRITE, dstAccessMask = C.ACCESS_COLOR_WRITE },
			-- after: the next pass (and the model shaders) read it
			{ srcSubpass = 0, dstSubpass = C.SUBPASS_EXTERNAL, srcStageMask = C.STAGE_COLOR_ATTACHMENT_OUTPUT, dstStageMask = C.STAGE_FRAGMENT_SHADER,
			  srcAccessMask = C.ACCESS_COLOR_WRITE, dstAccessMask = C.ACCESS_SHADER_READ },
		}, a)
		self.shadowBlurPass = self:_create("vkCreateRenderPass", vk.new("VkRenderPassCreateInfo", {
			sType = C.ST_RENDER_PASS_CREATE_INFO, attachmentCount = 1, pAttachments = attachment,
			subpassCount = 1, pSubpasses = subpass, dependencyCount = 2, pDependencies = deps,
		}, a))
		-- set 0 = the image to read; fragment push constants: 32 bytes (shadow_blur.frag, shadow_kawase.frag; shadow_cov.frag has none)
		self.shadowBlurLayout = self:_create("vkCreatePipelineLayout", vk.new("VkPipelineLayoutCreateInfo", {
			sType = C.ST_PIPELINE_LAYOUT_CREATE_INFO, setLayoutCount = 1, pSetLayouts = vk.ptrArray({ self.dsl }, a),
			pushConstantRangeCount = 1,
			pPushConstantRanges = vk.newArray("VkPushConstantRange", { { stageFlags = C.SHADER_FRAGMENT, offset = 0, size = 32 } }, a),
		}, a))
	end)
	self.shadowCovPipeline = self:_createFxPipeline(self.mods.fxVert, cov, self.shadowBlurLayout, self.shadowBlurPass, false, false)
	self.shadowBlurPipeline = self:_createFxPipeline(self.mods.fxVert, blur, self.shadowBlurLayout, self.shadowBlurPass, false, false)
	self.shadowKawasePipeline = self:_createFxPipeline(self.mods.fxVert, kawase, self.shadowBlurLayout, self.shadowBlurPass, false, false)
	self.L.vkDestroyShaderModule(self.dev, cov, nil)
	self.L.vkDestroyShaderModule(self.dev, blur, nil)
	self.L.vkDestroyShaderModule(self.dev, kawase, nil)
	self.shadowBlurBegin = vk.new("VkRenderPassBeginInfo", { sType = C.ST_RENDER_PASS_BEGIN_INFO, renderPass = self.shadowBlurPass, clearValueCount = 0 }, self.persist)
	self.shadowBlurPC = buffer.create(32)
end

return {
	methods = methods,
}
