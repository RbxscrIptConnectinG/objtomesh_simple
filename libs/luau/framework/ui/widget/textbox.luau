--[[
	ui/widget/textbox.luau - Editable text (ui.TextBox): caret, selection, keyboard handling and drawing.
]]

const textlib = require("../text/layout")

-- The Widget methods this file provides; widget/init.luau installs them on the Widget class.
const methods: any = {}

--------------------------------------------------------------------------
-- TextBox (editable text)
--------------------------------------------------------------------------

const KEY = {
	Enter = 257, Escape = 256, Backspace = 259, Delete = 261, Right = 262, Left = 263, Down = 264, Up = 265,
	Home = 268, End = 269, KpEnter = 335, A = 65, C = 67, V = 86, X = 88,
}

const function isWordChar(cp: number): boolean
	return cp ~= 32 and cp ~= 10 and cp ~= 9 and cp ~= 13
end

const function wordLeft(cps: { number }, c: number): number
	local i = c
	while i > 0 and not isWordChar(cps[i]) do
		i -= 1
	end
	while i > 0 and isWordChar(cps[i]) do
		i -= 1
	end
	return i
end

const function wordRight(cps: { number }, c: number): number
	local n, i = #cps, c
	while i < n and not isWordChar(cps[i + 1]) do
		i += 1
	end
	while i < n and isWordChar(cps[i + 1]) do
		i += 1
	end
	return i
end

-- Geometry shared by drawing and mouse hit-testing.
function methods:_boxGeometry(): any
	const pad = self.textPadding or 0
	const ix, iy, iw, ih = self.ax + pad, self.ay + pad, self.aw - 2 * pad, self.ah - 2 * pad
	const layout = self:_textLayout(if self.multiline then math.max(iw, 1) else nil)
	const free = ih - layout.height
	local voff = 0
	if free > 0 then
		if self.valign == "middle" then
			voff = free / 2
		elseif self.valign == "bottom" then
			voff = free
		end
	end
	return { ix = ix, iy = iy, iw = iw, ih = ih, layout = layout, W = math.max(iw, layout.width + 2), voff = voff }
end

function methods:_cps(): { number }
	return textlib.codepoints(tostring(self.text or ""))
end

function methods:_selRange(): (number?, number?)
	return math.min(self.caret, self.selAnchor), math.max(self.caret, self.selAnchor)
end

function methods:_moveCaret(c: number, extend: boolean, keepGoal: boolean?)
	self.caret = c
	if not extend then
		self.selAnchor = c
	end
	if not keepGoal then
		self._goalX = nil
	end
	self._follow = true
	self._blinkT = self.gui.time
end

function methods:_setText(cps: { number }, caret: number)
	self.text = textlib.fromCodepoints(cps)
	self.caret, self.selAnchor = caret, caret
	self._goalX = nil
	self._follow = true
	self._blinkT = self.gui.time
	if self.onChanged then
		self.onChanged(self, self.text)
	end
end

