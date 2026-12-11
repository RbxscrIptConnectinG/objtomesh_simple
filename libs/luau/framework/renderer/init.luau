--[[
	renderer - small Vulkan 1.0 renderer for UI work (Zune + zune.ffi), renderer/init.luau

	Immediate-mode API, one frame at a time:

		const r = Renderer.new(glfw, window, { validation = false })
		while ... do
			if r:beginFrame() then
				r:quad(x, y, w, h, red, green, blue, alpha, texture?, u0?, v0?, u1?, v1?)
				r:pushClip(x, y, w, h) ... r:popClip()
				r:drawModel(model, x, y, w, h, mvp, lightDir, color)
				r:endFrame()
			end
		end
		r:destroy()

	Coordinates are framebuffer pixels, origin top-left. Draw order == call order.
	NOT TESTED on real hardware - see the notes in README.md.
]]

-- The implementation is split over the files next to this one. Each returns the Renderer methods it provides in a `methods`
-- table; they are installed on the class here, so the whole method list of the class is visible in one place:
--   vkutil.luau     low-level Vulkan helpers (objects, memory, buffers, images, one-time commands, barriers)
--   create.luau     Renderer.new and Renderer:destroy
--   swapchain.luau  swapchain, framebuffers, resize
--   pipelines.luau  render passes, shader modules, pipelines
--   resources.luau  textures and models
--   drawing.luau    frame loop and the drawing API
--   shadows.luau    shadow maps / contexts for the sun of a scene (ui/scene), the depth pass
--   skin.luau       bone palettes of skinned models, the LOD / pose detail of a model draw (skeleton.luau holds the bones and the Pose)
--   layers.luau     effect layers, command replay, endFrame
--   capture.luau    screenshots: the frame's commands replayed at any size, one image per owner (widget) + the flattened picture
const core = require("@self/core")
const create = require("@self/create")
const vkutil = require("@self/vkutil")
const swapchain = require("@self/swapchain")
const pipelines = require("@self/pipelines")
const resources = require("@self/resources")
const drawing = require("@self/drawing")
const layers = require("@self/layers")
const shadows = require("@self/shadows")
const skin = require("@self/skin")
const capture = require("@self/capture")
const glRenderer = require("@self/gl")

export type Options = core.Options

const Renderer: any = {}
Renderer.__index = Renderer

-- A method may only be defined once.
for _, part in {
	{ "vkutil", vkutil },
	{ "create", create },
	{ "swapchain", swapchain },
	{ "pipelines", pipelines },
	{ "resources", resources },
	{ "drawing", drawing },
	{ "shadows", shadows },
	{ "skin", skin },
	{ "layers", layers },
	{ "capture", capture },
} do
	for name, method in part[2].methods do
		if Renderer[name] ~= nil then
			error(`renderer: Renderer:{name} is defined twice (again in {part[1]}.luau)`, 0)
		end
		Renderer[name] = method
	end
end

-- Renderer.new(glfw, window, options?): see the usage above and `Options`. With options.renderAPI = "openGL" the OpenGL backend (gl/) is made instead: the window needs an OpenGL context.
function Renderer.new(glfw: any, window: any, options: Options?): any
	if options ~= nil and options.renderAPI == "openGL" then
		return glRenderer.new(glfw, window, options)
	end
	return create.new(Renderer, glfw, window, options)
end

return Renderer
