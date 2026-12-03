--!strict
--[[
	ui/imgui/init.luau - Dear ImGui (through the vkui_imgui wrapper, ui/imgui/wrapper/vkui_imgui.cpp) for the vkui renderer: context, input from GLFW,
	drawing, and small helpers to build debug panels. Dear ImGui 1.91.2 or newer; 1.92 / 1.93 (dynamic fonts, texture requests) is what it is written for.

	const imgui = require("@libs/luau/framework/ui/imgui")
	const ctx = imgui.new(renderer, window, { library = "vkui_imgui.dll", fontPath = "my.ttf", fontSize = 15 })
	-- every frame, after the widgets are drawn (gui:addOverlay does exactly that):
	ctx:frame(dt, function(ui)
		ui:window("Hello", function()
			ui:text("some text")
			if ui:button("press") then print("pressed") end
			const on = ui:checkbox("flag", "flag1", true)      -- (label, state key, initial) -> current value
			const v = ui:slider("speed", "speed1", 0, 10, 5)    -- -> current value
		end, { x = 20, y = 20, autoSize = true })
	end)

	Values that live in your own variables: local v, changed = ui:editNumber("speed", "speed1", v) (also editBool / editText / editCombo; see "editors" below). propedit.luau builds
	a property editor for any table from them.

	Panels are callbacks: ui:window / ui:tree / ui:collapsing / ui:table / ui:child call Begin ... End around your function (also when it raises an error,
	which is caught and warned once), so the ImGui stack always stays balanced. Strings are converted to native memory (cached, so a label that does not
	change costs nothing after its first frame); state values (checkbox, slider, colour, text) live in native memory under the key you give.
	Most of the debugging overlay is in ui/imgui/debug.luau (require("@libs/luau/framework/ui/imgui/debug")).

	How the pixels get on screen: the wrapper turns ImGui's indexed draw lists into one plain triangle list + a list of {clip rect, first vertex, count,
	texture id} commands; each command becomes a renderer:setClipRect + renderer:triangles call. ImGui 1.92+ requests its font texture(s) itself
	(created, grown, updated glyph by glyph): frame() answers those requests with renderer:createTexture / updateTexture and destroys the replaced ones.
	Your own textures can be shown with ui:image(texture, w, h).

]]

const native = require("@self/native")
const ffi = zune.ffi

const imgui = {}

