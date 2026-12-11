local fs = zune.fs

--local UIFW = require("@libs/luau/UIFramework")
--local WindowTheme = require("@libs/luau/UIFramework/windowtheme")

const UIFW = require("@libs/luau/framework/ui")

const react = require("@pkgs/React")
const reactVkui = require("@pkgs/ReactVkui")
const reactReflex = require("@pkgs/ReactReflex")
const reflex = require("@pkgs/Reflex")

const reactFMOD = require("@libs/luau/framework/fmod/react")
--local win_popups = require("@libs/luau/dialogs/popup")

const env = require("@core/environment")
const coordination = require("@toMesh/utils/coordination")

const types = require("@toMesh/types")

const theme = require("@toMesh/theme")

const e = react.createElement

const components = {
	intro = require("@toMesh/components/intro"),
	app = require("@toMesh/components/app"),
	silly = require("@toMesh/components/silly"),
}

const UI = {}
UI.__index = UI

function UI.new(root: types.App | any)
	const self = setmetatable({}, UI)
	self.root = root
	self.fmod = root.handlers.FMOD

	self.renderAPI = "vulkan"

	if not fs.exists("C:/Windows/System32/vulkan-1.dll") then
		const useOpenGL = zune.dialog.confirm(
			"would you like to use openGL renderAPI?",
			`Missing "{"C:/Windows/System32/vulkan-1.dll"}"`
		)

		if useOpenGL then
			self.renderAPI = "openGL"
		end
	end

	const useVulkan = self.renderAPI == "vulkan"

	self.app = UIFW.createApp({
		width = 640,
		height = 640 // 1.3,
		title = "ToMesh",
		resizable = true,
		glfwPath = fs.embedFile("@bin/glfw3.dll"), --fs.path.join(coordination.bin, "glfw3.dll"),
		debug = {
			library = fs.embedFile("@bin/imgui.dll"), --fs.path.join(coordination.bin, "imgui.dll"),
		},
		renderer = {
			libraryPath = useVulkan and "vulkan-1.dll" or nil,
		},
		shaders = {
			libraryPath = fs.path.join(coordination.bin, "shaderc_shared.dll"),
			--shaders = "./assets/toMesh/bin/shaders",
		},
		--effectDir = "./assets/toMesh/bin/shaders/addons/effects",

		vsync = true,
		font = fs.embedFile("@assets/fonts/Inconsolata/Inconsolata-VariableFont_wdth,wght.ttf"), --"./assets/toMesh/fonts/Inconsolata/Inconsolata-VariableFont_wdth,wght.ttf",

		renderAPI = self.renderAPI,

		transparent = true,
		decorated = true,
		floating = false,
		constantUpdate = false,

		windowTheme = { dark = "auto", caption = "accent" },

		embedMode = true,
		shadersBuffers = {
			uiVert = fs.embedFile("@assets/bin/shaders/vert/ui.vert"),
			uiFrag = fs.embedFile("@assets/bin/shaders/frag/ui.frag"),
			uiFragDither = fs.embedFile("@assets/bin/shaders/frag/ui_dither.frag"),
			modelVert = fs.embedFile("@assets/bin/shaders/vert/model.vert"),
			shadowVert = fs.embedFile("@assets/bin/shaders/vert/shadow.vert"), --"shadow.vert",
			shadowFrag = fs.embedFile("@assets/bin/shaders/frag/shadow.frag"), --"shadow.frag",
			modelFrag = fs.embedFile("@assets/bin/shaders/frag/model.frag"), --"model.frag",
			modelFragDither = fs.embedFile("@assets/bin/shaders/frag/model_dither.frag"), --"model_dither.frag",
			highlightVert = fs.embedFile("@assets/bin/shaders/vert/highlight.vert"), --"highlight.vert",
			highlightFrag = fs.embedFile("@assets/bin/shaders/frag/highlight.frag"), --"highlight.frag",
			aoDepthFrag = fs.embedFile("@assets/bin/shaders/frag/ao_depth.frag"), --"ao_depth.frag",
			fxVert = fs.embedFile("@assets/bin/shaders/addons/fx.vert"), --"fx.vert",
			fxComposite = fs.embedFile("@assets/bin/shaders/addons/fx_composite.frag"), --"fx_composite.frag",

			["sky.frag"] = fs.embedFile("@assets/bin/shaders/frag/sky.frag"),
			["shadow_cov.frag"] = fs.embedFile("@assets/bin/shaders/frag/shadow_cov.frag"),
			["shadow_blur.frag"] = fs.embedFile("@assets/bin/shaders/frag/shadow_blur.frag"),
			["shadow_kawase.frag"] = fs.embedFile("@assets/bin/shaders/frag/shadow_kawase.frag"),

			["material.glsl"] = fs.embedFile("@assets/bin/shaders/glsl/material.glsl"),
			["skin.glsl"] = fs.embedFile("@assets/bin/shaders/glsl/skin.glsl"),
			["shadow.glsl"] = fs.embedFile("@assets/bin/shaders/glsl/shadow.glsl"),
			["filters.glsl"] = fs.embedFile("@assets/bin/shaders/glsl/filters.glsl"),

			["chromatic.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/chromatic.glsl"),
			["datamosh.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/datamosh.glsl"),
			["highlight_jump.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/highlight_jump.glsl"),
			["highlight_seed.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/highlight_seed.glsl"),
			["highlight.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/highlight.glsl"),
			["outline.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/outline.glsl"),
			["pixelate.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/pixelate.glsl"),
			["ssao_blur.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/ssao_blur.glsl"),
			["ssao.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/ssao.glsl"),

			["volight.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/volight.glsl"),
			["volshadow.glsl"] = fs.embedFile("@assets/bin/shaders/addons/effects/volshadow.glsl"),
		},
	})

	--self.app.debug:show()
	self.fmod.system:attach(self.app)
	self.producers = {
		main = require("../producers/main"),
	} :: { [any]: reflex.Producer<any, any> }
	self.children = self:getRender()
	self.runningTime = 0
	return self
end

function UI:getRender()
	return e("Frame", {
		size = { 1, 0, 1, 0 },
		--color = theme.background,
		anchor = { 0.5, 0.5 },
		position = { 0.5, 0, 0.5, 0 },
		backgroundTransparency = 1,
	}, {

		provider = e(reactReflex.ReflexProvider, {
			producer = self.producers.main,
		}, {
			intro = e(components.intro, {}),
			provider = e(reactVkui.RendererProvider, {
				app = self.app,
			}, {
				fmod = e(reactFMOD.FmodProvider, {
					system = self.fmod.system,
				}, {
					app = e(components.silly, {}),
				}),
			}),
		}),
	})
end

function UI:run()
	reactVkui.run(self.app, self.children, {
		step = function(dt)
			self.runningTime += dt
			local curstate = self.producers.main:getState()
			--if not curstate.intro.ended and self.runningTime > 2 then
			local alpha = (self.runningTime - 2) / 1
			self.producers.main.setIntroTransparency(alpha)
			--end
		end,
	})
	self.app:destroy()
end

return UI
