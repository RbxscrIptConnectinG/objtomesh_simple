--[[
	ui/widget/draw.luau - Drawing widgets: scrollbars, outlines, body, content and overlay.
]]

const scenelib = require("../scene")

const propslib = require("../props")
const BAR_W = propslib.BAR_W
const interpolationId = propslib.interpolationId
const methodName = propslib.methodName
const normalizeName = propslib.normalizeName
const resolveAlpha = propslib.resolveAlpha
const placeLayer = require("./layerwidgets").placeLayer
const effectslib = require("../effects")
const OUTLINE_JOIN = effectslib.OUTLINE_JOIN
const OUTLINE_POSITION = effectslib.OUTLINE_POSITION
const effectSetOf = effectslib.effectSetOf
const matrixlib = require("../matrix")
const buildMaterial = matrixlib.buildMaterial
const modelMatrices = matrixlib.modelMatrices

-- The Widget methods this file provides; widget/init.luau installs them on the Widget class.
const methods: any = {}

--------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------

const function scrollbarGeometry(w: any): (number?, number?, number?, number?)
	const maxScroll = w.contentH - w.ah
	if maxScroll <= 0 or w.ah <= 0 then
		return nil
	end
	const trackX = w.ax + w.aw - BAR_W - 1
	const thumbH = math.max(24, w.ah * w.ah / w.contentH)
	const thumbY = w.ay + (w.scrollY / maxScroll) * (w.ah - thumbH)
	return trackX, thumbY, thumbH, maxScroll
end

-- highlight = { fillColor = {r,g,b}, fillTransparency = 0..1, outlineColor = {r,g,b}, outlineTransparency = 0..1, outlineThickness = px,
--               outlineStyle = "Round" | "Miter" | "Bevel", depthMode = "Occluded" | "AlwaysOnTop", resolution = number | { w, h } | false, lowResEdge = "Smooth" | "Sharp" }
-- (all optional; defaults: red fill at 0.5, white outline at 0, 2 px, "Round", "Occluded"). outlineStyle is the shape of the outline: round (circle), miter (sharp square
-- corners) or bevel (cut corners); "Rounded" is accepted for "Round". A transparency that is set overrides the colour's own alpha. false / nil = no highlight.
-- resolution (optional) lowers the size the highlight's mask and outline search work at, to save GPU time: a cap (never above the window's size), either a scale factor (0.5) or a box
-- in pixels ({ 720, 720 }: a bigger window is scaled down to fit it, keeping its aspect ratio). The outline thickness stays in window pixels.
-- lowResEdge (default "Smooth", only matters with a lower resolution): "Smooth" hides the small pixels of the low-resolution mask, "Sharp" shows them as hard pixels (a pixelated look).
const HIGHLIGHT_STYLE_NAMES: { [string]: string } = { round = "Round", rounded = "Round", miter = "Miter", bevel = "Bevel" }

const function normalizeHighlight(h: any): any
	if not h then
		return nil
	end
	const fc, oc = h.fillColor or { 1, 0, 0 }, h.outlineColor or { 1, 1, 1 }
	const mode = normalizeName(h.depthMode or "Occluded")
	local onTop
	if mode == "occluded" then
		onTop = false
	elseif mode == "alwaysontop" then
		onTop = true
	else
		error(`ui: unknown highlight depthMode "{h.depthMode}" (use "Occluded" or "AlwaysOnTop")`, 0)
	end
	const style = HIGHLIGHT_STYLE_NAMES[normalizeName(h.outlineStyle or "Round")]
	if style == nil then
		error(`ui: unknown highlight outlineStyle "{tostring(h.outlineStyle)}" (use "Round", "Miter" or "Bevel")`, 0)
	end
	-- a transparency that is set overrides the colour's alpha; otherwise the colour's alpha is used (fill default: half transparent)
	const fa = if h.fillTransparency ~= nil then 1 - math.clamp(h.fillTransparency, 0, 1) elseif fc[4] ~= nil then fc[4] else 0.5
	const oa = if h.outlineTransparency ~= nil then 1 - math.clamp(h.outlineTransparency, 0, 1) else (oc[4] or 1)
	const edge = normalizeName(h.lowResEdge or "Smooth")
	if edge ~= "smooth" and edge ~= "sharp" then
		error(`ui: unknown highlight lowResEdge "{tostring(h.lowResEdge)}" (use "Smooth" or "Sharp")`, 0)
	end
	return {
		edge = if edge == "sharp" then "Sharp" else "Smooth",
		fill = { fc[1], fc[2], fc[3], fa },
		outline = { oc[1], oc[2], oc[3], oa },
		thickness = math.max(h.outlineThickness or 2, 0),
		style = style,
		onTop = onTop,
		resolution = h.resolution,
	}
