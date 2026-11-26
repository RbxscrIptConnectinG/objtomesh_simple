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

export type props = {}
export type state = {}

const padding = 16 / 2

return function(props: props, state: state)
	const App = reactVkui.useApp()
	const renderer = reactVkui.useRenderer()
	const GUI = reactVkui.useGui()
	const FMOD = reactFMOD.useFmod()
	const producer = reactReflex.useProducer()
	const selected: number = reactReflex.useSelector(function(state)
		return state.intro.transparency
	end)
	if selected < 3 then
		return
	end
	return e("Frame", {
		size = { 1, 0, 1, 0 },
		anchor = { 0.5, 0.5 },
		position = { 0.5, 0, 0.5, 0 },
		backgroundTransparency = 0,
		border = { width = padding / 2, color = { 1, 1, 1, 0 } },
	}, {
		padding = e("Frame", {
			size = { 1, -padding, 1, -padding },
			anchor = { 0.5, 0.5 },
			position = { 0.5, 0, 0.5, 0 },
			backgroundTransparency = 1,
			effects = {
				[1] = {
					name = "listLayout",
					props = {
						fillDirection = "horizontal",
						wraps = true,
						padding = 0,
						--verticalFlex = "Fill",
						--horizontalFlex = "Fill",
						itemLineAlignment = "Automatic",
					},
				},
			},
		}, {

			scroll = e("ScrollingFrame", {
				size = { 0.3, 0, 1, 0 },
				anchor = { 0, 0.5 },
				position = { 0, 0, 0.5, 0 },
				effects = {
					[1] = {
						name = "listLayout",
						props = {
							fillDirection = "vertical",
							wraps = true,
							padding = 0,
							itemLineAlignment = "Automatic",
						},
					},
					[2] = {
						name = "outline",
						props = {
							color = { 1, 1, 1, 0.15 },
							thickness = padding / 2,
							lineJoin = "Miter",
						},
					},
				},
			}, {
				button = e("Button", {
					size = { 1, 0, 0.1, 0 },
				}),
			}),
		}),
	})
end
