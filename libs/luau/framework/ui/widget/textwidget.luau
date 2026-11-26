--[[
	ui/widget/textwidget.luau - Text for widgets: font lookup, measuring and autoSize, alpha / interpolation lookups, SVG sources (Image / Button `svg`) and drawing the text.
]]

const svglib = require("../../image").libs.svg

const propslib = require("../props")
const BAR_W = propslib.BAR_W
const interpolationId = propslib.interpolationId
const normalizeName = propslib.normalizeName
const resolveAlpha = propslib.resolveAlpha
const udim = propslib.udim

-- The Widget methods this file provides; widget/init.luau installs them on the Widget class.
const methods: any = {}

--------------------------------------------------------------------------
-- Text
--------------------------------------------------------------------------

function methods:_font(): any
	const gui = self.gui
	local w: any = self
	while w do
		if w.font then
			return gui:_resolveFont(w.font)
		end
		w = w.parent
	end
	if gui.defaultFont then
		return gui:_resolveFont(gui.defaultFont)
	end
	error('ui: this widget has text but no font. Set font = "path/to/font.ttf" on it (or a parent), or pass font to ui.createApp.', 0)
end

function methods:_textLayout(maxW: number?, override: string?, sizeOverride: number?): any
	const fnt = self:_font()
	const str = if override ~= nil then override else tostring(self.text)
	const fontSize = sizeOverride or self.textSize
	const key = `{tostring(fnt)}|{fontSize}|{self.lineHeight}|{tostring(maxW)}|{str}`
	const slot = if override ~= nil then "_tlp" else "_tl"
	const cached = self[slot]
	if cached and cached.key == key then
		return cached.layout
	end
	const layout = self.gui.text:layout(fnt, str, fontSize, maxW, self.lineHeight)
	self[slot] = { key = key, layout = layout }
	return layout
end

-- Content extent (children + own text), measured with `W`/`H` as the parent size children resolve their scale against.
-- limitW is the width at which wrapping layouts break rows; textWidth the width available to wrapped text (nil = unwrapped).
function methods:_measureContent(W: number, H: number, limitW: number, autoW: boolean, autoH: boolean, textWidth: number?): (number?, number?)
	local ex, ey = self:_flow(W, H, limitW, 0, 0, false, autoW, autoH)
	if self.kind == "ScrollingFrame" then
		ex += BAR_W + 2
	end
	if self.text ~= nil then
		const pad = self.textPadding or 0
		const wraps = self.wrap or (self.kind == "TextBox" and self.multiline)
		const layout = self:_textLayout(if wraps and textWidth then textWidth - 2 * pad else nil)
		ex = math.max(ex, layout.width + 2 * pad)
		ey = math.max(ey, layout.height + 2 * pad)
	end
	return ex, ey
end

-- Final size of this widget inside `parent` (anything with aw/ah), honouring autoSize. forcedW: width imposed by the
-- parent's layout (stretch), which wins over an automatic X axis.
function methods:_resolveSize(parent: any, forcedW: number?): (number?, number?)
	const specW, specH = udim(self.size, parent.aw, parent.ah)
	const mode = self.autoSize
	const autoX = (mode == "x" or mode == "xy") and not forcedW
	const autoY = mode == "y" or mode == "xy"
	if not autoX and not autoY then
		return forcedW or specW, specH
	end
	const fixedW = forcedW or specW
	const W = if autoX then 0 else fixedW
	const H = if autoY then 0 else specH
	const limitW = if autoX then (if specW > 0 then specW else math.huge) else fixedW
	const cw, ch = self:_measureContent(W, H, limitW, autoX, autoY, if autoX then nil else fixedW)
	return if autoX then math.max(specW, cw) else fixedW, if autoY then math.max(specH, ch) else specH
end

