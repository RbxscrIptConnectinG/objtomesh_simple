--[[
	ui/effects.luau - How a child is sized, and the `effects` prop (aspectRatio, padding, listLayout, outline, outlineContent).
]]

const propslib = require("./props")
const normalizeName = propslib.normalizeName
const udim = propslib.udim

const function rawChildSize(c: any, parent: any, forcedW: number?): (number?, number?)
	if c.autoSize then
		return c:_resolveSize(parent, forcedW)
	end
	return udim(c.size, parent.aw, parent.ah)
end

-- effects.aspectRatio = { value = width / height, type = "fitWithinMaxSize" | "scaleWithParentSize", dominantAxis = "width" | "height" }
-- (or just the number). Works like Roblox's UIAspectRatioConstraint; w, h are the size the widget would have without it.
--   fitWithinMaxSize (default):  the largest box with that ratio that fits inside w x h.
--   scaleWithParentSize:         the dominant axis keeps the size from `size` (it follows the parent when that size uses scale)
--                                and the other axis is derived from it, so the widget may grow beyond w x h on the other axis.
const function applyAspectRatio(ar: any, w: number, h: number): (number, number)
	local value, kind, axis = ar, "fitwithinmaxsize", "width"
	if type(ar) == "table" then
		value = ar.value
		if ar.type ~= nil then
			kind = normalizeName(ar.type)
		end
		if ar.dominantAxis ~= nil then
			axis = normalizeName(ar.dominantAxis)
		end
	end
	if type(value) ~= "number" or not (value > 0) then
		error("ui: effects.aspectRatio.value must be a number greater than 0 (width / height)", 0)
	end
	if kind ~= "fitwithinmaxsize" and kind ~= "scalewithparentsize" then
		error(`ui: effects.aspectRatio.type must be "fitWithinMaxSize" or "scaleWithParentSize" (got "{tostring(ar.type)}")`, 0)
	end
	if axis ~= "width" and axis ~= "height" then
		error(`ui: effects.aspectRatio.dominantAxis must be "width" or "height" (got "{tostring(ar.dominantAxis)}")`, 0)
	end
	if kind == "fitwithinmaxsize" then
		if w / value <= h then
			return w, w / value
		end
		return h * value, h
	end
	if axis == "width" then
		return w, w / value
	end
	return h * value, h
end

--------------------------------------------------------------------------
-- The `effects` prop in its two forms
--   dict:   { aspectRatio = {...}, listLayout = {...}, padding = ..., outline = {...}, outlineContent = {...} }
--   array:  { { name = "listLayout", props = {...} }, { name = "outline", props = {...} }, ... }   (order = index; `enabled = false` skips an entry)
-- `outline` / `outlineContent` can occur several times in the array form (the first is innermost, each next one wraps around the previous
-- one); in the dict form they take one props table, or an array of props tables. Everything else: the last entry of a name wins.
--------------------------------------------------------------------------

type EffectSet = { dict: { [string]: any }, outlines: { any }, contents: { any }, sig: { any }, sigN: number }

const OUTLINE_POSITION: { [string]: number } = { outer = 0, center = 1, inner = 2 }
const EFFECT_NAMES: { [string]: string } = {
	aspectratio = "aspectRatio", listlayout = "listLayout", padding = "padding", outline = "outline", outlinecontent = "outlineContent",
}
const effectSets: { [any]: EffectSet } = setmetatable({}, { __mode = "k" }) :: any
const sigScratch: { any } = {}

-- Cheap fingerprint of the structure of an effects table (which entries, which props tables), to notice when it was replaced or reordered.
const function effectsSignature(fx: any): number
	local n = 0
	if fx[1] == nil then
		sigScratch[1], sigScratch[2], sigScratch[3], sigScratch[4], sigScratch[5] = fx.aspectRatio, fx.listLayout, fx.padding, fx.outline, fx.outlineContent
		return 5
	end
	local i = 1
	while fx[i] ~= nil do
		const e = fx[i]
		sigScratch[n + 1], sigScratch[n + 2], sigScratch[n + 3] = e.name, e.props, e.enabled
		n += 3
		i += 1
	end
	return n
