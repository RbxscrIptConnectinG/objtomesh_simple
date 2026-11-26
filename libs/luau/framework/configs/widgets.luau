--[[
	configs/widgets.luau - Default props of every widget kind (Frame, Button, ...). ui/widget/init.luau copies these into each new widget
	before the props passed to the constructor are applied. Colours are {r, g, b, a} in 0..1.
]]

return {
	Frame = { color = { 0.15, 0.16, 0.2, 1 }, interactive = false },
	Text = { color = { 0, 0, 0, 0 }, interactive = false },
	TextBox = {
		color = { 0.09, 0.1, 0.13, 1 }, interactive = true, editable = true, multiline = false, text = "", placeholder = "",
		textPadding = 8, border = { width = 2, color = { 1, 1, 1, 0.15 } },
		focusColor = { 0.35, 0.6, 1, 1 }, selectionColor = { 0.25, 0.45, 0.9, 0.55 }, placeholderColor = { 1, 1, 1, 0.35 },
	},
	Button = {
		color = { 0.25, 0.45, 0.85, 1 }, hoverColor = { 0.33, 0.53, 0.93, 1 },
		pressedColor = { 0.18, 0.35, 0.7, 1 }, disabledColor = { 0.3, 0.3, 0.33, 1 }, interactive = true,
		align = "center", valign = "middle", textPadding = 6,
	},
	Image = { color = { 1, 1, 1, 1 }, interactive = false, fit = "stretch" },
	ModelView = {
		color = { 0.05, 0.05, 0.07, 1 }, modelColor = { 0.8, 0.8, 0.88, 1 }, interactive = true,
		yaw = 0.6, pitch = 0.35, zoom = 1, fov = 0.8, autoRotate = 0.5, zoomable = false, doubleSided = true,
	},
	ViewportFrame = { color = { 0.05, 0.05, 0.07, 1 }, interactive = false },
	ScrollingFrame = {
		color = { 0.12, 0.13, 0.16, 1 }, interactive = true, scrollbarColor = { 1, 1, 1, 0.06 },
		thumbColor = { 1, 1, 1, 0.35 }, scrollSpeed = 48,
	},
}