end

-- Colour of an outline entry: `color` {r,g,b,a} (default black); `transparency` (0 opaque .. 1 invisible) overrides its alpha.
const function outlineColor(o: any): { number }
	const col = o.color or { 0, 0, 0, 1 }
	return { col[1] or 0, col[2] or 0, col[3] or 0, resolveAlpha(col, o.transparency) }
end

-- positionMode (see OUTLINE_POSITION): where the stroke sits relative to the edge, like Roblox's UIStroke.BorderStrokePosition.
const function outlinePosition(o: any, prop: string): number
	const name = o.positionMode
	if name == nil then
		return 0
	end
	const mode = OUTLINE_POSITION[normalizeName(name)]
	if mode == nil then
		error(`ui: effects.{prop}.positionMode must be "Outer", "Center" or "Inner" (got "{tostring(name)}")`, 0)
	end
	return mode
end

-- Draws the rectangular ring between `lo` and `hi` pixels from the box edge (positive = outside, negative = inside the box).
const function ringQuads(r: any, x: number, y: number, w: number, h: number, lo: number, hi: number, col: { number })
	if hi <= lo then
		return
	end
	if w + 2 * lo <= 0 or h + 2 * lo <= 0 then -- the inside of the ring has collapsed: it is a filled rectangle
		r:quad(x - hi, y - hi, w + 2 * hi, h + 2 * hi, col[1], col[2], col[3], col[4])
		return
	end
	const t = hi - lo
	r:quad(x - hi, y - hi, w + 2 * hi, t, col[1], col[2], col[3], col[4])
	r:quad(x - hi, y + h + lo, w + 2 * hi, t, col[1], col[2], col[3], col[4])
	r:quad(x - hi, y - lo, t, h + 2 * lo, col[1], col[2], col[3], col[4])
	r:quad(x + w + lo, y - lo, t, h + 2 * lo, col[1], col[2], col[3], col[4])
end

-- `outline` effects (UIStroke around the frame itself): rectangular rings relative to the box edge. positionMode "Outer" (default) puts the
-- ring outside the box, "Center" straddles the edge, "Inner" is inside the box. Outer and Center strokes stack outwards (the first touches the
-- box, every next one wraps around the previous); Inner strokes stack inwards. Corners are square; layout and hit testing do not change.
-- inside = false: the parts outside the box (drawn before the widget); inside = true: the parts inside the box (drawn over its background).
function methods:_drawOutlines(r: any, inside: boolean)
	const fx = self.effects
	if fx == nil then
		return
	end
	const list = effectSetOf(fx).outlines
	if #list == 0 then
		return
	end
	const x, y, w, h = self.ax, self.ay, self.aw, self.ah
	local out, inn = 0, 0
	for _, o in list do
		const t = o.thickness or 1
		if t > 0 then
			local lo, hi
			const mode = outlinePosition(o, "outline")
			if mode == 2 then
				lo, hi = -(inn + t), -inn
				inn += t
			elseif mode == 1 then
				lo, hi = out - t / 2, out + t / 2
				out += t / 2
			else
				lo, hi = out, out + t
				out += t
			end
			const col = outlineColor(o)
			if col[4] > 0 then
				if inside then
					ringQuads(r, x, y, w, h, lo, math.min(hi, 0), col)
				else
					ringQuads(r, x, y, w, h, math.max(lo, 0), hi, col)
				end
			end
		end
	end
