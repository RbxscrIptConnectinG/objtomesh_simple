--[[
	ui/widget/layerwidgets.luau - Layers of a BOB image (Image `texture`, Button `image`) with exProps: where they sit, and "advanced" layers.

	exProps = { [layerName] = { position, size, visible, opacity, advanced = true, ...widget props } }

	A plain layer is just drawn (draw.luau, _drawLayers). An ADVANCED layer (`advanced = true`) is a real child Image widget of the Image / Button
	instead: every prop of the exProps entry except the ones below is handed to that widget when it is created, so the layer can have effects
	(`effects` outlines, `shaders`, `outlineContent`), events (onClick / onPress / onRelease / onHover make it `interactive` by itself), `interpolation`,
	`color` / `imageTransparency`, `ZIndex`, `clip`, its own `children`, and so on. The widget is reachable with widget:getLayerWidget(layerName).
	  position, size, visible, opacity   kept in sync every frame (relative to the image's canvas, like for plain layers); not widget props
	  texture, parent                    owned by the layer
	  color                              only the tint / alpha: when you give none, it follows the image's tint and the layer's opacity
	Stacking: advanced layers are widgets, so they are drawn above the plain layers. To keep the order of the file right, every layer ABOVE the lowest advanced
	one becomes a widget too (not interactive unless you give it events). Advanced layers are drawn with normal alpha blending, like plain ones.
	Everything outside the Image / Button is cut off only when it has `clip = true` (plain layers are always cut at the widget's edge).
]]

const udim = require("../props").udim

-- The Widget methods this file provides; widget/init.luau installs them on the Widget class.
const methods: any = {}

-- widget/init.luau gives us its constructor (it requires this file, so we cannot require it back)
const hooks: { create: ((kind: string, props: { [string]: any }?) -> any)? } = {}

const RESERVED: { [string]: boolean } = { advanced = true, position = true, size = true, visible = true, opacity = true, texture = true, parent = true }
const EVENTS: { string } = { "onClick", "onPress", "onRelease", "onHover" }

-- Rectangle (pixels) of a layer on the canvas (cx, cy, cw, ch): the file's placement scaled with the canvas, unless the layer's exProps entry
-- has `position` / `size` = {scaleX, offsetX, scaleY, offsetY} relative to the canvas.
const function placeLayer(layer: any, over: any?, W: number, H: number, cx: number, cy: number, cw: number, ch: number): (number, number, number, number)
	local lx, ly = cx + layer.x / W * cw, cy + layer.y / H * ch
	local lw, lh = layer.width / W * cw, layer.height / H * ch
	if over ~= nil then
		if over.position ~= nil then
			const px, py = udim(over.position, cw, ch)
			lx = if px then cx + px else lx
			ly = if py then cy + py else ly
		end
		if over.size ~= nil then
			const sw, sh = udim(over.size, cw, ch)
			lw = sw or lw
			lh = sh or lh
		end
	end
	return lx, ly, lw, lh
end

-- Index of the lowest advanced layer of `set` (layers from there up are widgets); nil when there is none.
function methods:_advancedFrom(set: any): number?
	const ex = self.exProps
	if ex == nil then
		return nil
	end
	for i, layer in set.layers do
		const over = ex[layer.name]
		if over ~= nil and over.advanced then
			return i
		end
	end
	return nil
end

-- The layered picture of an Image / Button: set, canvas rectangle (cx, cy, cw, ch) and the tint (r, g, b, alpha). nil when this widget does not
-- show a layered BOB image right now.
function methods:_layerCanvas(): (any?, number?, number?, number?, number?, number?, number?, number?, number?)
	if self._svgTex ~= nil or self.svg ~= nil then
		return nil
	end
	const x, y, w, h = self.ax, self.ay, self.aw, self.ah
	if self.kind == "Image" then
		const set = self:_layerSetFor(self.texture)
		if set == nil then
			return nil
		end
		-- the canvas of the picture, placed by `fit` like a plain texture would be
		local cx, cy, cw, ch = x, y, w, h
		const ta, ba = set.width / set.height, w / math.max(h, 1)
		if self.fit == "contain" then
			if ta > ba then ch = w / ta else cw = h * ta end
			cx, cy = x + (w - cw) / 2, y + (h - ch) / 2
		elseif self.fit == "cover" then
			if ta > ba then cw = h * ta else ch = w / ta end
			cx, cy = x + (w - cw) / 2, y + (h - ch) / 2
		end
		const c = self.color
		return set, cx, cy, cw, ch, c[1], c[2], c[3], self:_imageAlpha(c)
	elseif self.kind == "Button" then
		const set = self:_layerSetFor(self.image)
		if set == nil then
			return nil
		end
		const s = math.min(w, h) * (self.imageScale or 0.6)
		local iw, ih = s, s
		const ta = set.width / set.height
		if ta > 1 then ih = s / ta elseif ta < 1 then iw = s * ta end
		const t = self.imageTint or { 1, 1, 1, 1 }
		return set, x + (w - iw) / 2, y + (h - ih) / 2, iw, ih, t[1], t[2], t[3], t[4] or 1
	end
	return nil
end

-- The widget of an advanced layer (nil until the first frame has been laid out, or when the layer is not advanced).
function methods:getLayerWidget(name: string): any?
	const kids = rawget(self, "_layerKids")
	return if kids ~= nil then kids[name] else nil
end

const function newLayerWidget(layer: any, over: any, index: number): any
	const props: { [string]: any } = { interactive = false, ZIndex = index, layerName = layer.name }
	local hasEvent = false
	for k, v in over do
		if not RESERVED[k] then
			props[k] = v
		end
	end
	for _, e in EVENTS do
		if over[e] ~= nil then
			hasEvent = true
		end
	end
	if hasEvent and over.interactive == nil then
		props.interactive = true
	end
	const extra = props.children
	props.children = nil
	const create = hooks.create
	assert(create, "ui: layerwidgets used before widget/init.luau installed the constructor")
	const w = create("Image", props)
	w.texture = layer.tex
	if extra ~= nil then
		for _, c in extra do
			w:add(c)
		end
	end
	return w
end

-- Called at the start of _layoutChildren: creates / updates / removes the widgets of the advanced layers.
function methods:_syncLayerWidgets()
	const set, cx, cy, cw, ch, tr, tg, tb, alpha = self:_layerCanvas()
	const from = if set ~= nil then self:_advancedFrom(set) else nil
	local kids = rawget(self, "_layerKids")

	if set == nil or from == nil or cx == nil or cy == nil or cw == nil or ch == nil or tr == nil or tg == nil or tb == nil or alpha == nil then
		if kids ~= nil then
			for _, w in kids do
				w:remove()
			end
			self._layerKids = nil
		end
		return
	end
	if kids == nil then
		kids = {}
		self._layerKids = kids
	end

	const ex = self.exProps
	const W, H = set.width, set.height
	const seen: { [string]: boolean } = {}
	for i, layer in set.layers do
		if i >= from then
			const over = ex[layer.name] or {}
			seen[layer.name] = true
			local w = kids[layer.name]
			if w == nil then
				w = newLayerWidget(layer, over, i)
				kids[layer.name] = w
			end
			if w.parent ~= self then
				self:add(w) -- (again) when the user cleared the children
			end

			w.texture = layer.tex -- the set is rebuilt after gui:clearImageCache()
			w.visible = if over.visible ~= nil then over.visible else layer.visible
			const lx, ly, lw, lh = placeLayer(layer, over, W, H, cx, cy, cw, ch)
			w.position = { 0, lx - self.ax, 0, ly - self.ay }
			w.size = { 0, lw, 0, lh }
			if over.color == nil then
				local c = rawget(w, "_layerColor")
				if c == nil then
					c = { 1, 1, 1, 1 }
					w._layerColor = c
				end
				c[1], c[2], c[3] = tr, tg, tb
				c[4] = alpha * layer.opacity * (if over.opacity ~= nil then over.opacity else 1)
				w.color = c
			end
			if over.interpolation == nil then
				w.interpolation = self.interpolation
			end
			if over.ZIndex == nil then
				w.ZIndex = i
			end
		end
	end
	for name, w in kids do
		if not seen[name] then
			w:remove()
			kids[name] = nil
		end
	end
end

return {
	methods = methods,
	placeLayer = placeLayer,
	setConstructor = function(create: (kind: string, props: { [string]: any }?) -> any)
		hooks.create = create
	end,
}
