--!strict
--[[
	ui/imgui/debug.luau - the debugging overlay of vkui, built with Dear ImGui (ui/imgui/init.luau). Toggle with F3.

	const debugOverlay = require("@libs/luau/framework/ui/imgui/debug")
	const dbg = debugOverlay.attach(app.gui, app.window, app.renderer, { library = "vkui_imgui.dll" })
	-- or: ui.createApp({ debug = { library = "vkui_imgui.dll" } })  ->  app.debug

	dbg:toggle() / dbg:show() / dbg:hide()
	dbg:addPanel("My panel", function(ui) ui:text("hi") end)     -- your own window next to the built-in ones (ui = imgui Context, see ui/imgui/init.luau)
	dbg:addWorld("my scene", world)                              -- a scene for the Bake panel that is not shown in a ViewportFrame

	Panels
	  Renderer   sizes (window / framebuffer / swapchain), presentation (composite alpha), vertex budget, and a TRANSPARENCY LAB: re-apply the transparent-window setup
	             in each mode, force a frame refresh, hide + show the window, edit the clear colour, draw alpha test patches - to see what the desktop really shows.
	  Widgets    tree of every widget with its rectangle, z, effects and shaders; the selected (or hovered) widget is outlined on screen. The selected widget's
	             props can be edited live, new ones added and existing ones removed (ui/imgui/propedit.luau: checkboxes, drag fields, text fields, drop-downs for
	             names like align / fit, colour pickers, nested tables for border / effects / shaders ...).
	  Performance  frame time graph, FPS, Lua memory, native memory held through zune.ffi (modded Zune: ffi.stats) and a button for ffi.collect().
	  Input      cursor, hovered / pressed / focused widget, a log of the last input events.
	  Screenshot the whole window (this panel included) at any size, above the monitor's too: a layered .bob (a layer per widget and per overlay) and / or a flat .png,
	             see ui/screenshot.luau. The files are written after the next frame is drawn.
	  Bake       the lightmap bake (all methods and their options, time-sliced with a progress bar) and the shadow bake of a scene, with unbake buttons and the code that
	             repeats the bake: to fine tune them live, see ui/imgui/bakepanel.luau. The scene is found in the ViewportFrame widgets, or added with dbg:addWorld(name, world).
	  ImGui      version, library, textures, UI scale and style; Dear ImGui's own metrics and demo windows.
	While the cursor is over an ImGui window the app's own widgets do not get the mouse (and while a text field of ImGui is active, not the keyboard).

	Untested. Needs the vkui_imgui library (ui/imgui/wrapper/vkui_imgui.cpp, build tutorial: ui/imgui/BUILD.md). The overlay shares the renderer's per-frame
	vertex budget (Options.maxVertices, default 65536): if the ImGui demo window gets cut off, raise it (Renderer panel: "vertices dropped").
]]

const imgui = require("../imgui")
const propedit = require("./propedit")
const bakepanel = require("./bakepanel")
const windowtheme = require("../window/theme")
const screenshot = require("@libs/luau/framework/ui/screenshot")

-- ffi.stats / ffi.collect exist in the modded Zune only (see performancePanel)
const ffiAny: any = zune.ffi
const ffiStats: (() -> any)? = ffiAny.stats
const ffiCollect: (() -> number)? = ffiAny.collect
local lastCollected: number? = nil

const debugOverlay = {}

export type Options = {
	library: string?, fontPath: string?, fontSize: number?,
	iniFile: (string | boolean)?, -- keep ImGui window positions in this file (true = "imgui.ini"); default: not saved
	scale: number?, -- UI scale (default 1)
	key: number?, -- GLFW key code that toggles the overlay (default F3 = 292)
	visible: boolean?, -- start visible (default false)
}

const Debug = {}
Debug.__index = Debug

