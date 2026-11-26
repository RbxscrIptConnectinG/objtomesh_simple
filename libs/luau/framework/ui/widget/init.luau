--[[
	ui/widget/init.luau - The Widget class (and the parts that give it methods, in this folder): defaults, `create`, the constructors (ui.Frame, ui.Button, ...) and tree editing.

	The rest of the Widget methods are written in the other files, one subject each. Every one of them returns its methods
	in a `methods` table and this file installs them on the class (see the end of the file):
		textwidget.luau   text: font lookup, measuring, autoSize, SVG sources, drawing text
		textbox.luau      editable text: caret, selection, keys, clipboard
		layout.luau       list layouts and child placement
		draw.luau         outlines, body, content, overlay
		layerwidgets.luau layers of BOB images: canvas placement and "advanced" layers (child widgets)
]]

const textwidget = require("@self/textwidget")
const textbox = require("@self/textbox")
const layout = require("@self/layout")
const draw = require("@self/draw")
const layerwidgets = require("@self/layerwidgets")
const Sift = require("@pkgs/Sift")

const Widget: any = {}
Widget.__index = Widget

const DEFAULTS: { [string]: { [string]: any } } = require("../configs/widgets")

const function create(kind: string, props: { [string]: any }?): any
	const w: any = setmetatable({
		kind = kind, children = {}, visible = true, ZIndex = 0,
		position = { 0, 0 }, size = { 100, 100 }, anchor = { 0, 0 },
		ax = 0, ay = 0, aw = 0, ah = 0, scrollY = 0, contentW = 0, contentH = 0,
		textColor = { 1, 1, 1, 1 }, textSize = 16, align = "left", valign = "top", lineHeight = 1, textPadding = 0,
	}, Widget)
	for k, v in DEFAULTS[kind] do
		w[k] = if type(v) == "table" then Sift.Dictionary.copyDeep(v) else v -- nested tables (border, ...) are copied too: widgets must not share them
	end
	if props then
		for k, v in props do
			w[k] = v
		end
		if props.autoSize and props.size == nil then
			w.size = { 0, 0 } -- `size` is the minimum on automatic axes, so start from nothing
		end
	end
	return w
end

layerwidgets.setConstructor(create)

const function Frame(props: any?): any
	return create("Frame", props)
end

const function Button(props: any?): any
	return create("Button", props)
end

const function Image(props: any?): any
	return create("Image", props)
end

const function ModelView(props: any?): any
	return create("ModelView", props)
end

const function ViewportFrame(props: any?): any
	return create("ViewportFrame", props)
end

const function ScrollingFrame(props: any?): any
	return create("ScrollingFrame", props)
end

-- Text label. Without `size` it fits its text (autoSize "xy"); with `wrap = true` and a width it grows downward ("y").
const function Text(props: any?): any
	const p: any = props or {}
	const w = create("Text", p)
	if p.textScaled and p.size == nil then
		w.size = { 1, 0, 1, 0 } -- scaled text fills its parent unless told otherwise
	elseif p.size == nil then
		w.size = { 0, 0 } -- minimum size when the widget fits its text
	end
	if p.autoSize == nil then
		w.autoSize = if p.textScaled then false elseif p.size == nil then "xy" elseif p.wrap then "y" else false
	end
	return w
end

-- Editable text. Single-line by default (36px high); multiline = true gives a wrapping, vertically scrolling box.
const function TextBox(props: any?): any
	const p: any = props or {}
	const w = create("TextBox", p)
	w.text = tostring(w.text or "")
	if p.size == nil then
		w.size = { 240, if w.multiline then 120 else 36 }
	end
	if p.valign == nil then
		w.valign = if w.multiline then "top" else "middle"
	end
	w.caret, w.selAnchor = 0, 0 -- caret = number of characters before the cursor; selAnchor = other end of the selection
	w._sx, w._sy = 0, 0 -- scroll offsets
	return w
end

function Widget:add(child: any): any
	if child.parent then
		child:remove()
	end
	child.parent = self
	table.insert(self.children, child)
	return child
end

function Widget:remove()
	const p = self.parent
	if p then
		const i = table.find(p.children, self)
		if i then
			table.remove(p.children, i)
		end
		self.parent = nil
	end
end

function Widget:clear()
	for _, c in self.children do
		c.parent = nil
	end
	table.clear(self.children)
end

function Widget:getRect(): (number?, number?, number?, number?)
	return self.ax, self.ay, self.aw, self.ah
end

-- Mouse position relative to this widget's top-left corner (a vector, pixels); nil when the widget is not in a GUI yet.
-- Negative or beyond the widget's size when the mouse is outside it. Scrolling is not taken into account (the widget's own rect is the origin).
function Widget:getMousePosition(): vector?
	const gui = self.gui
	if gui == nil or self.ax == nil or self.ay == nil then
		return nil
	end
	const p = gui:getMousePosition()
	return vector.create(p.x - self.ax, p.y - self.ay, 0)
end

function Widget:setScroll(y: number)
	self.scrollY = math.clamp(y, 0, math.max(0, self.contentH - self.ah))
end

-- Install the methods written in the other files. A method may only be defined once.
for _, part in { { "textwidget", textwidget }, { "textbox", textbox }, { "layout", layout }, { "draw", draw }, { "layerwidgets", layerwidgets } } do
	for name, method in part[2].methods do
		if Widget[name] ~= nil then
			error(`ui: Widget:{name} is defined twice (again in {part[1]}.luau)`, 0)
		end
		Widget[name] = method
	end
end

return {
	create = create,
	Frame = Frame,
	Button = Button,
	Image = Image,
	ModelView = ModelView,
	ViewportFrame = ViewportFrame,
	ScrollingFrame = ScrollingFrame,
	Text = Text,
	TextBox = TextBox,
}