end

const function addEffect(set: EffectSet, name: any, props: any, where: string)
	const key = EFFECT_NAMES[normalizeName(name)]
	if key == nil then
		error(`ui: unknown effect "{tostring(name)}" in {where} (expected aspectRatio, listLayout, padding, outline or outlineContent)`, 0)
	end
	if key == "outline" or key == "outlineContent" then
		const list = if key == "outline" then set.outlines else set.contents
		const many = type(props) == "table" and props[1] ~= nil
		for _, p in (if many then props else { props }) do
			if p ~= false then
				if p == true then
					p = {}
				end
				if type(p) ~= "table" then
					error(`ui: effects.{key} must be a table of props (got {type(p)})`, 0)
				end
				if p.thickness ~= nil and (type(p.thickness) ~= "number" or p.thickness < 0) then
					error(`ui: effects.{key}.thickness must be a number >= 0`, 0)
				end
				if p.positionMode ~= nil and OUTLINE_POSITION[normalizeName(p.positionMode)] == nil then
					error(`ui: effects.{key}.positionMode must be "Outer", "Center" or "Inner" (got "{tostring(p.positionMode)}")`, 0)
				end
				if p.enabled ~= false then
					table.insert(list, p)
				end
			end
		end
	else
		set.dict[key] = props
	end
end

const function effectSetOf(fx: any): EffectSet
	const set = effectSets[fx]
	const n = effectsSignature(fx)
	if set ~= nil and set.sigN == n then
		local same = true
		for i = 1, n do
			if set.sig[i] ~= sigScratch[i] then
				same = false
				break
			end
		end
		if same then
			return set
		end
	end
	const fresh: EffectSet = { dict = {}, outlines = {}, contents = {}, sig = table.move(sigScratch, 1, n, 1, {}), sigN = n }
	if fx[1] == nil then
		for _, name in { "aspectRatio", "listLayout", "padding", "outline", "outlineContent" } do
			if fx[name] ~= nil then
				addEffect(fresh, name, fx[name], "effects")
			end
		end
	else
		local i = 1
		while fx[i] ~= nil do
			const e = fx[i]
			if type(e) ~= "table" or e.name == nil then
				error("ui: effects[" .. i .. '] must be { name = "...", props = {...} }', 0)
			end
			if e.enabled ~= false then
				addEffect(fresh, e.name, if e.props == nil then true else e.props, `effects[{i}]`)
			end
			i += 1
		end
	end
	effectSets[fx] = fresh
	return fresh
end

-- The effects of a widget as { aspectRatio, listLayout, padding } (dict form), or nil when it has none.
const function effectDict(w: any): any
	const fx = w.effects
	if fx == nil then
		return nil
	end
	if fx[1] == nil and fx.outline == nil and fx.outlineContent == nil then
		return fx
	end
	return effectSetOf(fx).dict
end

const OUTLINE_JOIN: { [string]: number } = { round = 0, miter = 1, bevel = 2 }

-- every kind of effect a widget can carry (`effects` prop); later effects slot in here
const function applyEffects(c: any, w: number, h: number): (number, number)
	const fx = effectDict(c)
	if fx == nil then
		return w, h
	end
	if fx.aspectRatio ~= nil then
		w, h = applyAspectRatio(fx.aspectRatio, w, h)
	end
	return w, h
end

const function childSize(c: any, parent: any, forcedW: number?): (number?, number?)
	const w, h = rawChildSize(c, parent, forcedW)
	return applyEffects(c, w, h)
end

return {
	OUTLINE_JOIN = OUTLINE_JOIN,
	OUTLINE_POSITION = OUTLINE_POSITION,
	applyEffects = applyEffects,
	childSize = childSize,
	effectDict = effectDict,
	effectSetOf = effectSetOf,
	rawChildSize = rawChildSize,
}
