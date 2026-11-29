--[[
	ui/gui.luau - GUI: input, focus, picking, draw order, image / SVG caches, update and draw.
]]

const fontlib = require("./text/font")
const textlib = require("./text/layout")
const imagelib = require("../image")
const svglib = imagelib.libs.svg
const boblib = imagelib.libs.bob

const create = require("./widget").create
const inside = require("./matrix").inside
const scrollbarGeometry = require("./widget/draw").scrollbarGeometry
const methodName = require("./props").methodName

--------------------------------------------------------------------------
-- GUI (input + update + draw)
--------------------------------------------------------------------------

const GUI = {}
GUI.__index = GUI

const function new(window: any, renderer: any): any
	const gui: any = setmetatable({
		window = window, renderer = renderer, mx = -1, my = -1, dt = 0, time = 0,
		root = create("Frame", { color = { 0, 0, 0, 0 }, ZIndexBehavior = "Sibling" }),
		text = textlib.new(renderer),
		_svgDocs = {}, _svgLive = {}, _svgEpoch = 0, _textures = {}, _layerSets = {}, _frameListeners = {},
	}, GUI)
	gui.root.gui = gui

	const function toPixels(x: number, y: number): (number?, number?)
		const ww = window:getSize()
		const fw = window:getFramebufferSize()
		const s = if ww > 0 then fw / ww else 1
		return x * s, y * s
	end

	local lastX, lastY = 0, 0

	window:connect("cursorPos", function(_, x, y)
		gui.mx, gui.my = toPixels(x, y)
		const dx, dy = gui.mx - lastX, gui.my - lastY
		lastX, lastY = gui.mx, gui.my
		const dm = gui.dragModel
		if dm then
			dm.yaw += dx * 0.01
			dm.pitch = math.clamp(dm.pitch + dy * 0.01, -1.5, 1.5)
		end
		const dtx = gui.dragText
		if dtx then
			dtx:_moveCaret(dtx:_pointToCaret(gui.mx, gui.my), true)
		end
		const ds = gui.dragScroll
		if ds then
			const w = ds.widget
			const _tx, _ty, thumbH, maxScroll = scrollbarGeometry(w)
			if maxScroll then
				const travel = w.ah - thumbH
				if travel > 0 then
					w:setScroll(ds.startScroll + (gui.my - ds.startY) / travel * maxScroll)
				end
			end
		end
	end)

	window:connect("mouseButton", function(_, button, action, mods)
		if button ~= 0 or (gui.inputFilter ~= nil and gui.inputFilter("mouse")) then
			return
		end
		if action == 1 then -- press
			const target = gui:_pick(gui.mx, gui.my)
			gui.pressed = target
			if target and target.kind == "TextBox" and target.editable then
				gui:_setFocus(target)
				target:_moveCaret(target:_pointToCaret(gui.mx, gui.my), bit32.btest(mods or 0, 1))
				gui.dragText = target
			elseif gui.focus then
				gui:_setFocus(nil)
			end
			if target then
				if target.kind == "ModelView" then
					gui.dragModel = target
				elseif target.kind == "ScrollingFrame" then
					const tx, ty, th, maxScroll = scrollbarGeometry(target)
					if tx and gui.mx >= tx then
						if gui.my >= ty and gui.my <= ty + th then
							gui.dragScroll = { widget = target, startY = gui.my, startScroll = target.scrollY }
						else -- click on track: jump
							const travel = target.ah - th
							if travel > 0 then
								target:setScroll((gui.my - target.ay - th / 2) / travel * maxScroll)
							end
						end
					end
				end
				if target.onPress and not target.disabled then
					target.onPress(target)
				end
			end
		else -- release
			const p = gui.pressed
			gui.pressed, gui.dragModel, gui.dragScroll, gui.dragText = nil, nil, nil, nil
			if p then
				if p.onRelease and not p.disabled then
					p.onRelease(p)
				end
				if p.kind == "Button" and not p.disabled and p.onClick and gui:_pick(gui.mx, gui.my) == p then
					p.onClick(p)
				end
			end
		end
	end)

	window:connect("scroll", function(_, _dx, dy)
		if gui.inputFilter ~= nil and gui.inputFilter("mouse") then
			return
		end
		local w = gui:_pick(gui.mx, gui.my)
		while w do
			if w.kind == "ModelView" and w.zoomable then
				w.zoom = math.clamp(w.zoom * (1 + dy * 0.1), 0.3, 4)
				return
			elseif w.kind == "TextBox" and w.multiline and (w._maxSY or 0) > 0 then
				w._sy = math.clamp(w._sy - dy * 48, 0, w._maxSY)
				return
			elseif w.kind == "ScrollingFrame" and w.contentH > w.ah then
				w:setScroll(w.scrollY - dy * w.scrollSpeed)
				return
			end
			w = w.parent
		end
	end)

	window:connect("char", function(_, cp)
		if gui.inputFilter ~= nil and gui.inputFilter("keyboard") then
			return
		end
		const f = gui.focus
		if f and f.editable then
			f:_insert(utf8.char(cp))
		end
	end)

	window:connect("key", function(_, key, _scancode, action, mods)
		if gui.inputFilter ~= nil and gui.inputFilter("keyboard") then
			return
		end
		const f = gui.focus
		if f and action ~= 0 then
			f:_onKey(key, mods)
		end
	end)

	return gui