type DebugData = {
	gui: any, window: any, renderer: any, ctx: any,
	visible: boolean, frameTimes: { number }, events: { string },
	panels: { { title: string, body: (any) -> (), opts: any } },
	selected: any, patches: boolean, highlightHover: boolean, nodeBudget: number, uiScale: number, styleIndex: number,
	disconnect: { () -> () }, removeOverlay: (() -> ())?, lastMessage: string, shotStatus: any, bake: bakepanel.Panel,
}
export type Debug = typeof(setmetatable({} :: DebugData, Debug))

const COMPOSITE_NAMES: { { bit: number, name: string } } = {
	{ bit = 1, name = "opaque" }, { bit = 2, name = "pre-multiplied" }, { bit = 4, name = "post-multiplied" }, { bit = 8, name = "inherit" },
}

const function compositeNames(mask: number): string
	const names: { string } = {}
	for _, entry in COMPOSITE_NAMES do
		if bit32.btest(mask, entry.bit) then
			table.insert(names, entry.name)
		end
	end
	return if #names > 0 then table.concat(names, ", ") else "none"
end

const function fmt(n: number?): string
	if n == nil then
		return "-"
	end
	if n == math.floor(n) then
		return tostring(n)
	end
	return string.format("%.2f", n)
end

const RED = { 1, 0.35, 0.35, 1 }
const GRAY = { 0.65, 0.65, 0.7, 1 }
const ORANGE = { 1, 0.7, 0.3, 1 }

const function drawFrame(r: any, x: number, y: number, w: number, h: number, t: number, c: { number })
	r:quad(x, y, w, t, c[1], c[2], c[3], c[4])
	r:quad(x, y + h - t, w, t, c[1], c[2], c[3], c[4])
	r:quad(x, y + t, t, h - 2 * t, c[1], c[2], c[3], c[4])
	r:quad(x + w - t, y + t, t, h - 2 * t, c[1], c[2], c[3], c[4])
end

-- Alpha test patches in the bottom-left corner: opaque / 50% / 25% red, a half-transparent white and black, and a fully transparent quad with a frame.
-- Over a see-through window the desktop must show through the translucent ones; a black or white box where it should not means the alpha is ignored.
const function drawPatches(r: any)
	const x0, y0 = 16, r.height - 80
	const alphas = { 1, 0.5, 0.25 }
	for i, a in alphas do
		r:quad(x0 + (i - 1) * 56, y0, 48, 48, 1, 0, 0, a)
	end
	r:quad(x0 + 168, y0, 48, 48, 1, 1, 1, 0.5)
	r:quad(x0 + 224, y0, 48, 48, 0, 0, 0, 0.5)
	drawFrame(r, x0 + 280, y0, 48, 48, 2, { 1, 1, 0, 1 }) -- nothing inside: must be fully transparent
end

---------------------------------------------------------------------------
-- panels
---------------------------------------------------------------------------

