--[[
	renderer/gl - the OpenGL backend of the renderer (renderAPI = "openGL"), for machines without Vulkan.

	The Vulkan renderer records a frame as a command list (recording methods: quad, drawModel, beginLayer, ...) and replays it into a command buffer. This backend keeps the recording
	side and every piece of logic that does not touch the API (clips, batching, model and skin data, shadow contexts and their blur schedule, effect parsing, screenshots), and replaces
	the rest: textures, vertex buffers, programs, targets, the replay, the shadow passes and the pixel readback are OpenGL here.

	Needs OpenGL 3.3 core (the window of ui.createApp is made with the version you pick with `glVersion`, default {3, 3}; a newer one only changes the GLSL version, see translate.luau).
	It compiles GLSL itself, so the shader overrides / shadersBuffers must be GLSL text and shaderc is not used. File layout:
	  glapi.luau      the GL functions and constants
	  translate.luau  Vulkan GLSL (#version 450, sets, push constants) -> GLSL for the context
	  base.luau       creation, state, textures, buffers, push constants (emulated), targets, beginFrame / present
	  programs.luau   shader text, programs, pipelines
	  replay.luau     effect layers, the command replay, endFrame
	  shadows.luau    shadow map objects, depth and blur passes
	  capture.luau    screenshot canvas and readback
]]

const base = require("@self/base")
const programs = require("@self/programs")
const replay = require("@self/replay")
const shadowsGL = require("@self/shadows")
const captureGL = require("@self/capture")

-- Parts of the Vulkan renderer that are API independent (the recording side and the shared logic), by method name.
const drawing = require("./drawing")
const layers = require("./layers")
const skin = require("./skin")
const shadows = require("./shadows")
const resources = require("./resources")
const capture = require("./capture")

const Renderer: any = {}
Renderer.__index = Renderer

const function install(label: string, methods: { [string]: any }, only: { string }?)
	const names: { string } = only or {}
	if only == nil then
		for name in methods do
			table.insert(names, name)
		end
	end
	for _, name in names do
		const method = methods[name]
		if method == nil then
			error(`renderer/gl: {label} has no method {name}`, 0)
		end
		if Renderer[name] ~= nil then
			error(`renderer/gl: Renderer:{name} is defined twice (again in {label})`, 0)
		end
		Renderer[name] = method
	end
end

install("gl/base", base.methods)
install("gl/programs", programs.methods)
install("gl/replay", replay.methods)
install("gl/shadows", shadowsGL.methods)
install("gl/capture", captureGL.methods)

install("drawing", drawing.methods, {
	"setClearColor", "getSize", "pushClip", "setClipRect", "popClip", "setQuadMethod", "quad", "triangles", "getDebugInfo",
	"drawModel", "drawSky", "drawOcclusion", "drawVolumetric", "drawHighlight", "_maskModel",
})
install("layers", layers.methods, {
	"beginLayer", "endLayer", "effectsFor", "setEffectInput", "workSize", "_destroyFxTargets", "_acquireTarget", "_releaseTarget",
	"_history", "_sweepHistory", "_prepareLayers",
})
install("skin", skin.methods, { "_skinNullOffset", "_skinEntry", "_detail" })
install("shadows", shadows.methods, {
	"maxShadowSize", "_clampShadowSize", "_kawaseShape", "_kawaseBlur", "_recordShadowBlur", "_shadowSigma", "_renderShadows",
	"_shadowEntry", "_shadowNullOffset", "createShadowContext", "_makeChainLevel",
})
install("resources", resources.methods, {
	"createTexture", "createHdrTexture", "loadImage", "loadImageFile", "loadSvg", "loadSvgFile", "createModel", "createLightmappedModel",
})
install("capture", capture.methods, {
	"requestCapture", "markOwner", "markResume", "_captureBounds", "_captureLayers", "_captureWork", "_capture", "_runCapture",
})

-- GLRenderer.new(glfw, window, options?): the window must have an OpenGL context (ui.createApp makes it when renderAPI = "openGL").
function Renderer.new(glfw: any, window: any, options: any?): any
	return base.new(Renderer, glfw, window, options)
end

return Renderer
