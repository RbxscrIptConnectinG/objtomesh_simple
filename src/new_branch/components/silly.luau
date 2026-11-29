-- squeaky toy
-- click to play sound and deform model
-- move mouse around to move model around.
-- simple enough to test shaders and other things.

const fs = zune.fs

const react = require("@pkgs/React")
const reactReflex = require("@pkgs/ReactReflex")
const reactVkui = require("@pkgs/ReactVkui")
const reactFMOD = require("@libs/luau/framework/fmod/react")

const e = react.createElement

const theme = require("@toMesh/theme")
const sift = require("@pkgs/Sift")
const mesh = require("@core/mesh/")
const cframe = require("@core/cframe")
const scenelib = require("@libs/luau/framework/ui/scene")
const spring = require("@pkgs/Spring")
const random = require("@core/random")

local props, state = {}, {}

export type props = {}
export type state = {}

const padding = 16 / 2

--const truthNuke = require("@libs/luau/UIFrameworkV2/image")
--const w, h, p = truthNuke.libs.png.decode(fs.readFileSync("./assets/toMesh/models/maw/c.png"))
--const texture_test = truthNuke.libs.bob.fromRGBA(w, h, p)

const default = {
	texture = "./assets/toMesh/models/maw/c.png",
	normalMap = "./assets/toMesh/models/maw/n.png",
	roughnessMap = "./assets/toMesh/models/maw/r.png",
	metalnessMap = "./assets/toMesh/models/maw/m.png",
	--ambientOcclusionMap = "ao.png", -- model had no ambient occlusion map for now
	normalMapFormat = "OpenGL",
	roughness = 1,
	metalness = 1,

	doubleSided = true,
	transparencyMethod = "dither",
	--ambientOcclusionStrength = 1,
}

local pos = cframe.new(0, 0, 0)

local scene = scenelib.new()

const springs = {
	-- mass, force, damping, speed
	-- you can just leave some as nil and it'll set it to some default value
	squeak = spring.new(),
	sway = spring.new(),
	overshoot = spring.new(nil, nil, 3, 6),
}

const Random = random.new()

