--[[
	ui/widget/layout.luau - Layout: autoSize measuring, list layouts (flow, wrap, flex, alignment) and child placement.
]]

const propslib = require("../props")
const BAR_W = propslib.BAR_W
const normalizeName = propslib.normalizeName
const udim = propslib.udim
const effectslib = require("../effects")
const applyEffects = effectslib.applyEffects
const childSize = effectslib.childSize
const effectDict = effectslib.effectDict
const rawChildSize = effectslib.rawChildSize

-- The Widget methods this file provides; widget/init.luau installs them on the Widget class.
const methods: any = {}

--------------------------------------------------------------------------
-- Layout
--------------------------------------------------------------------------

-- layout.horizontalAlignment ("Left" | "Center" | "Right") / layout.verticalAlignment ("Top" | "Center" | "Bottom") -> 0 / 0.5 / 1
const function alignFraction(value: any, horizontal: boolean): number
	if value == nil then
		return 0
	end
	const key = string.lower(tostring(value))
	if key == "center" or key == "middle" then
		return 0.5
	elseif horizontal and key == "left" or not horizontal and key == "top" then
		return 0
	elseif horizontal and key == "right" or not horizontal and key == "bottom" then
		return 1
	end
	error(
		if horizontal then `ui: layout.horizontalAlignment must be "Left", "Center" or "Right" (got "{tostring(value)}")`
		else `ui: layout.verticalAlignment must be "Top", "Center" or "Bottom" (got "{tostring(value)}")`,
		0
	)
end

-- effects.listLayout.horizontalFlex / verticalFlex: how the free space along the flow direction is shared (UIFlexAlignment)
const FLEX: { [string]: string } = { none = "none", fill = "fill", spacebetween = "between", spacearound = "around", spaceevenly = "evenly" }
-- effects.listLayout.itemLineAlignment: where each item sits across the flow direction (UIListLayout.ItemLineAlignment)
const ITEM_LINE: { [string]: any } = { automatic = false, start = 0, center = 0.5, ["end"] = 1, stretch = "stretch" }

-- UDim-style value: a number (pixels) or { scale, offset }
const function udimValue(v: any, base: number): number
	if v == nil then
		return 0
	elseif type(v) == "number" then
		return v
	end
	return (v[1] or 0) * base + (v[2] or 0)
end

-- effects.padding (UIPadding): a number (all four sides, pixels) or { left, right, top, bottom }, each a number or { scale, offset }.
-- left / right scale with the widget's width, top / bottom with its height.
const function paddingSides(p: any, W: number, H: number): (number, number, number, number)
	if type(p) == "number" then
		return p, p, p, p
	elseif type(p) ~= "table" then
		error("ui: effects.padding must be a number or a table { left, right, top, bottom }", 0)
	end
	return udimValue(p.left, W), udimValue(p.right, W), udimValue(p.top, H), udimValue(p.bottom, H)
end

