local fs = zune.fs

local react = require("@pkgs/React")
local reactReflex = require("@pkgs/ReactReflex")
local reactVkui = require("@pkgs/ReactVkui")
local reactFMOD = require("@libs/luau/FMOD/react")

local e = react.createElement

local theme = require("@toMesh/theme")
local sift = require("@pkgs/Sift")
local mesh = require("@applibs/mesh/")
local cframe = require("@applibs/cframe")
local scenelib = require("@libs/luau/UIFramework/UI/scene")
local spring = require("@pkgs/Spring")
local random = require("@applibs/random")

local props, state = {}, {}

export type props = {}
export type state = {}

local padding = 16 / 2

local default = {
	texture = "./assets/toMesh/models/maw/c.png",
	normalMap = "./assets/toMesh/models/maw/n.png",
	roughnessMap = "./assets/toMesh/models/maw/r.png",
	metalnessMap = "./assets/toMesh/models/maw/m.png",
	--ambientOcclusionMap = "ao.png",
	normalMapFormat = "OpenGL",
	roughness = 1,
	metalness = 1,

	doubleSided = true,
	transparencyMethod = "dither",
	--ambientOcclusionStrength = 1,
}

local pos = cframe.new(0, 0, 0)

local scene = scenelib.new()

local springs = {
	squeak = spring.new(),
	sway = spring.new(),
	overshoot = spring.new(nil, nil, 3, 6),
}

local Random = random.new()

return function(props: props, state: state)
	local App = reactVkui.useApp()
	local renderer = reactVkui.useRenderer()
	local GUI = reactVkui.useGui()
	local FMOD = reactFMOD.useFmod()
	local producer = reactReflex.useProducer()
	local selected: number = reactReflex.useSelector(function(state)
		return state.intro.transparency
	end)
	local output = reactVkui.onRender(function(dt, time)
		local squeak_vec = springs.squeak:update(dt)
		local sway_vec = springs.sway:update(dt)
		local overshoot_vec = springs.overshoot:update(dt)

		local dist = 15

		local mousePosition: vector = GUI:getMousePosition()
		local screenSize: vector = GUI:getSize()

		local fovRad = math.rad(scene.camera.fov)
		local halfHeight = dist * math.tan(fovRad / 2)
		local halfWidth = halfHeight * (screenSize.x / screenSize.y)

		local nx = (mousePosition.x / screenSize.x) * 2 - 1
		local ny = (mousePosition.y / screenSize.y) * 2 - 1

		local localX = nx * halfWidth
		local localY = ny * halfHeight

		pos = cframe.new(localX, 0, localY)
		for i, v in ipairs(scene.objects) do
			if not v.staticCFrame then
				v.staticCFrame = v.cframe
			end
			if not v.staticSize then
				v.staticSize = v.size
			end
			local prev_cframe = v.prevCFrame or v.cframe
			local next_cframe = v.staticCFrame * pos
			local velocity = (next_cframe.Position - prev_cframe.Position) / dt

			local ratio = (screenSize.x / screenSize.y)

			springs.sway:shove((-velocity / 300) * ratio)
			springs.overshoot:shove((-velocity / 200) * ratio)
			v.cframe = next_cframe
				* cframe.new(overshoot_vec.x, overshoot_vec.y, overshoot_vec.z)
				* cframe.fromEulerAnglesYXZ(sway_vec.y, sway_vec.x, sway_vec.z)
			v.prevCFrame = v.staticCFrame * pos
			local clampedsize = vector.create(
				math.max(squeak_vec.x, -0.05),
				math.max(squeak_vec.y, -0.05),
				math.max(squeak_vec.z, -0.05)
			)

			v.size = v.staticSize + clampedsize
		end
	end)

	scene = react.useMemo(function()
		local sounds = {
			clicks = sift.Dictionary.map(
				fs.entries("assets/toMesh/sounds/maw/squeaking"),
				function(value, key: number, dictionary)
					if value.kind == "file" and fs.path.extension(value.name) == ".wav" then
						return FMOD:loadSound(fs.path.join("assets/toMesh/sounds/maw/squeaking", value.name))
					end
					return nil
				end
			),
		}

		local parsed = mesh.parsers.obj(fs.readFileSync("./assets/toMesh/models/maw/maw.obj"))
		local model = renderer:createModel(parsed)
		local UIFW = renderer.UIFW

		scene.camera.cframe = cframe.new(0, 0, 15)
		local s = 0.1

		App.window:connect("mouseButton", function(_, button, action, mods)
			if button == 1 then
				return
			end
			if action == 1 then
				local sound = sounds.clicks[Random:NextInteger(1, #sounds.clicks)]
				springs.squeak:shove(vector.create(-0.2, 0, 0))
				springs.sway:shove(vector.create(Random:NextNumber(-5, 5) * 0.3, Random:NextNumber(-5, 5) * 0.3, 0))
				sound:play({ volume = 0.05 })
			end
		end)

		scene:addModel(
			model,
			s,
			cframe.new(0, 0, 0) * cframe.fromEulerAnglesYXZ(math.rad(90), 0, 0),
			sift.Dictionary.joinDeep(default, {
				shaders = {
					--[[["chromatic.glsl"] = {
						order = 2,
						offset = 5,
					},
					["datamosh.glsl"] = {
						order = 1,
						amount = 1,
						threshold = 1,
						refresh = 1 / 69,
						blockSize = 2,
						smear = 1,
					},]]
				},
			})
		)

		return scene
	end, { renderer })
	if selected < 3 then
		return
	end

	return e("Frame", {
		size = { 1, 0, 1, 0 },
		anchor = { 0.5, 0.5 },
		position = { 0.5, 0, 0.5, 0 },
		backgroundTransparency = 1,
		border = { width = padding / 2, color = { 1, 1, 1, 0.15 } },
	}, {
		padding = e("Frame", {
			size = { 1, -padding, 1, -padding },
			anchor = { 0.5, 0.5 },
			position = { 0.5, 0, 0.5, 0 },
			transparency = 1,
			effects = {
				listLayout = {
					fillDirection = "horizontal",
					wraps = true,
					padding = 0,
					verticalFlex = "Fill",
					horizontalFlex = "Fill",
					itemLineAlignment = "Automatic",
				},
			},
		}, {
			scene = e("ViewportFrame", {
				size = { 1, 0, 1, 0 },
				anchor = { 0.5, 0.5 },
				position = { 0.5, 0, 0.5, 0 },
				scene = scene,
			}),
			--[[scroll = e("ScrollingFrame", {
				size = { 0.5, 0, 1, 0 },
				anchor = { 0, 0.5 },
				position = { 0, 0, 0.5, 0 },
				listLayout = {
					fillDirection = "vertical",
					wraps = true,
					padding = 0,
					itemLineAlignment = "Automatic",
				},
			}, {
				button = e("Button", {
					size = { 1, 0, 0.1, 0 },
				}),
			}),
			modelview = e("ModelView", {
				size = { 1, 0, 1, 0 },
				anchor = { 1, 0.5 },
				position = { 1, 0, 0.5, 0 },
				doubleSided = false,
				model = model,
				modelTransparencyMethod = "dither",
				imageTransparency = 0.9,
				viewShaders = {
					["chromatic.glsl"] = {
						order = 2,
					},
					["datamosh.glsl"] = {
						order = 1,
						amount = 1,
						threshold = 0.6,
						refresh = 0.05,
						blockSize = 2,
						smear = 2,
					},
				},
				zoomable = true,
			}),]]
		}),
	})
end