end

-- Does any `outline` reach into the box (Center / Inner)? Then the body has to draw that part over its background.
function methods:_hasInnerOutline(): boolean
	const fx = self.effects
	if fx == nil then
		return false
	end
	for _, o in effectSetOf(fx).outlines do
		if outlinePosition(o, "outline") ~= 0 and (o.thickness or 1) > 0 then
			return true
		end
	end
	return false
end

-- How far `outlineContent` effects reach beyond the box (pixels, 0 = none).
function methods:_contentOutlinePad(): number
	const fx = self.effects
	if fx == nil then
		return 0
	end
	const list = effectSetOf(fx).contents
	if #list == 0 then
		return 0
	end
	local total = 1
	for _, o in list do
		const t = math.max(o.thickness or 1, 0)
		const mode = outlinePosition(o, "outlineContent")
		total += if mode == 0 then t elseif mode == 1 then t / 2 else 0
	end
	return math.ceil(total)
end

-- `outlineContent` effects (UIStroke around the content: text, image, icon, model): one pass of libs/luau/framework/renderer/shaders/effects/outline.glsl each, in order,
-- so every next outline wraps around the result of the previous. Returns the effect chain for beginLayer and the layer padding, or nil.
function methods:_contentOutlineChain(r: any): ({ any }?, number)
	const fx = self.effects
	if fx == nil then
		return nil, 0
	end
	const list = effectSetOf(fx).contents
	if #list == 0 then
		return nil, 0
	end
	const chain = {}
	for _, o in list do
		const joinName = o.lineJoin or o.join or "Round"
		const join = OUTLINE_JOIN[normalizeName(joinName)]
		if join == nil then
			error(`ui: effects.outlineContent.lineJoin must be "Round", "Miter" or "Bevel" (got "{tostring(joinName)}")`, 0)
		end
		const mode = outlinePosition(o, "outlineContent")
		const one = r:effectsFor({ [if type(o.shader) == "string" then o.shader else "outline.glsl"] = { outlineColor = outlineColor(o), thickness = o.thickness or 1, join = join, mode = mode } })
		for _, entry in one do
			table.insert(chain, entry)
		end
	end
	if #chain == 0 then
		return nil, 0
	end
	return chain, self:_contentOutlinePad()
end

-- Background of this widget, then its content (image, icon, model, text) - the content goes through the `outlineContent` effects when set.
-- (children are drawn separately, in z order)
function methods:_drawBody(r: any, dt: number)
	const x, y, w, h = self.ax, self.ay, self.aw, self.ah
	const gui = self.gui

	if self.kind == "Image" then
		const bg = self.backgroundColor
		if bg then
			r:quad(x, y, w, h, bg[1], bg[2], bg[3], self:_bgAlpha(bg))
		end
	else
		local col = self.color
		if self.kind == "Button" then
			if self.disabled then
				col = self.disabledColor
			elseif gui and gui.pressed == self and gui.hovered == self then
				col = self.pressedColor
			elseif gui and gui.hovered == self then
				col = self.hoverColor
			end
		end
		r:quad(x, y, w, h, col[1], col[2], col[3], self:_bgAlpha(col))
	end

	if self.effects ~= nil and self:_hasInnerOutline() then
		self:_drawOutlines(r, true) -- Center / Inner strokes, over the background
	end

	const chain, pad = self:_contentOutlineChain(r)
	if chain ~= nil then
		local key = rawget(self, "_outlineKey")
		if not key then
			key = {}
			self._outlineKey = key
		end
		r:beginLayer({ x - pad, y - pad, w + 2 * pad, h + 2 * pad }, chain, key)
		self:_drawContent(r, dt)
		r:endLayer()
	else
		self:_drawContent(r, dt)
	end
end