-- Normalised list layout of a widget, or nil when it has none. `effects.listLayout` (Roblox UIListLayout) wins; the older `layout`
-- table is still understood (its `padding` is the inner padding, its `gap` the spacing).
--   cfg = { horizontal, gap (UDim value), inset (only the older `layout` form has one), wrap, ha, va, stretch, cross (0 / 0.5 / 1 | nil), flex, sort }
const function listConfig(w: any): any
	const fxd = effectDict(w)
	local le = if fxd then fxd.listLayout else nil
	if le == true then
		le = {}
	end
	if le then
		const dir = if le.fillDirection ~= nil then le.fillDirection else le.direction
		const dirName = if dir == nil then "vertical" else normalizeName(dir)
		if dirName ~= "vertical" and dirName ~= "horizontal" then
			error(`ui: effects.listLayout.fillDirection must be "Vertical" or "Horizontal" (got "{tostring(dir)}")`, 0)
		end
		const horizontal = dirName == "horizontal"

		local line = false
		if le.itemLineAlignment ~= nil then
			line = ITEM_LINE[normalizeName(le.itemLineAlignment)]
			if line == nil then
				error(`ui: effects.listLayout.itemLineAlignment must be "Automatic", "Start", "Center", "End" or "Stretch" (got "{tostring(le.itemLineAlignment)}")`, 0)
			end
		end

		const function flexOf(value: any, prop: string): string
			if value == nil then
				return "none"
			end
			const f = FLEX[normalizeName(value)]
			if f == nil then
				error(`ui: effects.listLayout.{prop} must be "None", "Fill", "SpaceBetween", "SpaceAround" or "SpaceEvenly" (got "{tostring(value)}")`, 0)
			end
			return f
		end
		const flexH, flexV = flexOf(le.horizontalFlex, "horizontalFlex"), flexOf(le.verticalFlex, "verticalFlex")
		-- along the flow direction every mode applies; across it only "Fill" does (= every item as wide / tall as the inner area)
		const flex = if horizontal then flexH else flexV
		const crossFlex = if horizontal then flexV else flexH

		-- sortOrder: "LayoutOrder" (default; ties keep insertion order) | "Name" | function(a, b) -> boolean (a before b)
		local sort = le.sortOrder
		if sort ~= nil and type(sort) ~= "function" then
			const key = normalizeName(sort)
			if key ~= "layoutorder" and key ~= "name" then
				error(`ui: effects.listLayout.sortOrder must be "LayoutOrder", "Name" or a function (got "{tostring(sort)}")`, 0)
			end
			sort = key
		end

		const wrapValue = if le.wraps ~= nil then le.wraps else le.wrap
		return {
			horizontal = horizontal,
			gap = le.padding,
			inset = 0,
			wrap = wrapValue == true,
			ha = alignFraction(le.horizontalAlignment, true),
			va = alignFraction(le.verticalAlignment, false),
			stretch = line == "stretch" or crossFlex == "fill",
			cross = if type(line) == "number" then line else nil,
			flex = flex,
			sort = sort or "layoutorder",
		}
	end

	const old = w.layout
	if old then
		return {
			horizontal = old.direction ~= nil and normalizeName(old.direction) == "horizontal",
			gap = old.gap,
			inset = old.padding or 0,
			wrap = old.wrap == true,
			ha = alignFraction(old.horizontalAlignment, true),
			va = alignFraction(old.verticalAlignment, false),
			stretch = old.stretch == true,
			cross = nil,
			flex = "none",
			sort = false,
		}
	end
	return nil
end

