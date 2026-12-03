-- examples/scene.luau - run with: zune run examples/scene   (from inside the vkui folder)
-- A ViewportFrame with a scene: several cubes sharing one view, one of them with an effect shader and a highlight.
-- The scene has a SUN (yaw / pitch in radians; it only lights the scene, nothing is drawn) with shadows: the ground and the pillars are `static` and their
-- shadows are BAKED once at BAKE_RESOLUTION (sharper the higher it is); the cubes move, so theirs are redrawn every frame (the dynamic map, sun.shadowSize).

const ui = require("@libs/luau/framework/ui")
const obj = require("@core/mesh/parsers/obj")
const scene = require("@libs/luau/framework/ui/scene")
const CFrame = require("@core/cframe")
const mesh = require("@core/mesh")

const BAKE_RESOLUTION = 4096 -- pixels per side of the baked shadow map (the device limit applies); try 1024 to see the texels
const SUN_MOVES = false -- true: the sun circles slowly. The baked shadows then no longer match, so the static models fall back to dynamic shadows (a warning says so)
const fs = zune.fs

const app = ui.createApp({
	width = 960,
	height = 600,
	title = "vkui scene",

	glfwPath = fs.embedFile("@bin/glfw3.dll"), --fs.path.join(coordination.bin, "glfw3.dll"),
	resizable = true,
	debug = {
		library = fs.embedFile("@bin/imgui.dll"), --fs.path.join(coordination.bin, "imgui.dll"),
	},
	renderer = {
		libraryPath = "vulkan-1.dll",
	},
	shaders = {
		libraryPath = fs.embedFile("@bin/shaderc_shared.dll"), --fs.path.join(coordination.bin, "shaderc_shared.dll"),
		--shaders = "./assets/toMesh/bin/shaders",
	},
	--effectDir = "./assets/toMesh/bin/shaders/addons/effects",
	vsync = true,
	font = fs.embedFile("@assets/fonts/Inconsolata/Inconsolata-VariableFont_wdth,wght.ttf"), --"./assets/toMesh/fonts/Inconsolata/Inconsolata-VariableFont_wdth,wght.ttf",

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
	},
})
const renderer = app.renderer

const CUBE = [[
v -1 -1 -1
v  1 -1 -1
v  1  1 -1
v -1  1 -1
v -1 -1  1
v  1 -1  1
v  1  1  1
v -1  1  1
vt 0 0
vt 1 0
vt 1 1
vt 0 1
f 5/1 6/2 7/3 8/4
f 1/1 4/4 3/3 2/2
f 2/1 3/4 7/3 6/2
f 1/1 5/2 8/3 4/4
f 4/1 8/4 7/3 3/2
f 1/1 2/2 6/3 5/4
]]

const cube = renderer:createModel(obj(CUBE, true)) --mesh.advanced.decompile(fs.readFileSync("src/mesh_test/mesh.mesh")):read():meshData()) --obj(CUBE))

const world = scene.new()

world.skybox = scene.Skybox.fromBob(fs.embedFile("@assets/images/skyboxes/sunset.bob"))
world.skybox.tonemap = "ACES"
world.skybox.exposure = 1.5
world.camera.cframe = CFrame.new(vector.create(0, 3, 9), vector.create(0, 0, 0)) -- at (0,3,9), looking at the origin
world.camera.fov = 60

const center = world:addModel(cube, 1, CFrame.new(0, 0, 0), { name = "center", color = { 0.9, 0.5, 0.2, 1 } })
const left = world:addModel(
	cube,
	0.7,
	CFrame.new(-3, 0, 0),
	{ color = { 0.3, 0.7, 1, 1 }, highlight = { outlineThickness = 3, resolution = 0.5, lowResEdge = "sharp" } }
)
const right = world:addModel(cube, vector.create(0.5, 1.2, 0.5), CFrame.new(3, 0, 0), {
	color = { 0.4, 1, 0.5, 1 },
	shaders = { ["chromatic.glsl"] = { offset = 4 } }, -- only this object goes through the effect (see README, "Effect shaders")
})
const glass = world:addModel(
	cube,
	1.5,
	CFrame.new(0, 0, 3),
	{ color = { 1, 1, 1, 1 }, transparency = 0.6, transparencyMethod = "dither" }
)