export type Options = {
	library: string?, -- vkui_imgui.dll / libvkui_imgui.so / libvkui_imgui.dylib
	fontPath: string?, -- .ttf / .otf for the UI font (default: ImGui's built-in font)
	fontSize: number?, -- pixels (default 15)
	iniFile: (string | boolean)?, -- where ImGui keeps window positions: a path, or true for "imgui.ini" (default: not saved)
	scale: number?, -- UI scale (1 = fontSize as given)
}

-- Flag and enum values, read from the library when the first context is created (ImGui renumbers them between versions):
-- imgui.WindowFlags.NoTitleBar, imgui.TreeFlags.Leaf, imgui.TableFlags.RowBg, imgui.Cond.FirstUseEver, imgui.Col.Text, ... (empty until imgui.new ran)
imgui.WindowFlags = {} :: { [string]: number }
imgui.TreeFlags = {} :: { [string]: number }
imgui.TableFlags = {} :: { [string]: number }
imgui.TableColumnFlags = {} :: { [string]: number }
imgui.InputTextFlags = {} :: { [string]: number }
imgui.SelectableFlags = {} :: { [string]: number }
imgui.ColorEditFlags = {} :: { [string]: number }
imgui.Cond = {} :: { [string]: number }
imgui.Col = {} :: { [string]: number }

const CONSTANT_GROUPS: { [string]: { [string]: number } } = {
	WindowFlags = imgui.WindowFlags,
	TreeNodeFlags = imgui.TreeFlags,
	TableFlags = imgui.TableFlags,
	TableColumnFlags = imgui.TableColumnFlags,
	InputTextFlags = imgui.InputTextFlags,
	SelectableFlags = imgui.SelectableFlags,
	ColorEditFlags = imgui.ColorEditFlags,
	Cond = imgui.Cond,
	Col = imgui.Col,
}

const FLT_MAX = 3.4028235e38
const FIRST_TEXTURE_ID = 16 -- ids below that are reserved for the wrapper (ImGui before 1.92 fixes its font texture id to 1)
const VERTEX_BYTES = 20
const COMMAND_BYTES = 32
const STRING_CACHE_LIMIT = 1500

const Context = {}
Context.__index = Context

export type WindowOptions = {
	x: number?,
	y: number?,
	w: number?,
	h: number?,
	autoSize: boolean?,
	flags: number?,
	bgAlpha: number?,
	open: string?,
}
export type ChildOptions = { w: number?, h: number?, border: boolean?, flags: number? }

type ContextData = {
	renderer: any,
	glfwWindow: any,
	info: any,
	strCache: { [string]: any },
	strCount: number,
	states: { [string]: any },
	known: { [string]: any }, -- the last value each edit* helper wrote to / read from its state (see Context._synced)
	textures: { [number]: any },
	ownedTextures: { [number]: boolean },
	textureIds: { [any]: number },
	nextTextureId: number,
	vertexBuffer: buffer,
	captureMouse: boolean,
	captureKeyboard: boolean,
	errors: { [string]: boolean },
	disconnect: { () -> () },
	mouse: (() -> (number?, number?))?,
	framesDrawn: number,
	lastVertices: number,
	lastCommands: number,
	lastErrorCount: number,
	version: string,
	versionNum: number,
	libraryPath: string,
	destroyed: boolean,
}
export type Context = typeof(setmetatable({} :: ContextData, Context))

const function allocNative(size: number): any
	const p = ffi.dupe(buffer.create(size)) -- zero-filled
	return p
end

const function initOn(p: any)
	p:writeu8(0, 1)
end
const function initOff(p: any)
	p:writeu8(0, 0)
end

function imgui.new(renderer: any, window: any, options: Options?): Context
	const o: Options = options or {}
	const path = native.open(o)
	const fn = native.fn

	const groups = native.constants()
	for group, target in CONSTANT_GROUPS do
		const values = groups[group]
		if values ~= nil then
			for name, value in values do
				target[name] = value
			end
		end
	end

	const self = (
		setmetatable(
			{
				renderer = renderer,
				glfwWindow = window,
				info = allocNative(48),
				strCache = {},
				strCount = 0,
				states = {},
				known = {},
				textures = {},
				ownedTextures = {},
				textureIds = setmetatable({}, { __mode = "k" }),
				nextTextureId = FIRST_TEXTURE_ID,
				vertexBuffer = buffer.create(VERTEX_BYTES * 4096),
				captureMouse = false,
				captureKeyboard = false,
				errors = {},
				disconnect = {},
				framesDrawn = 0,
				lastVertices = 0,
				lastCommands = 0,
				lastErrorCount = 0,
				version = "?",
				versionNum = 0,
				libraryPath = path,
				destroyed = false,
			} :: any,
			Context
		) :: any
	) :: Context

	self.version = native.readCString(fn("version")(), 32)
	self.versionNum = fn("versionNum")() :: number
	self.lastErrorCount = fn("errorCount")() :: number

	local fontArg: any = ffi.null
	if o.fontPath ~= nil then
		fontArg = self:_cstr(o.fontPath)
	end
	local iniArg: any = ffi.null
	if type(o.iniFile) == "string" then
		iniArg = self:_cstr(o.iniFile)
	elseif o.iniFile == true then
		iniArg = self:_cstr("imgui.ini")
	end
	const result = fn("init")(fontArg, o.fontSize or 15, iniArg) :: number
	if result == 0 then
		error("imgui: vk_init failed (could not create the ImGui context)", 2)
	elseif result == 2 then
		warn(`imgui: could not load the font {o.fontPath}; using the built-in font`)
	end
	if o.scale ~= nil then
		fn("setScale")(o.scale)
	end
	return self
end

-- C string (NUL-terminated native copy). Cached; the cache is dropped now and then (end of a frame once it grew big), so do not keep these pointers.
function Context._cstr(self: Context, s: string): any
	local c = self.strCache[s]
	if c ~= nil then
		return c
	end
	const b = buffer.create(#s + 1)
	buffer.writestring(b, 0, s)
	c = ffi.dupe(b)
	self.strCache[s] = c
	self.strCount += 1
	return c
end

function Context._endStrings(self: Context)
	if self.strCount > STRING_CACHE_LIMIT then
		for _, p in self.strCache do
			ffi.free(p)
		end
		table.clear(self.strCache)
		self.strCount = 0
	end
end

function Context._state(self: Context, key: string, size: number, init: (any) -> ()): any
	local s = self.states[key]
	if s == nil then
		s = allocNative(math.max(size, 4))
		init(s)
		self.states[key] = s
	end
	return s
end

function Context._guard(self: Context, where: string, fn: () -> ())
	const ok, err = (xpcall :: any)(fn, function(e: any)
		return debug.traceback(tostring(e), 2)
	end)
	if not ok and not self.errors[where] then
		self.errors[where] = true
		warn(`imgui: error in {where}: {tostring(err)}`)
	end
end

---------------------------------------------------------------------------
-- textures (yours, and the ones ImGui asks for)
---------------------------------------------------------------------------

-- Makes a renderer texture usable in ImGui (ui:image does this by itself). Returns its id; the texture stays yours (destroy it with texture:destroy()).
function Context.registerTexture(self: Context, tex: any): number
	local id = self.textureIds[tex]
	if id ~= nil then
		return id
	end
	id = self.nextTextureId
	self.nextTextureId += 1
	self.textures[id] = tex
	self.textureIds[tex] = id
	return id
end

function Context.unregisterTexture(self: Context, tex: any)
	const id = self.textureIds[tex]
	if id ~= nil then
		self.textures[id] = nil
		self.textureIds[tex] = nil
	end
end

-- Answers the create / update / destroy requests ImGui collected in render() (see vk_render in the wrapper).
function Context._textures(self: Context, count: number)
	const fn = native.fn
	const info = self.info
	const r = self.renderer
	for i = 0, count - 1 do
		if fn("textureInfo")(i, info) ~= 0 then
			const kind = info:readi32(4)
			const known = info:readi32(36) -- the id it already has (0 = none yet)
			if kind == 0 then
				const w, h = info:readi32(8), info:readi32(12)
				const pixels = fn("texturePixels")(i, 0, 0, w, h)
				if pixels ~= nil then
					const rgba = buffer.create(w * h * 4)
					pixels:read(0, rgba, 0, w * h * 4)
					const tex = r:createTexture(w, h, rgba)
					local id = known
					if id == 0 then
						id = self.nextTextureId
						self.nextTextureId += 1
					end
					self.textures[id] = tex
					self.textureIds[tex] = id
					self.ownedTextures[id] = true
					fn("textureDone")(i, id)
				end
			elseif kind == 1 then
				const tex = self.textures[known]
				if tex ~= nil then
					const x, y, w, h = info:readi32(16), info:readi32(20), info:readi32(24), info:readi32(28)
					const pixels = fn("texturePixels")(i, x, y, w, h)
					if pixels ~= nil then
						const rgba = buffer.create(w * h * 4)
						pixels:read(0, rgba, 0, w * h * 4)
						r:updateTexture(tex, x, y, w, h, rgba)
					end
				end
				fn("textureDone")(i, 0)
			else
				const tex = self.textures[known]
				if tex ~= nil then
					self.textures[known] = nil
					self.textureIds[tex] = nil
					self.ownedTextures[known] = nil
					tex:destroy()
				end
				fn("textureDone")(i, 0)
			end
		end
	end
end

---------------------------------------------------------------------------
-- widgets
---------------------------------------------------------------------------

-- Window with a body callback. opts: x, y, w, h (first use), autoSize, flags, bgAlpha, open = state key (adds a close button; returns false once it is closed).
function Context.window(self: Context, title: string, body: () -> (), opts: WindowOptions?): boolean
	const o: WindowOptions = opts or {}
	const fn = native.fn
	if o.x ~= nil and o.y ~= nil then
		fn("setNextWindowPos")(o.x, o.y, imgui.Cond.FirstUseEver)
	end
	if o.w ~= nil and o.h ~= nil then
		fn("setNextWindowSize")(o.w, o.h, imgui.Cond.FirstUseEver)
	end
	if o.bgAlpha ~= nil then
		fn("setNextWindowBgAlpha")(o.bgAlpha)
	end
	const flags = (o.flags or 0) + (if o.autoSize then imgui.WindowFlags.AlwaysAutoResize else 0)
	const openState: any = if o.open ~= nil then self:_state("open:" .. o.open, 1, initOn) else ffi.null
	const visible = fn("begin")(self:_cstr(title), openState, flags) ~= 0
	if visible then
		self:_guard(title, body)
	end
	fn("end")()
	if o.open ~= nil then
		return (openState :: any):readu8(0) ~= 0
	end
	return true
end

-- Scrollable sub-region with its own body (ImGui requires EndChild whether or not it is visible; that is handled here).
function Context.child(self: Context, id: string, body: () -> (), opts: ChildOptions?)
	const o: ChildOptions = opts or {}
	const fn = native.fn
	const visible = fn("beginChild")(
		self:_cstr(id),
		o.w or 0,
		o.h or 0,
		if o.border == false then 0 else 1,
		o.flags or 0
	) ~= 0
	if visible then
		self:_guard(id, body)
	end
	fn("endChild")()
end

-- Inside a child / window: keeps the view at the bottom while it already is there (call after adding the lines of a log).
function Context.stickToBottom(_self: Context)
	const fn = native.fn
	if (fn("scrollY")() :: number) >= (fn("scrollMaxY")() :: number) - 1 then
		fn("setScrollHereY")(1)
	end
end

function Context.setOpen(self: Context, key: string, open: boolean)
	const s = self:_state("open:" .. key, 1, initOn)
	s:writeu8(0, if open then 1 else 0)
end

function Context.isOpen(self: Context, key: string): boolean
	const s = self:_state("open:" .. key, 1, initOn)
	return s:readu8(0) ~= 0
end

function Context.text(self: Context, s: string, color: { number }?)
	if color ~= nil then
		native.fn("textColored")(self:_cstr(s), color[1] or 1, color[2] or 1, color[3] or 1, color[4] or 1)
	else
		native.fn("text")(self:_cstr(s))
	end
end

function Context.textWrapped(self: Context, s: string)
	native.fn("textWrapped")(self:_cstr(s))
end

function Context.textDisabled(self: Context, s: string)
	native.fn("textDisabled")(self:_cstr(s))
end

-- Separator line with a label
function Context.heading(self: Context, s: string)
	native.fn("separatorText")(self:_cstr(s))
end

-- Tooltip for the item that was just added (shown while it is hovered)
function Context.tooltip(self: Context, s: string)
	native.fn("setItemTooltip")(self:_cstr(s))
end

function Context.separator(_self: Context)
	native.fn("separator")()
end

function Context.sameLine(_self: Context)
	native.fn("sameLine")(0, -1)
end

function Context.button(self: Context, label: string): boolean
	return native.fn("button")(self:_cstr(label), 0, 0) ~= 0
end

function Context.checkbox(self: Context, label: string, key: string, initial: boolean?): boolean
	const s = self:_state("bool:" .. key, 1, function(p: any)
		p:writeu8(0, if initial then 1 else 0)
	end)
	native.fn("checkbox")(self:_cstr(label), s)
	return s:readu8(0) ~= 0
end

function Context.setBool(self: Context, key: string, value: boolean)
	self:_state("bool:" .. key, 1, initOff):writeu8(0, if value then 1 else 0)
end

function Context.slider(self: Context, label: string, key: string, min: number, max: number, initial: number?): number
	const s = self:_state("float:" .. key, 4, function(p: any)
		p:writef32(0, initial or min)
	end)
	native.fn("sliderFloat")(self:_cstr(label), s, min, max, self:_cstr("%.3f"))
	return s:readf32(0)
end

function Context.sliderInt(
	self: Context,
	label: string,
	key: string,
	min: number,
	max: number,
	initial: number?
): number
	const s = self:_state("int:" .. key, 4, function(p: any)
		p:writei32(0, initial or min)
	end)
	native.fn("sliderInt")(self:_cstr(label), s, min, max)
	return s:readi32(0)
end

-- Drop-down list; items are the labels, the result is the selected index (1-based).
function Context.combo(self: Context, label: string, key: string, items: { string }, initial: number?): number
	const s = self:_state("combo:" .. key, 4, function(p: any)
		p:writei32(0, (initial or 1) - 1)
	end)
	native.fn("combo")(self:_cstr(label), s, self:_cstr(table.concat(items, "\0") .. "\0")) -- the list ends with two NULs (the second one is the C string's)
	return s:readi32(0) + 1
end

-- Single-line text field; returns its current text.
function Context.inputText(self: Context, label: string, key: string, initial: string?, maxLength: number?): string
	const size = (maxLength or 255) + 1
	const s = self:_state("text:" .. key, size, function(p: any)
		if initial ~= nil and initial ~= "" then
			const src = buffer.fromstring(initial)
			p:write(0, src, 0, math.min(buffer.len(src), size - 1))
		end
	end)
	native.fn("inputText")(self:_cstr(label), s, size, 0)
	const tmp = buffer.create(size)
	s:read(0, tmp, 0, size)
	local n = 0
	while n < size and buffer.readu8(tmp, n) ~= 0 do
		n += 1
	end
	return buffer.readstring(tmp, 0, n)
end

-- colour {r,g,b,a} 0..1 edited in place; returns true when it changed. flags: imgui.ColorEditFlags (NoAlpha: then only r, g, b are read and written back)
function Context.colorEdit(self: Context, label: string, key: string, color: { number }, flags: number?): boolean
	const s = self:_state("color:" .. key, 16, function() end)
	for i = 1, 4 do
		s:writef32((i - 1) * 4, color[i] or 1) -- the table is the truth (it may have been changed from outside)
	end
	const changed = native.fn("colorEdit4")(self:_cstr(label), s, flags or 0) ~= 0
	if changed then
		for i = 1, 4 do
			color[i] = s:readf32((i - 1) * 4)
		end
	end
	return changed
end

---------------------------------------------------------------------------
-- editors for values that live outside ImGui (a widget's props, a config table)
---------------------------------------------------------------------------
-- checkbox / slider / ... above keep their value in native memory (the state is the truth). These keep it in YOUR variable: you pass the current value every
-- frame and get (value, changed) back. The native state is only overwritten when your value differs from what the helper saw last (it remembers that per
-- key), so a change made elsewhere shows up at once while typing or dragging is never fought. `key` names the state; use the same key for the same row
-- and different keys for rows that are on screen at the same time. Pair every field with a label that is unique in its ID scope ("##v" hides it).

-- true when the state for `key` has to be rewritten with `value` (it was not the last value seen)
function Context._synced(self: Context, key: string, value: any): boolean
	if self.known[key] == value then
		return false
	end
	self.known[key] = value
	return true
end

const function readText(p: any, size: number): string
	const tmp = buffer.create(size)
	p:read(0, tmp, 0, size)
	local n = 0
	while n < size and buffer.readu8(tmp, n) ~= 0 do
		n += 1
	end
	return buffer.readstring(tmp, 0, n)
end

function Context.editBool(self: Context, label: string, key: string, value: boolean): (boolean, boolean)
	const s = self:_state("ebool:" .. key, 1, initOff)
	if self:_synced("ebool:" .. key, value) then
		s:writeu8(0, if value then 1 else 0)
	end
	const changed = native.fn("checkbox")(self:_cstr(label), s) ~= 0
	if changed then
		const v = s:readu8(0) ~= 0
		self.known["ebool:" .. key] = v
		return v, true
	end
	return value, false
end

-- Drag field (drag with the mouse, or Ctrl+click and type); no limits. speed: units per pixel (default: 1% of the value, at least 0.01); fmt: printf format.
function Context.editNumber(
	self: Context,
	label: string,
	key: string,
	value: number,
	speed: number?,
	fmt: string?
): (number, boolean)
	const s = self:_state("enum:" .. key, 4, function() end)
	if self:_synced("enum:" .. key, value) then
		s:writef32(0, value)
	end
	const step = speed or math.max(math.abs(value) * 0.01, 0.01)
	const changed = native.fn("dragFloat")(self:_cstr(label), s, step, 0, 0, self:_cstr(fmt or "%.4g")) ~= 0
	if changed then
		const v = s:readf32(0)
		self.known["enum:" .. key] = v
		return v, true
	end
	return value, false
end

-- Single-line text field of up to maxLength bytes (default 1023); returns (text, changed). Longer values are not editable here (they would be cut): the caller checks.
function Context.editText(
	self: Context,
	label: string,
	key: string,
	value: string,
	maxLength: number?
): (string, boolean)
	const size = (maxLength or 1023) + 1
	const stateKey = `etext:{key}:{size}`
	const s = self:_state(stateKey, size, function() end)
	if self:_synced(stateKey, value) then
		const tmp = buffer.create(size)
		buffer.writestring(tmp, 0, string.sub(value, 1, size - 1))
		s:write(0, tmp, 0, size)
	end
	const changed = native.fn("inputText")(self:_cstr(label), s, size, 0) ~= 0
	if changed then
		const v = readText(s, size)
		self.known[stateKey] = v
		return v, true
	end
	return value, false
end

-- Drop-down list; index is 1-based (0 or out of range shows an empty box). Returns (index, changed).
function Context.editCombo(
	self: Context,
	label: string,
	key: string,
	items: { string },
	index: number
): (number, boolean)
	const s = self:_state("ecombo:" .. key, 4, function() end)
	if self:_synced("ecombo:" .. key, index) then
		s:writei32(0, index - 1)
	end
	const changed = native.fn("combo")(self:_cstr(label), s, self:_cstr(table.concat(items, "\0") .. "\0")) ~= 0
	if changed then
		const v = s:readi32(0) + 1
		self.known["ecombo:" .. key] = v
		return v, true
	end
	return index, false
end

-- Width of the next item in pixels; negative = that much short of the right edge (-1 fills the row, -30 leaves room for a small button)
function Context.itemWidth(_self: Context, width: number)
	native.fn("setNextItemWidth")(width)
end

function Context.smallButton(self: Context, label: string): boolean
	return native.fn("smallButton")(self:_cstr(label)) ~= 0
end

-- Width left in the current row / cell, in pixels
function Context.availWidth(_self: Context): number
	return native.fn("contentAvailX")() :: number
end

function Context.hovered(_self: Context): boolean
	return native.fn("isItemHovered")() ~= 0
end

-- Table for property lists: a fixed "name" column (keyWidth px, resizable) and a "value" column that takes the rest, no header.
-- In body use nextRow() + nextColumn() for the name cell, then nextColumn() for the value cell (or treeRow).
function Context.propertyTable(self: Context, id: string, body: () -> (), keyWidth: number?)
	const fn = native.fn
	const flags = imgui.TableFlags.RowBg + imgui.TableFlags.BordersInnerV + imgui.TableFlags.Resizable
	if fn("beginTable")(self:_cstr(id), 2, flags, 0, 0) ~= 0 then
		fn("tableSetupColumn")(self:_cstr("name"), imgui.TableColumnFlags.WidthFixed, keyWidth or 150)
		fn("tableSetupColumn")(self:_cstr("value"), imgui.TableColumnFlags.WidthStretch, 0)
		self:_guard(id, body)
		fn("endTable")()
	end
end

function Context.nextRow(_self: Context)
	native.fn("tableNextRow")()
end

function Context.nextColumn(_self: Context)
	native.fn("tableNextColumn")()
end

-- Tree node in the name cell of a property table. `cell` fills the value cell of the same row (it runs whether or not the node is open); `body` adds the
-- child rows while it is open. Wrap the call in pushId / popId when labels repeat.
function Context.treeRow(self: Context, label: string, flags: number, cell: () -> (), body: () -> ())
	const fn = native.fn
	const open = fn("treeNodeEx")(self:_cstr(label), flags) ~= 0
	fn("tableSetColumnIndex")(1)
	self:_guard(label .. ":cell", cell)
	if open then
		self:_guard(label, body)
		fn("treePop")()
	end
end

-- Collapsing header; the body runs while it is open.
function Context.collapsing(self: Context, label: string, body: () -> (), defaultOpen: boolean?)
	if
		native.fn("collapsingHeader")(self:_cstr(label), if defaultOpen then imgui.TreeFlags.DefaultOpen else 0) ~= 0
	then
		self:_guard(label, body)
	end
end

-- Tree node (pushes an ID scope); the body runs while it is open. Returns true when the label was clicked (see selectable trees in debug.luau).
function Context.tree(self: Context, label: string, body: () -> (), flags: number?): boolean
	const fn = native.fn
	const open = fn("treeNodeEx")(self:_cstr(label), flags or 0) ~= 0
	const clicked = fn("isItemClicked")(0) ~= 0
	if open then
		self:_guard(label, body)
		fn("treePop")()
	end
	return clicked
end

function Context.selectable(self: Context, label: string, selected: boolean): boolean
	return native.fn("selectable")(self:_cstr(label), if selected then 1 else 0, 0, 0, 0) ~= 0
end

function Context.pushId(self: Context, id: string)
	native.fn("pushIdStr")(self:_cstr(id))
end

function Context.popId(_self: Context)
	native.fn("popId")()
end

-- Table with `columns` columns; headers optional (flags default: row background + borders). body() uses row(...).
function Context.table(self: Context, id: string, columns: number, body: () -> (), headers: { string }?, flags: number?)
	const fn = native.fn
	const tableFlags = flags or (imgui.TableFlags.RowBg + imgui.TableFlags.Borders)
	if fn("beginTable")(self:_cstr(id), columns, tableFlags, 0, 0) ~= 0 then
		if headers ~= nil then
			for _, h in headers do
				fn("tableSetupColumn")(self:_cstr(h), 0, 0)
			end
			fn("tableHeadersRow")()
		end
		self:_guard(id, body)
		fn("endTable")()
	end
end

function Context.row(self: Context, ...: any)
	const fn = native.fn
	fn("tableNextRow")()
	for _, cell in { ... } do
		fn("tableNextColumn")()
		fn("text")(self:_cstr(tostring(cell)))
	end
end

function Context.kv(self: Context, key: string, value: any)
	self:row(key, value)
end

-- Line graph of up to 512 values
function Context.plot(self: Context, label: string, key: string, values: { number }, height: number?)
	const n = math.min(#values, 512)
	if n == 0 then
		return
	end
	const s = self:_state("plot:" .. key, 512 * 4, function() end)
	for i = 1, n do
		s:writef32((i - 1) * 4, values[i])
	end
	native.fn("plotLines")(self:_cstr(label), s, n, ffi.null, FLT_MAX, FLT_MAX, 0, height or 0)
end

function Context.progress(_self: Context, fraction: number)
	native.fn("progressBar")(math.clamp(fraction, 0, 1), 0, 0, ffi.null)
end

-- A renderer texture (Renderer:createTexture / loadImage ...) as a w x h picture. uv: { u0, v0, u1, v1 } (default the whole texture).
function Context.image(self: Context, tex: any, w: number, h: number, uv: { number }?)
	const id = if type(tex) == "number" then tex :: number else self:registerTexture(tex)
	const c = uv or {}
	native.fn("image")(id, w, h, c[1] or 0, c[2] or 0, c[3] or 1, c[4] or 1)
end

function Context.metricsWindow(self: Context, key: string)
	const s = self:_state("open:" .. key, 1, initOff)
	if s:readu8(0) ~= 0 then
		native.fn("showMetrics")(s)
	end
end

function Context.demoWindow(self: Context, key: string)
	const s = self:_state("open:" .. key, 1, initOff)
	if s:readu8(0) ~= 0 then
		native.fn("showDemo")(s)
	end
end

-- Numbers for debug panels: { framerate (ImGui's), commands + vertices (last frame, as drawn), textures (all known), ownedTextures (the ones ImGui asked for) }
function Context.stats(
	self: Context
): { framerate: number, commands: number, vertices: number, textures: number, ownedTextures: number }
	local textures, owned = 0, 0
	for id in self.textures do
		textures += 1
		if self.ownedTextures[id] then
			owned += 1
		end
	end
	return {
		framerate = native.fn("framerate")() :: number,
		commands = self.lastCommands,
		vertices = self.lastVertices,
		textures = textures,
		ownedTextures = owned,
	}
end

function Context.setScale(_self: Context, scale: number)
	native.fn("setScale")(scale)
end

function Context.setStyle(_self: Context, name: string)
	if name == "light" then
		native.fn("styleLight")()
	elseif name == "classic" then
		native.fn("styleClassic")()
	else
		native.fn("styleDark")()
	end
end

---------------------------------------------------------------------------
-- input
---------------------------------------------------------------------------

-- Feeds mouse, keyboard and text from the GLFW window to ImGui. getMouse() returns the cursor in framebuffer pixels (nil: no cursor).
-- Stores the function that undoes a window:connect(). (A separate function because `window` is typed `any`, which table.insert's overloads can't take a call result for.)
const function keep(list: { () -> () }, disconnect: () -> ())
	table.insert(list, disconnect)
end

function Context.connectInput(self: Context, getMouse: () -> (number?, number?))
	const fn = native.fn
	self.mouse = getMouse
	const window = self.glfwWindow -- (not `window`: that is the name of the ImGui window method)
	keep(
		self.disconnect,
		window:connect("mouseButton", function(_, button, action)
			if button >= 0 and button <= 4 then
				fn("mouseButton")(button, if action ~= 0 then 1 else 0)
			end
		end)
	)
	keep(
		self.disconnect,
		window:connect("scroll", function(_, dx, dy)
			fn("mouseWheel")(dx, dy)
		end)
	)
	keep(
		self.disconnect,
		window:connect("char", function(_, cp)
			fn("char")(cp)
		end)
	)
	keep(
		self.disconnect,
		window:connect("key", function(_, key, _scancode, action)
			if action ~= 2 then -- ImGui makes its own key repeats
				fn("key")(key, if action ~= 0 then 1 else 0)
			end
		end)
	)
end

---------------------------------------------------------------------------
-- frame
---------------------------------------------------------------------------

-- Draws what the last render() produced: one renderer:triangles call per ImGui draw command.
function Context._submit(self: Context)
	const fn = native.fn
	const r = self.renderer
	const commands = fn("build")() :: number
	if commands == 0 then
		self.lastVertices = 0
		self.lastCommands = 0
		return
	end
	const vertices = fn("vertexCount")() :: number
	const vertexData = fn("vertices")()
	const commandData = fn("commands")()
	if vertexData == nil or commandData == nil then
		return
	end
	const bytes = vertices * VERTEX_BYTES
	if buffer.len(self.vertexBuffer) < bytes then
		self.vertexBuffer = buffer.create(math.max(bytes, buffer.len(self.vertexBuffer) * 2))
	end
	vertexData:read(0, self.vertexBuffer, 0, bytes)
	local drawn = 0
	for i = 0, commands - 1 do
		const base = i * COMMAND_BYTES
		const count = commandData:readi32(base + 20)
		const tex = self.textures[commandData:readu32(base + 24)]
		if count > 0 and tex ~= nil then
			const x1, y1 = commandData:readf32(base), commandData:readf32(base + 4)
			const x2, y2 = commandData:readf32(base + 8), commandData:readf32(base + 12)
			r:setClipRect({ x1, y1, x2 - x1, y2 - y1 })
			r:triangles(tex, self.vertexBuffer, count, commandData:readi32(base + 16) * VERTEX_BYTES)
			drawn += count
		end
	end
	self.lastVertices = drawn
	self.lastCommands = commands
end

-- The library logs failed ImGui assertions instead of aborting; report each new one once.
function Context._pollErrors(self: Context)
	const count = native.fn("errorCount")() :: number
	if count ~= self.lastErrorCount then
		self.lastErrorCount = count
		warn("imgui: assertion failed: " .. native.readCString(native.fn("lastError")(), 400))
	end
end

-- One ImGui frame: body(self) builds the panels; the result is drawn through the renderer.
function Context.frame(self: Context, dt: number, body: (Context) -> ())
	const fn = native.fn
	const r = self.renderer
	local mx, my = -FLT_MAX, -FLT_MAX
	if self.mouse ~= nil then
		const x, y = (self.mouse :: () -> (number?, number?))()
		if x ~= nil and y ~= nil then
			mx, my = x, y
		end
	end
	fn("newFrame")(r.width, r.height, dt, mx, my)
	self:_guard("frame", function()
		body(self)
	end)
	self.captureMouse = fn("isAnyWindowHovered")() ~= 0 or fn("isAnyItemActive")() ~= 0
	self.captureKeyboard = fn("isAnyItemActive")() ~= 0 or fn("wantTextInput")() ~= 0
	const requests = fn("render")() :: number
	self:_guard("textures", function()
		self:_textures(requests)
	end)
	self:_guard("submit", function()
		self:_submit()
	end)
	self:_pollErrors()
	self:_endStrings()
	self.framesDrawn += 1
end

function Context.destroy(self: Context)
	if self.destroyed then
		return
	end
	self.destroyed = true
	for _, d in self.disconnect do
		d()
	end
	table.clear(self.disconnect)
	native.fn("shutdown")()
	for id in self.ownedTextures do
		const tex = self.textures[id]
		if tex ~= nil then
			tex:destroy()
		end
	end
	table.clear(self.ownedTextures)
	table.clear(self.textures)
	for _, p in self.strCache do
		ffi.free(p)
	end
	table.clear(self.strCache)
	self.strCount = 0
	for _, p in self.states do
		ffi.free(p)
	end
	table.clear(self.states)
	ffi.free(self.info)
end

return imgui