-- Replaces characters (a, b] with `ins` and puts the caret after the inserted text.
function methods:_replaceRange(cps: { number }, a: number, b: number, ins: { number })
	const out = table.create(#cps - (b - a) + #ins)
	table.move(cps, 1, a, 1, out)
	table.move(ins, 1, #ins, a + 1, out)
	table.move(cps, b + 1, #cps, a + #ins + 1, out)
	self:_setText(out, a + #ins)
end

function methods:_insert(str: string)
	if not self.editable then
		return
	end
	const clean: { number } = {}
	for _, cp in textlib.codepoints(str) do
		local keep: number? = cp
		if cp == 10 and not self.multiline then
			keep = 32
		elseif cp == 13 or cp == 127 or (cp < 32 and cp ~= 10 and cp ~= 9) then
			keep = nil
		end
		if keep and self.filter and not self.filter(utf8.char(keep)) then
			keep = nil
		end
		if keep then
			table.insert(clean, keep)
		end
	end
	const cps = self:_cps()
	const n = #cps
	const c, an = math.clamp(self.caret, 0, n), math.clamp(self.selAnchor, 0, n)
	const a, b = math.min(c, an), math.max(c, an)
	if self.maxLength then
		const room = math.max(0, self.maxLength - (n - (b - a)))
		for i = #clean, room + 1, -1 do
			clean[i] = nil
		end
	end
	if #clean == 0 and a == b then
		return
	end
	self:_replaceRange(cps, a, b, clean)
end

function methods:_onKey(key: number, mods: number)
	const gui = self.gui
	const shift = bit32.btest(mods, 1)
	const cmd = bit32.btest(mods, 2) or bit32.btest(mods, 8) -- Ctrl or Super/Cmd
	const byWord = bit32.btest(mods, 2) or bit32.btest(mods, 4) -- Ctrl or Alt
	const cps = self:_cps()
	const n = #cps
	self.caret, self.selAnchor = math.clamp(self.caret, 0, n), math.clamp(self.selAnchor, 0, n)
	const a, b = self:_selRange()
	const editable = self.editable

	if key == KEY.Escape then
		gui:_setFocus(nil)
	elseif cmd and key == KEY.A then
		self.selAnchor = 0
		self:_moveCaret(n, true)
	elseif cmd and (key == KEY.C or key == KEY.X) then
		if a ~= b then
			gui.window:setClipboard(textlib.fromCodepoints(cps, a + 1, b))
			if key == KEY.X and editable then
				self:_replaceRange(cps, a, b, {})
			end
		end
	elseif cmd and key == KEY.V then
		if editable then
			const clip = gui.window:getClipboard()
			if clip and clip ~= "" then
				self:_insert(clip)
			end
		end
	elseif key == KEY.Backspace and editable then
		if a ~= b then
			self:_replaceRange(cps, a, b, {})
		elseif self.caret > 0 then
			self:_replaceRange(cps, if byWord then wordLeft(cps, self.caret) else self.caret - 1, self.caret, {})
		end
	elseif key == KEY.Delete and editable then
		if a ~= b then
			self:_replaceRange(cps, a, b, {})
		elseif self.caret < n then
			self:_replaceRange(cps, self.caret, if byWord then wordRight(cps, self.caret) else self.caret + 1, {})
		end
	elseif key == KEY.Left then
		if a ~= b and not shift then
			self:_moveCaret(a, false)
		else
			self:_moveCaret(if byWord then wordLeft(cps, self.caret) else math.max(0, self.caret - 1), shift)
		end
	elseif key == KEY.Right then
		if a ~= b and not shift then
			self:_moveCaret(b, false)
		else
			self:_moveCaret(if byWord then wordRight(cps, self.caret) else math.min(n, self.caret + 1), shift)
		end
	elseif key == KEY.Home or key == KEY.End then
		local target
		if cmd then
			target = if key == KEY.Home then 0 else n
		else
			const layout = self:_boxGeometry().layout
			const _cx, _cy, li = gui.text:caretPosition(layout, self.caret)
			const first, last = gui.text:lineBounds(layout, li)
			target = if key == KEY.Home then first else last
		end
		self:_moveCaret(target, shift)
	elseif (key == KEY.Up or key == KEY.Down) and self.multiline then
		const layout = self:_boxGeometry().layout
		const x, _, li = gui.text:caretPosition(layout, self.caret)
		self._goalX = self._goalX or x
		local target
		if key == KEY.Up then
			target = if li <= 1 then 0 else gui.text:caretOnLine(layout, li - 1, self._goalX)
		else
			target = if li >= #layout.lines then n else gui.text:caretOnLine(layout, li + 1, self._goalX)
		end
		self:_moveCaret(target, shift, true)
	elseif key == KEY.Enter or key == KEY.KpEnter then
		if self.multiline and editable then
			self:_insert("\n")
		elseif self.onSubmit then
			self.onSubmit(self, self.text)
		end
	end
end

-- Caret index under a window position.
function methods:_pointToCaret(mx: number, my: number): number
	const g = self:_boxGeometry()
	const layout = g.layout
	const ly = my - (g.iy - self._sy) - g.voff
	const li = math.clamp(math.floor(ly / layout.lineHeight) + 1, 1, #layout.lines)
	const hoff = self.gui.text.alignOffset(layout.lines[li].width, g.W, self.align)
	return self.gui.text:caretOnLine(layout, li, mx - (g.ix - self._sx) - hoff)
end

function methods:_drawTextBox(r: any)
	const gui = self.gui
	const g = self:_boxGeometry()
	if g.iw <= 0 or g.ih <= 0 then
		return
	end
	const layout, engine = g.layout, gui.text
	const focused = gui.focus == self
	const n = layout.n
	self.caret, self.selAnchor = math.clamp(self.caret, 0, n), math.clamp(self.selAnchor, 0, n)

	const maxSX = if self.multiline then 0 else math.max(0, layout.width + 2 - g.iw)
	const maxSY = if self.multiline then math.max(0, layout.height - g.ih) else 0
	self._maxSY = maxSY
	if focused and self._follow then -- keep the caret visible after it moved
		self._follow = false
		const cx, cy = engine:caretPosition(layout, self.caret)
		if self.multiline then
			if cy + layout.lineHeight - self._sy > g.ih then
				self._sy = cy + layout.lineHeight - g.ih
			end
			if cy - self._sy < 0 then
				self._sy = cy
			end
		else
			if cx - self._sx > g.iw - 2 then
				self._sx = cx - g.iw + 2
			end
			if cx - self._sx < 0 then
				self._sx = cx
			end
		end
	end
	self._sx, self._sy = math.clamp(self._sx, 0, maxSX), math.clamp(self._sy, 0, maxSY)

	const ox, oy = g.ix - self._sx, g.iy - self._sy + g.voff
	r:pushClip(g.ix, g.iy, g.iw, g.ih)

	if focused and self.selAnchor ~= self.caret then
		const sc = self.selectionColor
		for _, rc in engine:selectionRects(layout, math.min(self.caret, self.selAnchor), math.max(self.caret, self.selAnchor)) do
			const hoff = engine.alignOffset(layout.lines[rc[5]].width, g.W, self.align)
			r:quad(ox + hoff + rc[1], oy + rc[2], rc[3], rc[4], sc[1], sc[2], sc[3], sc[4] or 1)
		end
	end

	if n > 0 then
		engine:draw(r, layout, ox, oy, g.W, layout.height, self:_textRGBA(self.textColor), self.align, "top", self:_smoothText())
	elseif self.placeholder and self.placeholder ~= "" then
		const pl = self:_textLayout(if self.multiline then math.max(g.iw, 1) else nil, self.placeholder)
		engine:draw(r, pl, g.ix, oy, g.iw, pl.height, self:_textRGBA(self.placeholderColor), self.align, "top", self:_smoothText())
	end

	if focused and self.editable and (gui.time - (self._blinkT or 0)) % 1.06 < 0.53 then
		const cx, cy, li = engine:caretPosition(layout, self.caret)
		const hoff = engine.alignOffset(layout.lines[li].width, g.W, self.align)
		local cc = self.caretColor
		if cc == nil then
			cc = self:_textRGBA(self.textColor)
		end
		r:quad(math.floor(ox + hoff + cx), oy + cy, math.max(1, math.floor(layout.size / 14 + 0.5)), layout.lineHeight, cc[1], cc[2], cc[3], cc[4] or 1)
	end
	r:popClip()
end

function methods:focus()
	if self.gui then
		self.gui:_setFocus(self)
	else
		self._wantFocus = true
	end
end

function methods:blur()
	self._wantFocus = nil
	if self.gui and self.gui.focus == self then
		self.gui:_setFocus(nil)
	end
end

function methods:isFocused(): boolean
	return self.gui ~= nil and self.gui.focus == self
end

-- Replaces the content without firing onChanged; the caret moves to the end.
function methods:setText(str: string)
	self.text = tostring(str)
	const n = #self:_cps()
	self.caret, self.selAnchor = n, n
	self._follow = true
end

function methods:selectAll()
	self.selAnchor = 0
	self.caret = #self:_cps()
	self._follow = true
end

return {
	methods = methods,
}