-- children in layout order (cfg.sort: "layoutorder" | "name" | function | false); ties keep insertion order
const function orderedChildren(kids: { any }, sort: any): { any }
	if not sort then
		return kids
	end
	if sort == "layoutorder" then
		const first = kids[1] and kids[1].LayoutOrder or 0
		local differs = false
		for _, c in kids do
			if (c.LayoutOrder or 0) ~= first then
				differs = true
				break
			end
		end
		if not differs then
			return kids
		end
	end
	const list = {}
	for i, c in kids do
		list[i] = { c = c, i = i }
	end
	table.sort(list, function(a, b)
		const ca, cb = a.c, b.c
		if sort == "layoutorder" then
			const oa, ob = ca.LayoutOrder or 0, cb.LayoutOrder or 0
			if oa ~= ob then
				return oa < ob
			end
		elseif sort == "name" then
			const na, nb = tostring(ca.name or ""), tostring(cb.name or "")
			if na ~= nb then
				return na < nb
			end
		else
			if sort(ca, cb) then
				return true
			elseif sort(cb, ca) then
				return false
			end
		end
		return a.i < b.i
	end)
	const out = table.create(#list)
	for i, e in list do
		out[i] = e.c
	end
	return out
end

-- Lays out the children inside a W x H box whose origin is (ox, oy) and returns their extent (including layout
-- padding). With apply = false nothing is written (used to measure autoSize content). autoW/autoH say that the
-- axis is being measured, so stretch must not use it; limitW is the width at which wrapping rows break.
function methods:_flowInner(W: number, H: number, limitW: number, ox: number, oy: number, apply: boolean, autoW: boolean, autoH: boolean): (number?, number?)
	const scrolling = self.kind == "ScrollingFrame"
	const proxy = { aw = W, ah = H }
	local extentX, extentY = 0, 0
	const cfg = listConfig(self)

	if cfg then
		const pad = cfg.inset
		const horizontal = cfg.horizontal
		const gap = udimValue(cfg.gap, if horizontal then W else H)
		const wrap = cfg.wrap and horizontal
		const barSpace = if scrolling then BAR_W + 2 else 0
		const ha, va = cfg.ha, cfg.va
		const crossFrac = cfg.cross or (if horizontal then va else ha)
		const flex = cfg.flex
		const innerW, innerH = W - 2 * pad - barSpace, H - 2 * pad
		-- with flex "Fill" the scale part of an item's size along the flow direction is a share of the free space, not a size:
		-- while measuring and breaking rows it counts as 0 (the parent proxy has no extent along that axis)
		-- (only when that axis has a real size: an autoSize axis cannot have free space)
		const fillActive = flex == "fill" and not (if horizontal then autoW else autoH)
		const fillProxy = if fillActive then (if horizontal then { aw = 0, ah = H } else { aw = W, ah = 0 }) else nil

		-- 1. size every item and group the items into lines (one line, or several rows when wrapping)
		--    item = { c, w, h (final size), rw, rh (size before aspectRatio), weight, line, index }
		const lines = { { main = 0, cross = 0, count = 0, weight = 0, items = {} } } -- main / cross: extent along / across the flow
		for _, c in orderedChildren(self.children, cfg.sort) do
			if c.visible then
				c.gui = self.gui
				local forcedW = nil
				if cfg.stretch and not wrap and not horizontal and not autoW then
					forcedW = W - 2 * pad - barSpace
				end
				local weight = 0 -- flex "Fill": the scale part of the size along the flow direction
				if fillProxy then
					const size = c.size
					const auto = c.autoSize and string.find(tostring(c.autoSize), if horizontal then "x" else "y", 1, true)
					if not auto and type(size) == "table" and #size >= 4 then
						weight = math.max(0, if horizontal then size[1] else size[3])
					end
				end
				local rw, rh = rawChildSize(c, if weight > 0 then fillProxy else proxy, forcedW)
				if forcedW then
					rw = forcedW
				end
				if cfg.stretch and not wrap and horizontal and not autoH then
					rh = H - 2 * pad
				end
				local w, h = rw, rh
				if weight == 0 then
					w, h = applyEffects(c, rw, rh) -- an item that gets a share of the free space is sized in step 2
				end

				local line = lines[#lines]
				local pos = if line.count > 0 then line.main + gap else 0
				if wrap and line.count > 0 and pad + pos + w > limitW - pad - barSpace then
					line = { main = 0, cross = 0, count = 0, weight = 0, items = {} }
					table.insert(lines, line)
					pos = 0
				end
				line.main = pos + (if horizontal then w else h)
				line.cross = math.max(line.cross, if horizontal then h else w)
				line.count += 1
				line.weight += weight
				table.insert(line.items, { c = c, w = w, h = h, rw = rw, rh = rh, weight = weight, line = line, index = line.count })
			end
		end

		-- 2. flex "Fill": hand the free space of each line to its items (by scale weight, or equally when none has a scale part), then let
		--    aspectRatio act on the new size. An item whose ratio makes it end up with a different size along the flow direction than the share
		--    it was offered is frozen at that size and the space it did not use (or needs more of) is shared again among the other items, until
		--    nothing changes - so the other items always fill what is left, with no gap.
		if fillActive then
			const mainInner = if horizontal then innerW else innerH
			for _, line in lines do
				const equal = line.weight == 0
				const flexible = {}
				local fixedMain = gap * math.max(0, line.count - 1) -- gaps + items that do not take part
				for _, it in line.items do
					if equal or it.weight > 0 then
						it.share = if equal then 1 else it.weight
						it.frozen = false
						table.insert(flexible, it)
					else
						fixedMain += if horizontal then it.w else it.h
					end
				end
				for _round = 1, #flexible + 1 do
					local sumShare, taken = 0, 0
					for _, it in flexible do
						if it.frozen then
							taken += if horizontal then it.w else it.h
						else
							sumShare += it.share
							taken += if horizontal then it.rw else it.rh -- the offset part of the size
						end
					end
					if sumShare == 0 then
						break
					end
					const free = math.max(0, mainInner - fixedMain - taken)
					local changed = false
					for _, it in flexible do
						if not it.frozen then
							const offered = (if horizontal then it.rw else it.rh) + free * it.share / sumShare
							local w, h = it.rw, it.rh
							if horizontal then w = offered else h = offered end
							it.w, it.h = applyEffects(it.c, w, h)
							if math.abs((if horizontal then it.w else it.h) - offered) > 0.01 then
								it.frozen = true
								changed = true
							end
						end
					end
					if not changed then
						break
					end
				end
				local main, cross = 0, 0
				for i, it in line.items do
					main += (if horizontal then it.w else it.h) + (if i > 1 then gap else 0)
					cross = math.max(cross, if horizontal then it.h else it.w)
				end
				line.main, line.cross = main, cross
			end
		end

		-- 3. positions inside the padded box (alignment is added afterwards) and the extent
		local crossStart = pad
		for _, line in lines do
			local run = pad
			for _, it in line.items do
				if horizontal then
					it.x, it.y = run, crossStart
					run += it.w + gap
				else
					it.x, it.y = pad, run
					run += it.h + gap
				end
				extentX, extentY = math.max(extentX, it.x + it.w), math.max(extentY, it.y + it.h)
			end
			crossStart += line.cross + gap
		end

		if apply then
			-- wrapped rows are aligned as one block too (along the other axis)
			const blockDY = if wrap then math.max(0, innerH - (extentY - pad)) * va else 0
			for _, line in lines do
				const mainFree = math.max(0, (if horizontal then innerW else innerH) - line.main)
				for _, it in line.items do
					const w, h, index = it.w, it.h, it.index
					local mainOffset
					if flex == "none" or flex == "fill" then
						mainOffset = mainFree * (if horizontal then ha else va) -- after "Fill" only what aspectRatio left over
					else
						const n = line.count
						if flex == "between" then
							mainOffset = if n > 1 then mainFree / (n - 1) * (index - 1) else 0
						elseif flex == "around" then
							mainOffset = mainFree / n * (index - 0.5)
						else -- "evenly"
							mainOffset = mainFree / (n + 1) * index
						end
					end
					local dx, dy = 0, 0
					if horizontal then
						dx = mainOffset
						dy = math.max(0, (if wrap then line.cross else innerH) - h) * crossFrac + blockDY
					else
						dy = mainOffset
						dx = math.max(0, innerW - w) * crossFrac
					end
					it.c.aw, it.c.ah = w, h
					it.c.ax, it.c.ay = ox + it.x + math.floor(dx + 0.5), oy + it.y + math.floor(dy + 0.5)
				end
			end
		end
		extentX += pad
		extentY += pad
	else
		for _, c in self.children do
			if c.visible then
				c.gui = self.gui
				const w, h = childSize(c, proxy)
				const px, py = udim(c.position, W, H)
				const rx, ry = px - c.anchor[1] * w, py - c.anchor[2] * h
				if apply then
					c.aw, c.ah, c.ax, c.ay = w, h, ox + rx, oy + ry
				end
				extentX, extentY = math.max(extentX, rx + w), math.max(extentY, ry + h)
			end
		end
	end
	return extentX, extentY
end

-- effects.padding shrinks the box the children are laid out in; the returned extent includes the padding on both sides
-- (so autoSize hugs children + padding, and a ScrollingFrame's content includes the bottom padding).
function methods:_flow(W: number, H: number, limitW: number, ox: number, oy: number, apply: boolean, autoW: boolean, autoH: boolean): (number?, number?)
	const fx = effectDict(self)
	const pad = if fx then fx.padding else nil
	if pad == nil then
		return self:_flowInner(W, H, limitW, ox, oy, apply, autoW, autoH)
	end
	const pl, pr, pt, pb = paddingSides(pad, W, H)
	const ex, ey = self:_flowInner(math.max(0, W - pl - pr), math.max(0, H - pt - pb), math.max(0, limitW - pl - pr), ox + pl, oy + pt, apply, autoW, autoH)
	return ex + pl + pr, ey + pt + pb
end

function methods:_layoutChildren()
	if self.exProps ~= nil or rawget(self, "_layerKids") ~= nil then
		self:_syncLayerWidgets() -- advanced layers of a BOB image are child widgets
	end
	const scrolling = self.kind == "ScrollingFrame"
	if scrolling then
		self.scrollY = math.clamp(self.scrollY, 0, math.max(0, self.contentH - self.ah))
	end
	const ox, oy = self.ax, self.ay - (if scrolling then self.scrollY else 0)
	const extentX, extentY = self:_flow(self.aw, self.ah, self.aw, ox, oy, true, false, false)

	if scrolling then
		self.contentW, self.contentH = extentX, extentY
	end
	for _, c in self.children do
		if c.visible then
			c.gui = self.gui
			if c._wantFocus then
				c._wantFocus = nil
				self.gui:_setFocus(c)
			end
			c:_layoutChildren()
		end
	end
end

return {
	methods = methods,
}