const function rendererPanel(self: Debug, ui: any)
	const info = self.renderer:getDebugInfo()
	const guiW, guiH = self.gui:getSize().x, self.gui:getSize().y
	const winW, winH = self.window:getSize()
	const fbW, fbH = self.window:getFramebufferSize()
	ui:collapsing("Backend", function()
		ui:table("backend", 2, function()
			ui:kv("renderAPI", info.api)
			if info.api == "openGL" then
				const v: { number } = info.glContext or { 0, 0 }
				ui:kv("OpenGL context", `{v[1]}.{v[2]}`)
				ui:kv("GLSL version", `{info.glsl} core`)
			end
		end)
	end, true)
	ui:collapsing("Sizes", function()
		ui:table("sizes", 2, function()
			ui:kv("gui:getSize()", `{fmt(guiW)} x {fmt(guiH)}`)
			ui:kv("window (screen coords)", `{fmt(winW)} x {fmt(winH)}`)
			ui:kv("framebuffer now", `{fmt(fbW)} x {fmt(fbH)}`)
			ui:kv(if info.api == "openGL" then "renderer / main target" else "renderer / swapchain", `{fmt(info.width)} x {fmt(info.height)}`)
			ui:kv("framebuffer at last rebuild", `{fmt(info.fbw)} x {fmt(info.fbh)}`)
			ui:kv("swapchain size retries", fmt(info.sizeRetries))
		end)
		if fbW ~= info.width or fbH ~= info.height then
			ui:text("framebuffer and swapchain differ (a rebuild is pending, or the extent is clamped)", RED)
		end
	end, true)
	ui:collapsing("Presentation", function()
		ui:table("present", 2, function()
			ui:kv("composite alpha supported", compositeNames(info.supportedCompositeAlpha or 0))
			ui:kv("composite alpha used", compositeNames(info.compositeAlpha or 0))
			ui:kv("transparent requested", tostring(info.transparent))
			ui:kv("transparent active", tostring(info.transparentActive))
			ui:kv("clear colour", `{fmt(info.clearColor[1])}, {fmt(info.clearColor[2])}, {fmt(info.clearColor[3])}, {fmt(info.clearColor[4])}`)
			ui:kv("vertices this frame", `{info.vertices} / {info.maxVertices}`)
			ui:kv("vertices dropped (total)", fmt(info.droppedVertices))
			ui:kv("draw commands", fmt(info.commands))
			ui:kv("imgui vertices", fmt(self.ctx.lastVertices))
		end)
		if info.transparent and not info.transparentActive then
			ui:text("the driver offers no alpha swapchain: the window is opaque", RED)
		end
	end, true)
	ui:collapsing("Transparency lab (Windows)", function()
		ui:text("Re-applies the window setup at run time; look at the real desktop to see the result.", GRAY)
		if ui:button("makeTransparent (brush + blur-behind + clear)") then
			const ok, err = windowtheme.makeTransparent(self.window)
			self.lastMessage = `makeTransparent -> {tostring(ok)} {tostring(err or "")}`
		end
		if ui:button("clear surface (PatBlt BLACKNESS)") then
			const ok, err = windowtheme.wipe(self.window)
			self.lastMessage = `wipe -> {tostring(ok)} {tostring(err or "")}`
		end
		if ui:button("refresh frame") then
			windowtheme.refresh(self.window)
			self.lastMessage = "refresh frame"
		end
		ui:sameLine()
		if ui:button("hide + show window") then
			self.window:hide()
			self.window:show()
			self.lastMessage = "hide + show"
		end
		self.patches = ui:checkbox("alpha test patches (bottom-left)", "patches", self.patches)
		const clear: { number } = { table.unpack(info.clearColor) }
		if ui:colorEdit("clear colour", "clear", clear) then
			self.renderer:setClearColor(clear[1], clear[2], clear[3], clear[4])
		end
		if ui:button("clear 0,0,0,0") then
			self.renderer:setClearColor(0, 0, 0, 0)
		end
		ui:sameLine()
		if ui:button("clear green key") then
			self.renderer:setClearColor(0, 1, 0, 1)
		end
		ui:text(self.lastMessage, GRAY)
	end)
end

const function describe(w: any): string
	const name = tostring(w.Name or w.name or "")
	return if name ~= "" then `{w.kind} "{name}"` else tostring(w.kind)
end

const function effectNames(w: any): string
	const fx = w.effects
	if fx == nil then
		return "-"
	end
	const names: { string } = {}
	if fx[1] ~= nil then
		for _, e in fx do
			table.insert(names, tostring(e.name))
		end
	else
		for k in fx do
			table.insert(names, tostring(k))
		end
		table.sort(names)
	end
	return if #names > 0 then table.concat(names, ", ") else "-"
end