return function(props: props, state: state)
	const velocity, setVelocity = react.useBinding(vector.create(0, 0, 0))
	const dt, setDt = react.useBinding(0)

	const App = reactVkui.useApp()
	const renderer = reactVkui.useRenderer()
	const GUI = reactVkui.useGui()
	const FMOD = reactFMOD.useFmod()
	const producer = reactReflex.useProducer()
	const selected: number = reactReflex.useSelector(function(state)
		return state.intro.transparency
	end)

	const output = reactVkui.onRender(function(RDT, time)
		setDt(RDT)
		local safeDt = math.max(RDT, 1 / 240)
		const mousePosition: vector = GUI:getMousePosition()
		const screenSize: vector = GUI:getSize()

		const ratio = (screenSize.x / screenSize.y)

		const squeak_vec = springs.squeak:update(RDT)
		const sway_vec = springs.sway:update(RDT)
		const overshoot_vec = springs.overshoot:update(RDT)

		const dist = 15

		const fovRad = math.rad(scene.camera.fov)
		const halfHeight = dist * math.tan(fovRad / 2)
		const halfWidth = halfHeight * (screenSize.x / screenSize.y)

		const nx = (mousePosition.x / screenSize.x) * 2 - 1
		const ny = (mousePosition.y / screenSize.y) * 2 - 1

		const localX = nx * halfWidth
		const localY = ny * halfHeight

		pos = cframe.new(localX, 0, localY)

		--for i, v in ipairs(scene.objects) do
		do
			const v = scene:findFirstChild("maw")
			if not v.staticCFrame then
				v.staticCFrame = v.cframe
			end
			if not v.staticSize then
				v.staticSize = v.size
			end
			const prev_cframe = v.prevCFrame or v.cframe
			const next_cframe = v.staticCFrame * pos

			setVelocity(((next_cframe.Position - prev_cframe.Position) / safeDt))
			const vel = velocity:getValue()
			const nv = vector.create(vel.x / ratio, vel.y, vel.z) * (16 / 9)

			springs.sway:shove((-nv / 300))
			springs.overshoot:shove((-nv / 200))
			v.cframe = next_cframe
				* cframe.new(overshoot_vec.x, overshoot_vec.y, overshoot_vec.z)
				* cframe.fromEulerAnglesYXZ(sway_vec.y, sway_vec.x, sway_vec.z)
			v.prevCFrame = v.staticCFrame * pos
			const clampedsize = vector.create(
				math.max(squeak_vec.x, -0.05),
				math.max(squeak_vec.y, -0.05),
				math.max(squeak_vec.z, -0.05)
			)

			v.size = v.staticSize + clampedsize
		end
	end)

	scene = react.useMemo(function()
		const sounds = {
			clicks = sift.Dictionary.map(
				fs.entries("assets/toMesh/sounds/maw/squeaking"),
				function(value, key: number, dictionary)
					if value.kind == "file" and fs.path.extension(value.name) == ".wav" then
						-- plush toy sounds
						return FMOD:loadSound(fs.path.join("assets/toMesh/sounds/maw/squeaking", value.name))
					end
					return nil
				end
			),
		}

		const parsed = mesh.parsers.obj(fs.readFileSync("./assets/toMesh/models/maw/maw.obj"))
		const model = renderer:createModel(parsed)
		const UIFW = renderer.UIFW

		scene.camera.cframe = cframe.new(0, 0, 15)
		const s = 0.1 -- size

		App.window:connect("mouseButton", function(_, button, action, mods)
			if button == 1 then
				return
			end
			if action == 1 then
				const sound = sounds.clicks[Random:NextInteger(1, #sounds.clicks)]
				springs.squeak:shove(vector.create(-0.2, 0, 0))
				springs.sway:shove(vector.create(Random:NextNumber(-5, 5) * 0.3, Random:NextNumber(-5, 5) * 0.3, 0))
				sound:play({ volume = 0.05 })
			end
		end)

		const on_Scene = scene:addModel(
			model,
			s,
			cframe.new(0, 0, 0) * cframe.fromEulerAnglesYXZ(math.rad(90), 0, 0),
			sift.Dictionary.joinDeep(default, {
				name = "maw",
				--[[shaders = {
					["chromatic.glsl"] = {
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
					},
				},]]
			})
		)
		const sun = scene:setSun({ yaw = math.rad(35), pitch = math.rad(40) })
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
		--border = { width = padding / 2, color = { 1, 1, 1, 0 } },
	}, {
		padding = e("Frame", {
			size = { 1, -padding, 1, -padding },
			anchor = { 0.5, 0.5 },
			position = { 0.5, 0, 0.5, 0 },
			backgroundTransparency = 1,
			effects = {
				listLayout = {
					fillDirection = "horizontal",
					wraps = true,
					padding = 0,
					verticalFlex = "Fill",
					horizontalFlex = "Fill",
					itemLineAlignment = "Automatic",
				},
				[1] = {
					name = "outline",
					props = {
						lineJoin = "Miter",
						positionMode = "Outer",
						color = { 1, 0, 0, 0.1 },
					},
				},
			},
		}, {

			scene = e("ViewportFrame", {
				size = { 1, 0, 1, 0 },
				anchor = { 0.5, 0.5 },
				position = { 0.5, 0, 0.5, 0 },
				color = { 1, 1, 1, 0 },
				scene = scene,
				effects = {},
			}, {
				fps = e("Text", {
					ZIndex = 2,
					text = dt:map(function(value: number)
						return string.format("%.3f FPS", 1 / value)
					end),
					autoSize = "xy",
					-- placeholder
					font = "assets/toMesh/fonts/vcr_osd_mono/VCR_OSD_MONO_1.001.ttf",
					size = { 0, 0, 0, 0 },
				}),
				--[[bob_test = e("Image", {
					size = { 0.5, 0, 0.5, 0 },
					anchor = { 0.5, 0.5 },
					position = { 0.5, 0, 0.5, 0 },
					texture = fs.readFileSync("./assets/toMesh/images/icons/util/icon.bob", true),
					autoSize = "xy",
					interpolation = "Nearest Neighbor",
					fit = "contain",
				}),]]
			}),
		}),
	})
end