end

-- A font reference is a path to a .ttf/.otf file, a buffer holding the bytes of one, or a font.luau object.
function GUI:_resolveFont(f: any): any
	const kind = type(f)
	if kind == "string" then
		return fontlib.loadFile(f)
	elseif kind == "buffer" then
		return fontlib.load(f)
	end
	return f
end

-- Sets the font used by every widget that has no `font` of its own (path or font object).
function GUI:setDefaultFont(f: any)
	self.defaultFont = self:_resolveFont(f)
end

-- Moves keyboard focus (nil clears it); fires onBlur / onFocus.
function GUI:_setFocus(w: any?)
	if self.focus == w then
		return
	end
	const old = self.focus
	self.focus = w
	if old then
		old.selAnchor = old.caret
		if old.onBlur then
			old.onBlur(old)
		end
	end
	if w then
		w._follow = true
		w._goalX = nil
		w._blinkT = self.time
		if w.onFocus then
			w.onFocus(w)
		end
	end
end

const function reachable(w: any, root: any): boolean
	local cur = w
	while cur do
		if not cur.visible then
			return false
		end
		if cur == root then
			return true
		end
		cur = cur.parent
	end
	return false
end

const function intersectRects(a: { number }, x: number, y: number, w: number, h: number): { number }
	const x0, y0 = math.max(a[1], x), math.max(a[2], y)
	const x1, y1 = math.min(a[1] + a[3], x + w), math.min(a[2] + a[4], y + h)
	return { x0, y0, math.max(0, x1 - x0), math.max(0, y1 - y0) }
end

-- Children in drawing order for ZIndexBehavior "Sibling": ascending ZIndex, ties keep insertion order.
const function childrenByZ(w: any): { any }
	const kids = w.children
	const n = #kids
	if n < 2 then
		return kids
	end
	const first = kids[1].ZIndex or 0
	local uniform = true
	for i = 2, n do
		if (kids[i].ZIndex or 0) ~= first then
			uniform = false
			break
		end
	end
	if uniform then
		return kids
	end
	const order = {}
	for i, c in kids do
		order[i] = { c, c.ZIndex or 0, i }
	end
	table.sort(order, function(p, q)
		if p[2] ~= q[2] then
			return p[2] < q[2]
		end
		return p[3] < q[3]
	end)
	const out = {}
	for i, e in order do
		out[i] = e[1]
	end
	return out
end