const function widgetsPanel(self: Debug, ui: any)
	self.highlightHover = ui:checkbox("outline the hovered widget", "hoverOutline", self.highlightHover)
	local budget = 300
	const function node(w: any, depth: number, index: number)
		if budget <= 0 then
			return
		end
		budget -= 1
		const kids: { any } = w.children or {}
		const flags = (if #kids == 0 then imgui.TreeFlags.Leaf else 0) + (if self.selected == w then imgui.TreeFlags.Selected else 0)
			+ (if depth < 2 then imgui.TreeFlags.DefaultOpen else 0)
		ui:pushId(tostring(index) .. ":" .. depth)
		const clicked = ui:tree(describe(w) .. (if w.visible == false then " (hidden)" else ""), function()
			for i, child in kids do
				node(child, depth + 1, i)
			end
		end, flags)
		ui:popId()
		if clicked then
			self.selected = w
		end
	end
	ui:child("widgetTree", function()
		node(self.gui.root, 0, 1)
		if budget <= 0 then
			ui:text("(tree cut at 300 nodes)", GRAY)
		end
	end, { h = 190 })
	const w = self.selected
	if w ~= nil then
		ui:text("Selected: " .. describe(w))
		ui:sameLine()
		if ui:button("clear selection") then
			self.selected = nil
		end
		ui:table("info", 2, function()
			ui:kv("rect (x y w h)", `{fmt(w.ax)} {fmt(w.ay)} {fmt(w.aw)} {fmt(w.ah)}`)
			ui:kv("ZIndex", fmt(w.ZIndex))
			ui:kv("visible", tostring(w.visible))
			ui:kv("children", fmt(#(w.children or {})))
			ui:kv("parent", if w.parent then describe(w.parent) else "-")
			ui:kv("effects", effectNames(w))
			ui:kv("shaders", if w.shaders then "yes" else "-")
			ui:kv("hovered / pressed / focus", `{tostring(self.gui.hovered == w)} / {tostring(self.gui.pressed == w)} / {tostring(self.gui.focus == w)}`)
			if type(w.text) == "string" then
				ui:kv("text", string.sub(w.text, 1, 60))
			end
		end)
		ui:collapsing("Properties (edit, add, remove)", function()
			propedit.draw(ui, w)
		end, true)
	else
		ui:text("Click a widget in the tree to inspect and edit it.", GRAY)
	end
end

const function performancePanel(self: Debug, ui: any)
	const times = self.frameTimes
	local sum, worst = 0, 0
	for _, t in times do
		sum += t
		worst = math.max(worst, t)
	end
	const avg = if #times > 0 then sum / #times else 0
	ui:table("perf", 2, function()
		ui:kv("FPS (average of 120 frames)", if avg > 0 then string.format("%.1f", 1000 / avg) else "-")
		ui:kv("frame time avg / worst", string.format("%.2f / %.2f ms", avg, worst))
		ui:kv("Lua memory", string.format("%.0f KB", gcinfo()))
		ui:kv("widgets drawn", fmt(#(self.gui._drawW or {})))
		if ffiStats ~= nil then
			-- native memory held through zune.ffi (alloc / dupe / out / array / scope): a number that keeps growing is a leak
			const f: any = ffiStats()
			ui:kv("ffi live pointers", fmt(f.livePointers))
			ui:kv("ffi cached addresses", fmt(f.cachedAddresses))
			ui:kv("ffi native memory", string.format("%.2f MB", f.allocatedBytes / 1048576))
		end
	end)
	if ffiCollect ~= nil then
		if ui:button("ffi.collect()") then
			lastCollected = ffiCollect()
		end
		if lastCollected ~= nil then
			ui:sameLine()
			ui:text(string.format("freed %.2f MB", lastCollected / 1048576), GRAY)
		end
	end
	ui:plot("frame time (ms)", "frames", times)
end

const function inputPanel(self: Debug, ui: any)
	const gui = self.gui
	ui:table("input", 2, function()
		ui:kv("cursor (framebuffer px)", `{fmt(gui.mx)}, {fmt(gui.my)}`)
		ui:kv("mouse in window", tostring(gui:isMouseInWindow()))
		ui:kv("hovered", if gui.hovered then describe(gui.hovered) else "-")
		ui:kv("pressed", if gui.pressed then describe(gui.pressed) else "-")
		ui:kv("focused", if gui.focus then describe(gui.focus) else "-")
		ui:kv("imgui captures mouse / keyboard", `{tostring(ui.captureMouse)} / {tostring(ui.captureKeyboard)}`)
	end)
	ui:separator()
	for i = #self.events, 1, -1 do
		ui:text(self.events[i], GRAY)
	end
end

const STYLE_NAMES = { "dark", "light", "classic" }

-- sizes offered by the Screenshot panel (mode 1 = window size * a scale, the last = a box typed in; the others are boxes the window is fitted into)
const SHOT_MODES = { "Window size x scale", "1920 x 1080", "2560 x 1440", "3840 x 2160 (4K)", "7680 x 4320 (8K)", "Custom box" }
const SHOT_BOXES: { { number }? } = { nil, { 1920, 1080 }, { 2560, 1440 }, { 3840, 2160 }, { 7680, 4320 } }

const function screenshotPanel(self: Debug, ui: any)
	const info = self.renderer:getDebugInfo()
	const W, H = info.width, info.height
	ui:textWrapped("Draws the next frame again at the size you pick and saves it: a flat PNG and / or a BOB file with one layer per widget (the debug panel is a layer too).")
	const mode = ui:combo("Size", "shotMode", SHOT_MODES, 1)
	local box: { number }? = nil
	local s = 1.0
	if mode == 1 then
		s = ui:slider("Scale", "shotScale", 0.25, 8, 2)
	elseif mode <= 5 then
		box = SHOT_BOXES[mode]
	else
		box = { ui:sliderInt("Width", "shotW", 64, 16384, 3840), ui:sliderInt("Height", "shotH", 64, 16384, 2160) }
	end
	if box ~= nil then
		s = math.min(box[1] / math.max(W, 1), box[2] / math.max(H, 1))
	end
	const cw, ch = math.max(1, math.floor(W * s + 0.5)), math.max(1, math.floor(H * s + 0.5))
	ui:text(`-> {cw} x {ch} ({string.format("%.1f", cw * ch / 1e6)} megapixels), window {W} x {H}`, GRAY)
	if cw * ch > 40e6 then
		ui:text("a big one: reading it back and saving it takes a while", ORANGE)
	end
	if s > 1 then
		ui:text("above the window's size: rectangles and 3D models stay sharp, text, images and effect layers are enlarged", GRAY)
	end
	const wantBob = ui:checkbox("Layered file (.bob)", "shotBob", true)
	const wantPng = ui:checkbox("Flat picture (.png)", "shotPng", true)
	const skip = ui:checkbox("Leave out the debug panel", "shotSkip", false)
	const small = ui:checkbox("Smallest .bob (much slower)", "shotMax", false)
	const folder = ui:inputText("Folder", "shotFolder", "screenshots", 200)
	if ui:button("Take screenshot") then
		if not wantBob and not wantPng then
			self.shotStatus = { ok = false, error = "pick .bob and / or .png" }
		else
			self.shotStatus = { pending = true }
			const path = `{if folder == "" then "." else folder}/vkui-{os.date("%Y%m%d-%H%M%S")}`
			screenshot.take(self.renderer, {
				scale = if box == nil then s else nil, size = box, bob = wantBob, png = wantPng, skipOverlays = skip,
				effort = if small then "max" else "fast", path = path,
			}, function(result: any)
				self.shotStatus = result
			end)
		end
	end
	const status: any = self.shotStatus
	if status ~= nil then
		if status.pending then
			ui:text("waiting for the next frame ...", GRAY)
		elseif status.ok then
			ui:textWrapped(`saved {table.concat(status.files, ", ")}  ({status.width} x {status.height}, {status.layers} layers, {string.format("%.1f", status.seconds)} s)`)
		else
			ui:text(tostring(status.error), RED)
		end
	end
end

const function imguiPanel(self: Debug, ui: any)
	const stats = ui:stats()
	ui:text(`Dear ImGui {ui.version} ({fmt(ui.versionNum)})`)
	ui:table("imgui", 2, function()
		ui:kv("library", ui.libraryPath)
		ui:kv("frames", fmt(ui.framesDrawn))
		ui:kv("ImGui frame rate", string.format("%.1f", stats.framerate))
		ui:kv("draw commands", fmt(stats.commands))
		ui:kv("vertices (as triangles)", fmt(stats.vertices))
		ui:kv("textures (ImGui's + yours)", `{fmt(stats.textures)} ({fmt(stats.ownedTextures)} ImGui's)`)
	end)
	const scale = ui:slider("UI scale", "uiScale", 0.5, 3, self.uiScale)
	if math.abs(scale - self.uiScale) > 0.001 then
		self.uiScale = scale
		ui:setScale(scale)
	end
	const style = ui:combo("Style", "uiStyle", STYLE_NAMES, self.styleIndex)
	if style ~= self.styleIndex then
		self.styleIndex = style
		ui:setStyle(STYLE_NAMES[style])
	end
	const metrics = ui:checkbox("Metrics window", "showMetrics", false)
	ui:setOpen("metrics", metrics)
	const demo = ui:checkbox("Demo window", "showDemo", false)
	ui:setOpen("demo", demo)
end

---------------------------------------------------------------------------

const PANELS = {
	{ key = "renderer", title = "vkui: Renderer", open = true, x = 20, y = 50, w = 420, h = 520 },
	{ key = "widgets", title = "vkui: Widgets", open = false, x = 460, y = 50, w = 480, h = 680 },
	{ key = "performance", title = "vkui: Performance", open = false, x = 20, y = 50, w = 360, h = 260 },
	{ key = "input", title = "vkui: Input", open = false, x = 880, y = 50, w = 380, h = 320 },
	{ key = "imgui", title = "vkui: ImGui", open = false, x = 880, y = 400, w = 300, h = 160 },
	{ key = "screenshot", title = "vkui: Screenshot", open = false, x = 460, y = 120, w = 420, h = 420 },
	{ key = "bake", title = "vkui: Bake", open = false, x = 460, y = 60, w = 470, h = 700 },
}
const BODIES: { [string]: (Debug, any) -> () } = {
	renderer = rendererPanel, widgets = widgetsPanel, performance = performancePanel, input = inputPanel, imgui = imguiPanel, screenshot = screenshotPanel,
	bake = function(self: Debug, ui: any)
		bakepanel.draw(self.bake, ui, self.renderer, self.gui)
	end,
}

function Debug.toggle(self: Debug)
	self.visible = not self.visible
end

function Debug.show(self: Debug)
	self.visible = true
end

function Debug.hide(self: Debug)
	self.visible = false
end

-- Adds a window of your own: body(ui) with the imgui Context (see ui/imgui/init.luau).
function Debug.addPanel(self: Debug, title: string, body: (any) -> (), opts: any?)
	table.insert(self.panels, { title = title, body = body, opts = opts or { x = 40, y = 80, w = 360, h = 240 } })
end

-- Adds a scene (a World) to the Bake panel, for one that is not shown in a ViewportFrame of the gui.
function Debug.addWorld(self: Debug, name: string, world: any)
	bakepanel.addWorld(self.bake, name, world)
end

function Debug.destroy(self: Debug)
	bakepanel.destroy(self.bake)
	if self.removeOverlay then
		self.removeOverlay()
	end
	self.gui.inputFilter = nil
	for _, d in self.disconnect do
		d()
	end
	self.ctx:destroy()
end

-- Stores the function that undoes a window:connect(). (A separate function because `window` is typed `any`, which table.insert's overloads can't take a call result for.)
const function keep(list: { () -> () }, disconnect: () -> ())
	table.insert(list, disconnect)
end

function debugOverlay.attach(gui: any, window: any, renderer: any, options: Options?): Debug
	const o: Options = options or {}
	const ctx = imgui.new(renderer, window, { library = o.library, fontPath = o.fontPath, fontSize = o.fontSize, iniFile = o.iniFile, scale = o.scale })
	const self = (setmetatable({
		gui = gui, window = window, renderer = renderer, ctx = ctx, visible = o.visible == true, frameTimes = {}, events = {}, panels = {},
		patches = false, highlightHover = true, nodeBudget = 300, disconnect = {}, lastMessage = "", shotStatus = nil, selected = nil, bake = bakepanel.new(), uiScale = o.scale or 1, styleIndex = 1,
	} :: any, Debug) :: any) :: Debug

	ctx:connectInput(function()
		return gui.mx, gui.my
	end)

	for _, p in PANELS do
		ctx:setOpen(p.key, p.open)
	end
	ctx:setOpen("metrics", false)
	ctx:setOpen("demo", false)

	-- the app's widgets do not see input that ImGui is using
	gui.inputFilter = function(kind: string): boolean
		if not self.visible then
			return false
		end
		return if kind == "keyboard" then ctx.captureKeyboard else ctx.captureMouse
	end

	const function log(text: string)
		table.insert(self.events, text)
		if #self.events > 12 then
			table.remove(self.events, 1)
		end
	end
	-- the Bake panel's work (baking, unbaking, the slices of a running bake) creates / destroys GPU resources: it runs at the start of the frame, before anything is drawn,
	-- never from the overlay (the frame's draw commands already point at the lightmap's models and texture then); it also goes on while the overlay is hidden
	keep(self.disconnect, gui:onRender(function()
		bakepanel.tick(self.bake)
	end))
	const hotkey = o.key or 292
	keep(self.disconnect, window:connect("key", function(_, key, _scancode, action)
		if key == hotkey and action == 1 then
			self:toggle()
		end
		log(`key {key} {if action == 0 then "up" elseif action == 1 then "down" else "repeat"}`)
	end))
	keep(self.disconnect, window:connect("mouseButton", function(_, button, action)
		log(`mouse {button} {if action == 0 then "up" else "down"}`)
	end))
	keep(self.disconnect, window:connect("scroll", function(_, dx, dy)
		log(`scroll {fmt(dx)}, {fmt(dy)}`)
	end))

	self.removeOverlay = gui:addOverlay(function(r: any, dt: number)
		table.insert(self.frameTimes, dt * 1000)
		if #self.frameTimes > 120 then
			table.remove(self.frameTimes, 1)
		end
		if not self.visible then
			return
		end
		if self.patches then
			drawPatches(r)
		end
		-- selection / hover outlines (drawn before ImGui, so its windows stay on top)
		const picked: any = self.selected
		if picked ~= nil and picked.aw ~= nil then
			drawFrame(r, picked.ax, picked.ay, picked.aw, picked.ah, 2, { 1, 0.2, 1, 1 })
		end
		const hovered: any = gui.hovered
		if self.highlightHover and hovered ~= nil and hovered ~= picked and hovered.aw ~= nil and not ctx.captureMouse then
			drawFrame(r, hovered.ax, hovered.ay, hovered.aw, hovered.ah, 1, { 0.2, 1, 1, 1 })
		end
		ctx:frame(dt, function(ui: any)
			ui:window("vkui debug", function()
				ui:text(`F3: hide    ImGui {ui.version}`, GRAY)
				for _, p in PANELS do
					if ui:button(p.title) then
						ui:setOpen(p.key, not ui:isOpen(p.key))
					end
					ui:sameLine()
				end
				ui:text("")
			end, { x = 20, y = 8, autoSize = true, bgAlpha = 0.85 })
			for _, p in PANELS do
				if ui:isOpen(p.key) then
					ui:window(p.title, function()
						BODIES[p.key](self, ui)
					end, { x = p.x, y = p.y, w = p.w, h = p.h, open = p.key })
				end
			end
			for i, p in self.panels do
				ui:window(p.title .. "##panel" .. i, function()
					p.body(ui)
				end, p.opts)
			end
			ui:metricsWindow("metrics")
			ui:demoWindow("demo")
		end)
	end, "Debug panel")
	return self
end

return debugOverlay