-- Largest font size (within minTextSize..maxTextSize) at which the text fits the box (textScaled).
function methods:_fitTextSize(innerW: number, innerH: number): number
	const fnt = self:_font()
	const str = tostring(self.text)
	local lo, hi = math.max(1, self.minTextSize or 6), math.max(1, self.maxTextSize or 200)
	const key = `{tostring(fnt)}|{innerW}|{innerH}|{str}|{tostring(self.wrap)}|{self.lineHeight}|{lo}|{hi}`
	const cached = self._fit
	if cached and cached.key == key then
		return cached.size
	end
	local best = lo
	while lo <= hi do
		const mid = (lo + hi) // 2
		const l = self.gui.text:layout(fnt, str, mid, if self.wrap then innerW else nil, self.lineHeight)
		if l.width <= innerW + 0.5 and l.height <= innerH + 0.5 then
			best = mid
			lo = mid + 1
		else
			hi = mid - 1
		end
	end
	self._fit = { key = key, size = best }
	return best
end

-- antiAlias (text glyph smoothing): nil | "Grayscale" (default, smooth edges) | "None" (hard-edged 1-bit glyphs, for pixel fonts)
const ANTIALIAS: { [string]: boolean } = { grayscale = true, greyscale = true, smooth = true, default = true, none = false, off = false }

function methods:_interp(): number
	const value = self.interpolation
	if value == nil then
		return 0
	end
	const cached = self._interpCache
	if cached and cached[1] == value then
		return cached[2]
	end
	const id = interpolationId(value)
	self._interpCache = { value, id }
	return id
end

-- true = smooth glyph edges
function methods:_smoothText(): boolean
	const value = self.antiAlias
	if value == nil or value == true then
		return true
	elseif value == false then
		return false
	end
	const smooth = ANTIALIAS[normalizeName(value)]
	if smooth == nil then
		error(`ui: unknown antiAlias "{value}" (use nil / "Grayscale" or "None")`, 0)
	end
	return smooth
end

function methods:_bgAlpha(color: { number }?): number
	local t = self.backgroundTransparency
	if t == nil then
		t = self.transparency
	end
	return resolveAlpha(color, t)
end

function methods:_imageAlpha(color: { number }?): number
	return resolveAlpha(color, self.imageTransparency)
end

-- textColor / any text colour with the final alpha (textTransparency overrides it; a disabled widget is dimmed)
function methods:_textRGBA(color: { number }?): { number }
	const c = color or self.textColor
	const a = resolveAlpha(c, self.textTransparency)
	return { c[1], c[2], c[3], a * (if self.disabled then 0.5 else 1) }
end

-- A texture value may be a Texture, or a file path (PNG / SVG) / SVG markup that is loaded for you.
const function looksSvg(s: string): boolean
	return string.find(s, "<", 1, true) ~= nil or string.find(string.lower(s), "%.svg$") ~= nil
end

-- the SVG a widget shows: its `svg` prop, or an SVG path / markup given as `texture` (Image) / `image` (Button)
function methods:_svgSource(): any?
	const src = self.svg
	if src ~= nil and src ~= false then
		return src
	end
	local v
	if self.kind == "Image" then
		v = self.texture
	elseif self.kind == "Button" then
		v = self.image
	end
	if type(v) == "string" and looksSvg(v) then
		return v
	end
	return nil
end