-- Draws the plain layers of a BOB image (see GUI:_layerSet) into the canvas rectangle (cx, cy, cw, ch). Every layer sits where the file puts it,
-- scaled with the canvas, unless exProps[layer name] overrides it: position / size = {scaleX, offsetX, scaleY, offsetY} relative to the
-- canvas rectangle, visible (boolean), opacity (0..1, multiplies the layer's own). Layers are drawn with normal alpha blending.
-- Advanced layers (exProps[name].advanced) and the layers above them are child widgets instead (layerwidgets.luau) and are skipped here.
function methods:_drawLayers(r: any, set: any, cx: number, cy: number, cw: number, ch: number, tr: number, tg: number, tb: number, alpha: number)
	const ex = self.exProps
	if ex ~= nil and rawget(self, "_exChecked") ~= ex then
		self._exChecked = ex
		for name in ex do
			if set.byName[name] == nil then
				warn(`ui: exProps has no layer named "{name}" in this image`)
			end
		end
	end
	const W, H = set.width, set.height
	const interp = self:_interp()
	const from = self:_advancedFrom(set)
	for i, layer in set.layers do
		if from ~= nil and i >= from then
			break
		end
		const over = if ex ~= nil then ex[layer.name] else nil
		const visible = if over ~= nil and over.visible ~= nil then over.visible else layer.visible
		if visible then
			const lx, ly, lw, lh = placeLayer(layer, over, W, H, cx, cy, cw, ch)
			r:quad(lx, ly, lw, lh, tr, tg, tb, alpha * layer.opacity * (if over ~= nil and over.opacity ~= nil then over.opacity else 1), layer.tex, nil, nil, nil, nil, interp)
		end
	end
end

function methods:_drawContent(r: any, dt: number)
	const x, y, w, h = self.ax, self.ay, self.aw, self.ah
	const c = self.color
	const gui = self.gui

	-- the layers of a BOB image (exProps) with the canvas rectangle and tint they are drawn with; nil for everything else
	const layerSet, lcx, lcy, lcw, lch, ltr, ltg, ltb, lta = self:_layerCanvas()
	const imageLayers = if self.kind == "Image" then layerSet else nil
	if imageLayers ~= nil then
		r:pushClip(x, y, w, h)
		self:_drawLayers(r, imageLayers, lcx :: number, lcy :: number, lcw :: number, lch :: number, ltr :: number, ltg :: number, ltb :: number, lta :: number)
		r:popClip()
	elseif self.kind == "Image" then
		const tex = self._svgTex or self:_resolveTex(self.texture)
		if tex then
			local qx, qy, qw, qh, u0, v0, u1, v1 = x, y, w, h, 0, 0, 1, 1
			const ta, ba = tex.width / tex.height, w / math.max(h, 1)
			if self.fit == "contain" then
				if ta > ba then qh = w / ta else qw = h * ta end
				qx, qy = x + (w - qw) / 2, y + (h - qh) / 2
			elseif self.fit == "cover" then
				if ta > ba then
					const f = ba / ta
					u0, u1 = (1 - f) / 2, 1 - (1 - f) / 2
				else
					const f = ta / ba
					v0, v1 = (1 - f) / 2, 1 - (1 - f) / 2
				end
			end
			r:quad(qx, qy, qw, qh, c[1], c[2], c[3], self:_imageAlpha(c), tex, u0, v0, u1, v1, self:_interp())
		end
	end

	const iconLayers = if self.kind == "Button" then layerSet else nil
	if iconLayers ~= nil then
		self:_drawLayers(r, iconLayers, lcx :: number, lcy :: number, lcw :: number, lch :: number, ltr :: number, ltg :: number, ltb :: number, lta :: number)
	end

	const icon = if self.kind == "Button" and iconLayers == nil then (self._svgTex or self:_resolveTex(self.image)) else nil
	if icon then
		const s = math.min(w, h) * (self.imageScale or 0.6)
		local iw, ih = s, s
		const ta = icon.width / icon.height
		if ta > 1 then ih = s / ta elseif ta < 1 then iw = s * ta end
		const t = self.imageTint or { 1, 1, 1, 1 }
		r:quad(x + (w - iw) / 2, y + (h - ih) / 2, iw, ih, t[1], t[2], t[3], t[4] or 1, icon, nil, nil, nil, nil, self:_interp())
	end

	if self.kind == "ModelView" and self.model then
		if not (gui and gui.dragModel == self) then
			self.yaw += (self.autoRotate or 0) * dt
		end
		const mvp, light, camera = modelMatrices(self)
		const mc = self.modelColor
		local viewEffects = if self.viewShaders ~= nil then r:effectsFor(self.viewShaders) else nil
		if viewEffects and #viewEffects > 0 then
			local key = rawget(self, "_viewFxKey")
			if not key then
				key = {}
				self._viewFxKey = key
			end
			r:beginLayer({ x, y, w, h }, viewEffects, key) -- only the model render (incl. highlight) goes through viewShaders
		else
			viewEffects = nil
		end
		r:drawModel(self.model, x, y, w, h, mvp, light, { mc[1], mc[2], mc[3], self:_imageAlpha(mc) }, self:_resolveTex(self.texture), self.doubleSided, self:_interp(), methodName(self.modelTransparencyMethod, "modelTransparencyMethod"), normalizeHighlight(self.highlight), nil, buildMaterial(self, camera))
		if viewEffects then
			r:endLayer()
		end
	end

	if self.kind == "ViewportFrame" and self.scene ~= nil then
		local viewEffects = if self.viewShaders ~= nil then r:effectsFor(self.viewShaders) else nil
		if viewEffects and #viewEffects > 0 then
			local key = rawget(self, "_viewFxKey")
			if not key then
				key = {}
				self._viewFxKey = key
			end
			r:beginLayer({ x, y, w, h }, viewEffects, key)
		else
			viewEffects = nil
		end
		scenelib.render(r, self.scene, x, y, w, h, {
			texture = function(value) return self:_resolveTex(value) end,
			interpolation = interpolationId,
			method = function(value) return methodName(value, "transparencyMethod") end,
			highlight = normalizeHighlight,
			material = function(object, camera)
				return buildMaterial(object, camera, self)
			end,
			defaultInterpolation = self:_interp(),
		})
		if viewEffects then
			r:endLayer()
		end
	end

	if self.kind == "TextBox" then
		self:_drawTextBox(r)
	elseif self.text ~= nil and self.text ~= "" then
		self:_drawText(r)
	end
end

-- Scrollbar and border; drawn after the body (and, with ZIndexBehavior "Sibling", after the children).
function methods:_drawOverlay(r: any)
	const x, y, w, h = self.ax, self.ay, self.aw, self.ah
	const gui = self.gui

	if self.kind == "ScrollingFrame" then
		const tx, ty, th = scrollbarGeometry(self)
		if tx then
			const tc, hc = self.scrollbarColor, self.thumbColor
			r:quad(tx, y, BAR_W, h, tc[1], tc[2], tc[3], tc[4] or 1)
			r:quad(tx, ty, BAR_W, th, hc[1], hc[2], hc[3], hc[4] or 1)
		end
	end

	local b = self.border
	if self.kind == "TextBox" and gui and gui.focus == self then
		b = { width = (b and b.width) or 2, color = self.focusColor }
	end
	if b and b.width and b.width > 0 then
		const bc, bw = b.color or { 1, 1, 1, 0.3 }, b.width
		const ba = bc[4] or 1
		r:quad(x, y, w, bw, bc[1], bc[2], bc[3], ba)
		r:quad(x, y + h - bw, w, bw, bc[1], bc[2], bc[3], ba)
		r:quad(x, y + bw, bw, h - 2 * bw, bc[1], bc[2], bc[3], ba)
		r:quad(x + w - bw, y + bw, bw, h - 2 * bw, bc[1], bc[2], bc[3], ba)
	end
end

return {
	methods = methods,
	scrollbarGeometry = scrollbarGeometry,
}