-- the sun: yaw / pitch in radians
const sun = world:setSun({ yaw = math.rad(35), pitch = math.rad(40) })
-- everything about the light that is not the sun: ambient colour, shadow quality, ambient occlusion (darkens the ambient light in creases and where models meet)
world:setEnvironment({
	shadowFill = 0,
	ambientIntensity = 1.1,
	shadowSize = 1024,
	ambientOcclusion = { radius = 0.6, intensity = 1 },
	ambient = { 252 / 255, 217 / 255, 151 / 255 },
	softness = 20,
	bakedSoftness = 20,
	shadowStrength = 0.8,
})

-- static scenery (never moves): its shadows are baked
world:addModel(
	cube,
	vector.create(9, 0.15, 9),
	CFrame.new(0, -1.6, 0),
	{ color = { 0.55, 0.6, 0.55, 1 }, static = true, name = "ground" }
)
world:addModel(
	cube,
	vector.create(0.4, 5.5, 0.4),
	CFrame.new(-5, -0.1, -3),
	{ color = { 0.85, 0.8, 0.7, 1 }, static = true }
)
world:addModel(
	cube,
	vector.create(0.4, 5.0, 0.4),
	CFrame.new(5, -0.6, -2),
	{ color = { 0.85, 0.8, 0.7, 1 }, static = true }
)

--[[const baked, bakeInfo = world:bake(renderer, { resolution = BAKE_RESOLUTION }) -- once, at load time (waits for the GPU)
print(`bake: {baked}, {bakeInfo}`)]]

--[[const ok, info = world:bakeLightmaps(renderer, {
	method = "Hybrid",
	--extra = true,
	--ambient = 0.15,
	--skyRays = 128,
	--texelsPerUnit = 16,
	--smooth = 20,
	--softsun = 20,
})]]
--world:bakeLightmaps(renderer, {
--[[	texelsPerUnit = 32,
	bounces = 2,
	maxSize = 4096,
	maxChartAngle = 40,
	bias = 0.01,
	sunSamples = 32,
	sunAngle = 32,
	rays = 32, })]]
--print(`bakeLightmaps: {ok}, {info}`)

--world:bakeLightmaps(renderer, { method = "Source", smooth = 4, shadowSmooth = 4, softsun = 3 })

world:bakeLightmaps(renderer, {
	method = "Source",
	texelsPerUnit = 16,
	maxSize = 4096,
	smooth = 4,
	shadowSmooth = 4,
	softsun = 3,
	sunShadows = "Lightmap",
})

app.root:add(ui.ViewportFrame({
	position = { 0, 0 },
	size = { 1, 0, 1, 0 },
	scene = world,
	-- viewShaders = { ["datamosh.glsl"] = {} },  -- would run over the whole scene render
}))

local t = 0
--[[app.window:connect("key", function(_, key, _scancode, action, mods)
	--print(print(key, mods))

	print(key)
	if action ~= 2 then
		if key == 66 then
			const ok, info = world:bakeLightmaps(renderer, {
				texelsPerUnit = 8,
				bounces = 2,
				maxSize = 4096,
			})
			print(`bakeLightmaps: {ok}, {info}`)
		end
		--f:_onKey(key, mods)
	end
end)
]]

app:run(function(dt)
	t += dt
	if SUN_MOVES then
		sun.yaw = math.rad(35) + t * 0.15
	end
	center.cframe = CFrame.new(0, math.sin(t) * 0.5, 0):ToWorldSpace(CFrame.Angles(0, t, 0))
	left.cframe = CFrame.new(-3, 0, 0):ToWorldSpace(CFrame.fromOrientation(t * 0.7, t, 0))
	right.cframe = CFrame.new(3, 0, 0):ToWorldSpace(CFrame.Angles(0, -t, 0))
	--glass.cframe = CFrame.new(0, 0, 3)
	world.camera.cframe =
		CFrame.new(vector.create(math.sin(t * 0.3) * 9, 3, math.cos(t * 0.3) * 9), vector.create(0, 0, 0))
end)