-- Texture object for a texture-like prop value (nil while it is unavailable)
function methods:_resolveTex(value: any): any?
	const kind = type(value)
	if kind ~= "string" and kind ~= "buffer" then
		return value -- already a texture object (or nil)
	end
	if kind == "string" and (self.kind == "Image" or self.kind == "Button") and looksSvg(value) then
		return nil -- drawn by the SVG path (rasterized at the widget's size)
	end
	const gui = self.gui
	if not gui then
		return nil
	end
	return gui:_pathTexture(value)
end

-- The separate layers of a BOB image (file path or buffer) when this widget has `exProps`; nil otherwise (draw the flattened texture instead).
function methods:_layerSetFor(value: any): any?
	if self.exProps == nil then
		return nil
	end
	const kind = type(value)
	if kind ~= "buffer" and not (kind == "string" and not looksSvg(value)) then
		return nil
	end
	const gui = self.gui
	if not gui then
		return nil
	end
	return gui:_layerSet(value)
end

-- SVG (Image `svg`, Button `svg`): keep a texture rasterized at the widget's current pixel size.
function methods:_svgRelease()
	const tex = self._svgTex
	if not tex then
		return
	end
	self._svgTex, self._svgBase, self._svgSize, self._svgWant = nil, nil, nil, nil
	tex:destroy()
end

function methods:_svgSync(gui: any)
	const src = self:_svgSource()
	const isImage, isButton = self.kind == "Image", self.kind == "Button"
	if src == nil or not (isImage or isButton) then
		self:_svgRelease()
		return
	end
	const doc = gui:_svgDoc(src)
	if not doc then
		return
	end
	const dw, dh = doc.width, doc.height
	const w, h = self.aw, self.ah
	local tw, th
	local stretch = false
	if isImage then
		if w < 1 or h < 1 then
			return
		end
		if self.fit == "contain" then
			const k = math.min(w / dw, h / dh)
			tw, th = dw * k, dh * k
		elseif self.fit == "cover" then
			const k = math.max(w / dw, h / dh)
			tw, th = dw * k, dh * k
		else
			tw, th = w, h
			stretch = true
		end
	else
		const s = math.min(w, h) * (self.imageScale or 0.6)
		if s < 1 then
			return
		end
		const ta = dw / dh
		tw, th = s, s
		if ta > 1 then
			th = s / ta
		elseif ta < 1 then
			tw = s * ta
		end
	end
	const k = self.svgScale or 1
	tw, th = tw * k, th * k
	const big = math.max(tw, th)
	const cap = self.svgMaxSize or 2048
	if big > cap then
		tw, th = tw * cap / big, th * cap / big
	end
	tw, th = math.max(1, math.floor(tw + 0.5)), math.max(1, math.floor(th + 0.5))

	local colorKey = self.svgColor
	if type(colorKey) == "table" then
		colorKey = table.concat(colorKey, ",")
	end
	const baseKey = `{gui._svgEpoch or 0}|{tostring(doc)}|{tostring(colorKey)}|{if stretch then "s" else "f"}|{tostring(self.svgBleed)}`
	const sizeKey = `{tw}x{th}`
	if baseKey == self._svgBase and sizeKey == self._svgSize then
		return
	end
	if self._svgTex and baseKey == self._svgBase then
		-- only the size changed: wait until it has settled (a window drag would otherwise rasterize every frame)
		if self._svgWant ~= sizeKey then
			self._svgWant = sizeKey
			self._svgWantTime = gui.time
		end
		if gui.time - self._svgWantTime < (self.svgDelay or 0.12) then
			return
		end
	end

	const ok, rw, rh, rgba = pcall(svglib.render, doc, tw, th, {
		color = self.svgColor, bleed = self.svgBleed, preserveAspectRatio = if stretch then "none" else nil,
	})
	self._svgBase, self._svgSize, self._svgWant = baseKey, sizeKey, nil -- (also after an error, so it is not retried every frame)
	if not ok then
		warn("ui: svg: " .. tostring(rw))
		return
	end
	const tex = gui.renderer:createTexture(rw, rh, rgba)
	const old = self._svgTex
	self._svgTex = tex
	gui._svgLive[self] = true
	if old then
		old:destroy()
	end
end

function methods:_drawText(r: any)
	const pad = self.textPadding or 0
	const innerW, innerH = self.aw - 2 * pad, self.ah - 2 * pad
	const scaledSize = if self.textScaled and innerW > 0 and innerH > 0 then self:_fitTextSize(innerW, innerH) else nil
	const layout = self:_textLayout(if self.wrap then innerW else nil, nil, scaledSize)
	const color = self:_textRGBA(self.textColor)
	self.gui.text:draw(r, layout, self.ax + pad, self.ay + pad, innerW, innerH, color, self.align, self.valign, self:_smoothText())
end

return {
	methods = methods,
}