--[[
	Recomputes the render order (also used for hit testing) and every widget's effective clip rectangle.

	ZIndexBehavior controls how a widget's descendants are ordered. Set it on the root (applies to everything) or on any
	widget (applies to that widget's subtree); a widget without one inherits from its parent, the root defaults to "Sibling".
		"Sibling"  ZIndex orders a widget relative to its siblings; a widget and all its descendants stay together and
		           children always draw above their parent.
		"Global"   ZIndex orders all widgets of the subtree against each other, overriding the order implied by the
		           hierarchy; ties fall back to depth (deeper = on top), then sibling order. A child with a lower ZIndex
		           than its parent draws *behind* it.
	A widget whose ZIndexBehavior differs from the one it would inherit forms its own block: the block is placed among
	its siblings by the widget's ZIndex and its inside is ordered by its own behavior.
]]
function GUI:_buildOrder()
	const root = self.root
	const bodies: { any } = {} -- widgets, bottom to top (hit testing)
	const drawW: { any } = {} -- draw list: widget ...
	const drawP: { number } = {} -- ... and phase (1 = body, 2 = overlay)

	const function behaviorOf(w: any, inherited: string): string
		const b = w.ZIndexBehavior
		if b == nil then
			return inherited
		end
		if b ~= "Sibling" and b ~= "Global" then
			error(`ui: ZIndexBehavior must be "Sibling" or "Global" (got {tostring(b)})`, 0)
		end
		return b
	end
	const function pushBody(w: any)
		table.insert(bodies, w)
		table.insert(drawW, w)
		table.insert(drawP, 1)
	end
	const function pushOverlay(w: any)
		table.insert(drawW, w)
		table.insert(drawP, 2)
	end
	const function childClipFor(w: any, clip: { number }): { number }
		if w.clip or w.kind == "ScrollingFrame" then
			return intersectRects(clip, w.ax, w.ay, w.aw, w.ah)
		end
		return clip
	end
	const function culled(parent: any, c: any): boolean -- clipping parents skip children entirely outside them
		return (parent.clip or parent.kind == "ScrollingFrame")
			and not (c.ax < parent.ax + parent.aw and c.ax + c.aw > parent.ax and c.ay < parent.ay + parent.ah and c.ay + c.ah > parent.ay)
	end

	local emitBlock: (w: any, clip: { number }, behavior: string) -> ()

	-- `behavior` is the (already resolved) behavior that governs w's descendants.
	function emitBlock(w: any, clip: { number }, behavior: string)
		w._clip = clip
		if behavior == "Sibling" then
			pushBody(w)
			const childClip = childClipFor(w, clip)
			for _, c in childrenByZ(w) do
				if c.visible and not culled(w, c) then
					emitBlock(c, childClip, behaviorOf(c, behavior))
				end
			end
			pushOverlay(w)
			return
		end

		-- "Global": flatten the subtree, then sort by (ZIndex, depth, sibling order)
		const items: { { any } } = {}
		local seq = 0
		const function collect(d: any, dClip: { number }, depth: number)
			d._clip = dClip
			seq += 1
			table.insert(items, { d, d.ZIndex or 0, depth, seq, false, dClip })
			const childClip = childClipFor(d, dClip)
			for _, c in d.children do
				if c.visible and not culled(d, c) then
					const cb = behaviorOf(c, "Global")
					if cb ~= "Global" then -- nested context: placed as one block at its own ZIndex/depth
						seq += 1
						table.insert(items, { c, c.ZIndex or 0, depth + 1, seq, true, childClip })
					else
						collect(c, childClip, depth + 1)
					end
				end
			end
		end
		collect(w, clip, 0)
		table.sort(items, function(p, q)
			if p[2] ~= q[2] then
				return p[2] < q[2]
			end
			if p[3] ~= q[3] then
				return p[3] < q[3]
			end
			return p[4] < q[4]
		end)
		for _, it in items do
			if it[5] then
				emitBlock(it[1], it[6], behaviorOf(it[1], "Global"))
			else
				pushBody(it[1])
				pushOverlay(it[1])
			end
		end
	end

	emitBlock(root, { 0, 0, root.aw, root.ah }, behaviorOf(root, "Sibling"))
	self._bodies, self._drawW, self._drawP = bodies, drawW, drawP
end

-- Topmost interactive widget under a window position (respects render order and clipping).
function GUI:_pick(x: number, y: number): any?
	const bodies = self._bodies
	if not bodies then
		return nil
	end
	for i = #bodies, 1, -1 do
		const w = bodies[i]
		if w.interactive and inside(w, x, y) then
			const c = w._clip
			if x >= c[1] and y >= c[2] and x < c[1] + c[3] and y < c[2] + c[4] then
				return w
			end
		end
	end
	return nil
end

-- Loads (once) an image as a texture; false after a failure (reported once). `source` is a file path, SVG markup, or a buffer holding the
-- contents of an image file (PNG / SVG / BOB); the cache is keyed by that value (a buffer by identity).
function GUI:_pathTexture(source: string | buffer): any?
	const cache = self._textures
	local tex = cache[source]
	if tex == nil then
		const ok, result = pcall(function()
			if type(source) == "buffer" then
				return self.renderer:loadImage(source)
			end
			if string.find(source, "<", 1, true) then
				return self.renderer:loadImage(source) -- SVG markup
			end
			return self.renderer:loadImage(zune.fs.readFileSync(source, true))
		end)
		if ok then
			tex = result
		else
			tex = false
			warn(`ui: could not load image "{if type(source) == "string" then source else "<buffer>"}": {tostring(result)}`)
		end
		cache[source] = tex
	end
	return tex or nil
end

-- The layers of a BOB image (`source` = file path, or a buffer with the file's contents) as separate textures, for `exProps` on Image / Button:
-- { width, height, layers = { { name, x, y, width, height, opacity, visible, tex } }, byName }. nil when the source is not a BOB file
-- (remembered, so the file is read once) or cannot be read (reported once).
function GUI:_layerSet(source: string | buffer): any?
	const cache = self._layerSets
	local set = cache[source]
	if set == nil then
		const created: { any } = {}
		const ok, result = pcall(function()
			local data: buffer
			if type(source) == "buffer" then
				data = source
			elseif string.find(source, "<", 1, true) then
				return false -- SVG markup
			else
				data = zune.fs.readFileSync(source, true)
			end
			if not boblib.isBOB(data) then
				return false
			end
			const doc = boblib.decodeLayers(data)
			const layers: { any } = {}
			const byName: { [string]: any } = {}
			for _, layer in doc.layers do
				const tex = self.renderer:createTexture(layer.width, layer.height, layer.rgba)
				table.insert(created, tex)
				const entry = {
					name = layer.name, x = layer.x, y = layer.y, width = layer.width, height = layer.height,
					opacity = layer.opacity, visible = layer.visible, tex = tex,
				}
				table.insert(layers, entry)
				byName[layer.name] = entry
			end
			return { width = doc.width, height = doc.height, layers = layers, byName = byName }
		end)
		if ok then
			set = result
		else
			for _, tex in created do
				tex:destroy()
			end
			set = false
			warn(`ui: could not load the layers of "{if type(source) == "string" then source else "<buffer>"}": {tostring(result)}`)
		end
		cache[source] = set
	end
	return set or nil
end

-- Destroys the textures loaded from file paths so the files are read again the next time they are used.
function GUI:clearImageCache()
	for path, tex in self._textures do
		if tex then
			tex:destroy()
		end
		self._textures[path] = nil
	end
	for source, set in self._layerSets do
		if set then
			for _, layer in set.layers do
				layer.tex:destroy()
			end
		end
		self._layerSets[source] = nil
	end
end

-- SVG source (markup, file path or parsed document) -> parsed document (cached); nil when it cannot be read
function GUI:_svgDoc(src: any): any?
	if type(src) == "table" then
		return src
	end
	if type(src) ~= "string" then
		return nil
	end
	const cache = self._svgDocs
	local doc = cache[src]
	if doc == nil then
		const ok, result = pcall(function()
			local markup = src
			if not string.find(src, "<", 1, true) then
				markup = zune.fs.readFileSync(src)
			end
			return svglib.parse(markup)
		end)
		if ok then
			doc = result
		else
			doc = false
			warn("ui: svg: " .. tostring(result))
		end
		cache[src] = doc
	end
	return doc or nil
end

-- Forgets parsed SVG files / markup (so changed files are read again) and redraws every SVG widget.
function GUI:clearSvgCache()
	table.clear(self._svgDocs)
	self._svgEpoch += 1
end

-- frees the textures of SVG widgets that were removed from the tree or lost their `svg`
function GUI:_svgSweep()
	const root = self.root
	for w in self._svgLive do
		local cur = w
		while cur.parent do
			cur = cur.parent
		end
		if cur ~= root or w:_svgSource() == nil then
			w:_svgRelease()
			self._svgLive[w] = nil
		end
	end
end

-- Mouse position inside the window as vector.create(x, y, 0): (0, 0) is the top-left corner, x grows right, y grows down, in the same pixel
-- units as widget rects (so it works on HiDPI screens too). Read live from GLFW, so it is correct even before the first mouse move
-- event; outside the window it can be negative or larger than the window size (see isMouseInWindow).
function GUI:getMousePosition(): vector
	const window = self.window
	const x, y = window:getCursorPos()
	if x == nil or y == nil then
		return vector.create(self.mx, self.my, 0) -- last position seen by the cursor event
	end
	const ww = window:getSize()
	const fw = window:getFramebufferSize()
	const scale = if ww > 0 then fw / ww else 1
	return vector.create(x * scale, y * scale, 0)
end

-- Size of the window's drawing area as vector.create(width, height, 0) in pixels: the units of widget rects and getMousePosition.
-- Read live from GLFW every call (not from the swapchain, which is only rebuilt inside the next frame), so it is never one frame behind.
-- While the window is minimised (GLFW reports 0 x 0) the last real size is returned.
function GUI:getSize(): vector
	const w, h = self.window:getFramebufferSize()
	if w ~= nil and h ~= nil and w > 0 and h > 0 then
		self._lastSize = vector.create(w, h, 0)
	end
	const last: any = self._lastSize
	if last ~= nil then
		return last :: vector
	end
	const rw, rh = self.renderer:getSize()
	return vector.create(rw or 0, rh or 0, 0)
end

-- Size of the window as the operating system reports it (GLFW "screen coordinates"; on HiDPI screens this is smaller than getSize).
function GUI:getWindowSize(): vector
	const w, h = self.window:getSize()
	if w ~= nil and h ~= nil and w > 0 and h > 0 then
		self._lastWindowSize = vector.create(w, h, 0)
	end
	const last: any = self._lastWindowSize
	if last ~= nil then
		return last :: vector
	end
	return vector.create(w or 0, h or 0, 0)
end

function GUI:isMouseInWindow(): boolean
	const p = self:getMousePosition()
	const size = self:getSize()
	return p.x >= 0 and p.y >= 0 and p.x < size.x and p.y < size.y
end

-- Calls callback(dt, time) once per rendered frame (at the start of every GUI:update, before layout). Returns a function that
-- disconnects it. An error inside a callback is printed to stderr once and does not stop the app or the other listeners.
function GUI:onRender(callback: (number, number) -> ...any): () -> ()
	const old: { any } = self._frameListeners
	const list: { any } = table.clone(old) -- copy on write, so connecting / disconnecting inside a callback is safe
	const entry = { callback = callback }
	table.insert(list, entry)
	self._frameListeners = list
	return function()
		const cur: { any } = self._frameListeners
		const i = table.find(cur, entry)
		if i ~= nil then
			const copy: { any } = table.clone(cur)
			table.remove(copy, i)
			self._frameListeners = copy
		end
	end
end

function GUI:_fireFrameListeners(dt: number)
	const list: { any } = self._frameListeners
	for i = 1, #list do
		const entry = list[i]
		const ok, err = pcall(entry.callback, dt, self.time)
		if not ok and not entry.reported then
			entry.reported = true
			zune.io.stderr:write(`[vkui] onRender callback error: {err}\n`)
		end
	end
end

function GUI:update(dt: number)
	self.dt = dt
	self.time += dt
	if #self._frameListeners > 0 then
		self:_fireFrameListeners(dt)
	end
	if self.renderer.setEffectInput then
		self.renderer:setEffectInput(dt, self.mx, self.my) -- time / dt / mouse of the effect shaders
	end
	if self.focus and not reachable(self.focus, self.root) then
		self:_setFocus(nil) -- the focused widget was removed or hidden
	end
	const root = self.root
	root.ax, root.ay = 0, 0
	root.aw, root.ah = self.renderer:getSize()
	root.gui = self
	root:_layoutChildren()
	self:_buildOrder()

	const bodies = self._bodies
	for i = 1, #bodies do
		const w = bodies[i]
		if w._svgTex ~= nil or w.svg ~= nil or type(w.texture) == "string" or type(w.image) == "string" then
			w:_svgSync(self)
		end
	end
	self:_svgSweep()

	const hovered = if self.inputFilter ~= nil and self.inputFilter("mouse") then nil else self:_pick(self.mx, self.my)
	if hovered ~= self.hovered then
		self.hovered = hovered
		if hovered and hovered.onHover then
			hovered.onHover(hovered)
		end
	end
end

function GUI:draw()
	const r, dt = self.renderer, self.dt
	const drawW, drawP = self._drawW, self._drawP
	if not drawW then
		return
	end
	const capturing = r.capturing == true -- a screenshot is being taken: label what each widget draws (Renderer:markOwner), so it can become a layer of its own
	for i = 1, #drawW do
		const w = drawW[i]
		if capturing then
			const name = tostring(w.Name or w.name or "")
			const label = if name ~= "" then `{w.kind} "{name}"` else tostring(w.kind)
			r:markOwner(if drawP[i] == 1 then label else label .. " (overlay)")
		end
		r:setClipRect(w._clip)
		r:setQuadMethod(methodName(w.transparencyMethod, "transparencyMethod"))
		if drawP[i] == 1 then
			if w.effects ~= nil then
				w:_drawOutlines(r, false) -- `outline` effects: the parts outside the box, outside the shader layer
			end
			const effects = if w.shaders ~= nil then r:effectsFor(w.shaders) else nil
			if effects and #effects > 0 then
				const pad = w:_contentOutlinePad()
				r:beginLayer({ w.ax - pad, w.ay - pad, w.aw + 2 * pad, w.ah + 2 * pad }, effects, w) -- the body (background, image, text, model) goes through the effect shaders
				w:_drawBody(r, dt)
				r:endLayer()
			else
				w:_drawBody(r, dt)
			end
		else
			w:_drawOverlay(r)
		end
	end
	const overlays = self._overlays
	if overlays ~= nil and #overlays > 0 then
		r:setClipRect({ 0, 0, r.width, r.height })
		r:setQuadMethod("blend")
		for i = 1, #overlays do
			if not (capturing and r.captureSkipOverlays) then -- (a screenshot can leave them out)
				if capturing then
					r:markOwner(self._overlayNames[overlays[i]] or "Overlay")
				end
				overlays[i](r, dt)
			end
		end
	end
end

-- Adds a function drawn on top of everything, after the widgets, every frame: fn(renderer, dt). Returns a function that removes it.
-- (The debug overlay in ui/imgui/ is one.) name: the layer name of the overlay in a screenshot (default "Overlay").
function GUI:addOverlay(fn: (any, number) -> (), name: string?): () -> ()
	const list: { any } = self._overlays or {}
	self._overlays = list
	self._overlayNames = self._overlayNames or {}
	if name ~= nil then
		self._overlayNames[fn] = name
	end
	table.insert(list, fn)
	return function()
		const i = table.find(list, fn)
		if i then
			table.remove(list, i)
		end
		self._overlayNames[fn] = nil
	end
end


return {
	GUI = GUI,
	new = new,
}
