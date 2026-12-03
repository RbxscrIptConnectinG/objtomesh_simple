--!strict
--[[
	ui/imgui/propedit.luau - property editor of the debug overlay: shows every field of a widget (or any table) as an editable row, lets you add new fields
	and remove existing ones. The Widgets panel of ui/imgui/debug.luau shows it for the selected widget.

	const propedit = require("@libs/luau/framework/ui/imgui/propedit")
	propedit.draw(ui, widget)     -- inside an ImGui panel (ui = imgui Context); `widget` can be any table

	Rows (name | value):
	  boolean        checkbox
	  number         drag field (drag with the mouse; Ctrl+click types an exact value)
	  string         text field; a drop-down for the props that have a fixed set of names (align, fit, autoSize, fillDirection, depthMode, ...)
	  colour         a table of 3 or 4 numbers under a key that contains "color" (any case): colour picker
	  vector, udim2  a table of 2 to 4 numbers (position, size, anchor, padding ...): one drag field per number; position / size get a "->4" / "->2" button
	                 that switches between {x, y} and {scaleX, offsetX, scaleY, offsetY}
	  other tables   a tree node with their fields (border, effects, shaders, highlight, ...), edited the same way, down to 6 levels and 80 rows per table
	  everything else (functions, userdata, buffers, vectors) is shown, not edited
	  "x" at the end of a row removes the field (the basic fields of a widget - position, size, visible, ZIndex, colours, text of a TextBox and whatever the
	  widget's kind has as a default - cannot be removed, the toolkit reads them without checking).
	  "+ add" at the end of a table: pick a known prop from the list (it is added with its default value), or type any name and choose a type, then press add.
	  Names that are whole numbers are array indices; an empty name appends to an array.

	Edits go straight into the widget and are read by the next frame (the layout is recomputed every frame), with these exceptions: props the toolkit reads
	only when the widget is created (a TextBox's caret state, the child widgets of BOB layers, textures loaded from a path are cached by that path) do not react.
	A value the toolkit rejects (e.g. an effect with a wrong name) raises its normal error on the next frame. Frozen tables refuse changes; the reason is shown
	under the list.

]]

const imgui = require("../imgui")
const Sift = require("@pkgs/Sift")
const DEFAULTS: any = require("@libs/luau/framework/configs/widgets")

const propedit = {}

const MAX_DEPTH = 6
const MAX_ROWS = 80
const REMOVE_W = 30 -- room for the "x" button (label + item spacing)
const CONVERT_W = 46 -- room for the "->4" / "->2" button
const SPACING = 8 -- ImGui's default item spacing

const GRAY = { 0.65, 0.65, 0.7, 1 }
const RED = { 1, 0.35, 0.35, 1 }

-- fields of a widget that are not listed: links to other objects, results of the layout, internals
const HIDDEN: { [string]: boolean } = {
	parent = true,
	children = true,
	gui = true,
	kind = true,
	world = true,
	renderer = true,
	window = true,
	ax = true,
	ay = true,
	aw = true,
	ah = true,
	contentW = true,
	contentH = true,
}

-- fields every widget has: listed, but not removable (see create() in ui/widget/init.luau). The defaults of the widget's kind are added to this.
const BASE_LOCKED: { [string]: boolean } = {
	visible = true,
	ZIndex = true,
	position = true,
	size = true,
	anchor = true,
	scrollY = true,
	textColor = true,
	textSize = true,
	align = true,
	valign = true,
	lineHeight = true,
	textPadding = true,
	color = true,
}

-- fields whose value is one of a fixed set of names (nested ones are looked up as "parent.key" first)
const ENUMS: { [string]: { string } } = {
	align = { "left", "center", "right" },
	valign = { "top", "middle", "bottom" },
	fit = { "stretch", "contain", "cover" },
	autoSize = { "false", "x", "y", "xy" },
	ZIndexBehavior = { "Sibling", "Global" },
	transparencyMethod = { "blend", "dither" },
	modelTransparencyMethod = { "blend", "dither" },
	antiAlias = { "Grayscale", "None" },
	interpolation = { "Linear", "Nearest Neighbor", "Cubic", "Cubic B-spline", "Mitchell", "Lanczos" },
	normalMapFormat = { "OpenGL", "DirectX" },
	fillDirection = { "Vertical", "Horizontal" },
	direction = { "vertical", "horizontal" },
	horizontalAlignment = { "Left", "Center", "Right" },
	verticalAlignment = { "Top", "Center", "Bottom" },
	horizontalFlex = { "None", "Fill", "SpaceBetween", "SpaceAround", "SpaceEvenly" },
	verticalFlex = { "None", "Fill", "SpaceBetween", "SpaceAround", "SpaceEvenly" },
	itemLineAlignment = { "Automatic", "Start", "Center", "End", "Stretch" },
	sortOrder = { "LayoutOrder", "Name" },
	dominantAxis = { "width", "height" },
	positionMode = { "Outer", "Center", "Inner" },
	lineJoin = { "Round", "Miter", "Bevel" },
	depthMode = { "Occluded", "AlwaysOnTop" },
	outlineStyle = { "Round", "Miter", "Bevel" },
	["aspectRatio.type"] = { "fitWithinMaxSize", "scaleWithParentSize" },
}
-- the name "false" in these drop-downs means the value false
const FALSE_ITEM: { [string]: boolean } = { autoSize = true }

type Suggestion = { name: string, value: any }

const function sg(name: string, value: any): Suggestion
	return { name = name, value = value }
end

const OUTLINE: { Suggestion } = {
	sg("color", { 0, 0, 0, 1 }),
	sg("thickness", 1),
	sg("transparency", 0),
	sg("positionMode", "Outer"),
	sg("enabled", true),
}
const OUTLINE_CONTENT: { Suggestion } = {
	sg("color", { 0, 0, 0, 1 }),
	sg("thickness", 2),
	sg("transparency", 0),
	sg("positionMode", "Outer"),
	sg("lineJoin", "Round"),
	sg("enabled", true),
}

-- known fields to add by name, per parent field ("" = the widget itself); the value is the default that gets added
const SUGGESTIONS: { [string]: { Suggestion } } = {
	[""] = {
		sg("Name", ""),
		sg("LayoutOrder", 0),
		sg("clip", true),
		sg("interactive", true),
		sg("disabled", false),
		sg("backgroundTransparency", 0),
		sg("textTransparency", 0),
		sg("imageTransparency", 0),
		sg("transparencyMethod", "blend"),
		sg("antiAlias", "Grayscale"),
		sg("interpolation", "Linear"),
		sg("ZIndexBehavior", "Sibling"),
		sg("autoSize", "xy"),
		sg("border", { width = 1, color = { 1, 1, 1, 1 } }),
		sg("effects", {}),
		sg("shaders", {}),
		sg("viewShaders", {}),
		sg("text", ""),
		sg("font", ""),
		sg("textScaled", false),
		sg("minTextSize", 8),
		sg("maxTextSize", 64),
		sg("wrap", true),
		sg("hoverColor", { 0.33, 0.53, 0.93, 1 }),
		sg("pressedColor", { 0.18, 0.35, 0.7, 1 }),
		sg("disabledColor", { 0.3, 0.3, 0.33, 1 }),
		sg("texture", ""),
		sg("image", ""),
		sg("svg", ""),
		sg("svgColor", { 1, 1, 1, 1 }),
		sg("svgScale", 1),
		sg("fit", "stretch"),
		sg("backgroundColor", { 0, 0, 0, 0 }),
		sg("editable", true),
		sg("multiline", false),
		sg("placeholder", ""),
		sg("maxLength", 100),
		sg("placeholderColor", { 1, 1, 1, 0.35 }),
		sg("selectionColor", { 0.25, 0.45, 0.9, 0.55 }),
		sg("caretColor", { 1, 1, 1, 1 }),
		sg("focusColor", { 0.35, 0.6, 1, 1 }),
		sg("scrollSpeed", 48),
		sg("scrollbarColor", { 1, 1, 1, 0.06 }),
		sg("thumbColor", { 1, 1, 1, 0.35 }),
		sg("modelColor", { 0.8, 0.8, 0.88, 1 }),
		sg("modelTransparencyMethod", "blend"),
		sg("yaw", 0.6),
		sg("pitch", 0.35),
		sg("zoom", 1),
		sg("fov", 0.8),
		sg("autoRotate", 0.5),
		sg("zoomable", false),
		sg("doubleSided", true),
		sg("roughness", 0.5),
		sg("metalness", 0),
		sg("ambientOcclusionStrength", 1),
		sg("normalMapFormat", "OpenGL"),
		sg("highlight", {
			fillColor = { 1, 1, 0, 1 },
			fillTransparency = 0.5,
			outlineColor = { 1, 1, 1, 1 },
			outlineTransparency = 0,
			outlineThickness = 2,
			outlineStyle = "Round",
			depthMode = "Occluded",
		}),
	},
	border = { sg("width", 1), sg("color", { 1, 1, 1, 1 }) },
	effects = {
		sg("aspectRatio", { value = 1, type = "fitWithinMaxSize", dominantAxis = "width" }),
		sg("listLayout", { fillDirection = "Vertical", padding = 4 }),
		sg("padding", 8),
		sg("outline", { color = { 0, 0, 0, 1 }, thickness = 1, positionMode = "Outer" }),
		sg("outlineContent", { color = { 0, 0, 0, 1 }, thickness = 2, positionMode = "Outer", lineJoin = "Round" }),
	},
	aspectRatio = { sg("value", 1), sg("type", "fitWithinMaxSize"), sg("dominantAxis", "width") },
	listLayout = {
		sg("fillDirection", "Vertical"),
		sg("padding", 4),
		sg("sortOrder", "LayoutOrder"),
		sg("wraps", false),
		sg("horizontalAlignment", "Left"),
		sg("verticalAlignment", "Top"),
		sg("horizontalFlex", "None"),
		sg("verticalFlex", "None"),
		sg("itemLineAlignment", "Automatic"),
	},
	outline = OUTLINE,
	outlineContent = OUTLINE_CONTENT,
	highlight = {
		sg("fillColor", { 1, 1, 0, 1 }),
		sg("fillTransparency", 0.5),
		sg("outlineColor", { 1, 1, 1, 1 }),
		sg("outlineTransparency", 0),
		sg("outlineThickness", 2),
		sg("outlineStyle", "Round"),
		sg("depthMode", "Occluded"),
	},
}

-- types offered for a new field
type TypeChoice = { label: string, make: () -> any }
const TYPES: { TypeChoice } = {
	{
		label = "boolean",
		make = function()
			return false
		end,
	},
	{
		label = "number",
		make = function()
			return 0
		end,
	},
	{
		label = "string",
		make = function()
			return ""
		end,
	},
	{
		label = "colour {r, g, b, a}",
		make = function()
			return { 1, 1, 1, 1 }
		end,
	},
	{
		label = "vector {x, y}",
		make = function()
			return { 0, 0 }
		end,
	},
	{
		label = "udim2 {sx, ox, sy, oy}",
		make = function()
			return { 0, 0, 0, 0 }
		end,
	},
	{
		label = "table",
		make = function()
			return {}
		end,
	},
}
const TYPE_LABELS: { string } = {}
for _, t in TYPES do
	table.insert(TYPE_LABELS, t.label)
end

type Adder = { name: string, typeIndex: number }
const adders: { [string]: Adder } = {} -- the "+ add" form of each table, by path

const function adderFor(path: string): Adder
	const existing = adders[path]
	if existing ~= nil then
		return existing
	end
	const created: Adder = { name = "", typeIndex = 1 }
	adders[path] = created
	return created
end
const lockedByKind: { [string]: { [string]: boolean } } = {}
const status = { message = "", failed = false }

type Env = { ui: any, locked: { [string]: boolean }, visited: { [any]: boolean } }

const impl = {}

---------------------------------------------------------------------------
-- small helpers
---------------------------------------------------------------------------

-- Runs a change; a failure (a frozen table, a metamethod that raises) is shown under the list instead of breaking the overlay.
const function attempt(what: string, change: () -> ()): boolean
	const ok, err = pcall(change)
	if ok then
		status.message = ""
		status.failed = false
	else
		status.message = `{what}: {tostring(err)}`
		status.failed = true
	end
	return ok
end

const function fail(text: string)
	status.message = text
	status.failed = true
end

const function keyLess(a: any, b: any): boolean
	const ta, tb = type(a), type(b)
	if ta == "number" and tb == "number" then
		return (a :: number) < (b :: number)
	elseif ta == "number" then
		return true
	elseif tb == "number" then
		return false
	end
	const sa, sb = tostring(a), tostring(b)
	const la, lb = string.lower(sa), string.lower(sb)
	if la ~= lb then
		return la < lb
	end
	return sa < sb
end

const function sortedKeys(t: any, hidden: { [string]: boolean }?): { any }
	const keys: { any } = {}
	for k in t :: { [any]: any } do
		if hidden ~= nil and type(k) == "string" and (hidden[k] or string.sub(k, 1, 1) == "_") then
			continue
		end
		table.insert(keys, k)
	end
	table.sort(keys, keyLess)
	return keys
end

const function keyLabel(key: any): string
	return if type(key) == "number" then `[{tostring(key)}]` else tostring(key)
end

const function short(s: string, n: number): string
	return if #s > n then string.sub(s, 1, n) .. "..." else s
end

const function summary(t: any): string
	local n = 0
	for _ in t :: { [any]: any } do
		n += 1
		if n >= 1000 then
			return "1000+ entries" -- (big tables are not counted in full every frame)
		end
	end
	return if n == 0 then "(empty)" elseif n == 1 then "1 entry" else `{n} entries`
end

-- n when `t` is exactly n numbers at 1..n and minN <= n <= maxN
const function numberArray(t: any, minN: number, maxN: number): number?
	const len = #(t :: { any })
	if len < minN or len > maxN then
		return nil
	end
	local n = 0
	for k, v in t :: { [any]: any } do
		if type(k) ~= "number" or type(v) ~= "number" then
			return nil
		end
		n += 1
	end
	return if n == len then n else nil
end

const function isColorKey(key: any): boolean
	return type(key) == "string" and string.find(string.lower(key), "color", 1, true) ~= nil
end

const function removeKey(owner: any, key: any)
	attempt("remove", function()
		if type(key) == "number" and key >= 1 and key == math.floor(key) and key <= #(owner :: { any }) then
			table.remove(owner :: { any }, key)
		else
			owner[key] = nil
		end
	end)
end

const function lockedFor(w: any): { [string]: boolean }
	const kind = tostring(w.kind)
	local set = lockedByKind[kind]
	if set == nil then
		set = table.clone(BASE_LOCKED)
		const defaults: { [string]: any }? = DEFAULTS[kind]
		if defaults ~= nil then
			for k in defaults do
				set[k] = true
			end
		end
		if kind == "TextBox" then
			set.text = true
		end
		lockedByKind[kind] = set
	end
	return set
end

---------------------------------------------------------------------------
-- rows
---------------------------------------------------------------------------

-- the "x" at the end of a row
const function removeButton(env: Env, owner: any, key: any, removable: boolean)
	if not removable then
		return
	end
	const ui = env.ui
	ui:sameLine()
	if ui:smallButton("x") then
		removeKey(owner, key)
	end
	ui:tooltip("remove this field")
end

function impl.editRow(env: Env, owner: any, key: any, path: string, parentKey: string, depth: number)
	const ui = env.ui
	const value = owner[key]
	const t = type(value)
	const id = `{path}/{tostring(key)}`
	const removable = not (depth == 0 and type(key) == "string" and env.locked[key] == true)
	const reserve = if removable then -REMOVE_W else -1
	const label = keyLabel(key)

	ui:nextRow()
	ui:nextColumn()
	ui:pushId(id)
	if t == "table" then
		const colorN = if isColorKey(key) then numberArray(value, 3, 4) else nil
		const vectorN = if colorN == nil then numberArray(value, 2, 4) else nil
		if colorN ~= nil then
			ui:text(label)
			ui:nextColumn()
			const c: { number } = { value[1], value[2], value[3], if colorN == 4 then value[4] else 1 }
			ui:itemWidth(reserve)
			if ui:colorEdit("##v", id, c, if colorN == 3 then imgui.ColorEditFlags.NoAlpha else 0) then
				attempt("set", function()
					for i = 1, colorN do
						value[i] = c[i]
					end
				end)
			end
			removeButton(env, owner, key, removable)
		elseif vectorN ~= nil then
			ui:text(label)
			const udimKey = depth == 0 and (key == "position" or key == "size")
			if udimKey and vectorN == 4 then
				ui:tooltip("scaleX, offsetX, scaleY, offsetY")
			end
			ui:nextColumn()
			const convertible = udimKey and (vectorN == 2 or vectorN == 4)
			const extra = (if convertible then CONVERT_W else 0) + (if removable then REMOVE_W else 0)
			const w = math.max(36, (ui:availWidth() - extra - SPACING * (vectorN - 1)) / vectorN)
			for i = 1, vectorN do
				if i > 1 then
					ui:sameLine()
				end
				ui:itemWidth(w)
				-- pixels step by 1; the scale parts of a udim2 and everything else adapt to the value
				const pixels = udimKey and (vectorN == 2 or i % 2 == 0)
				const v, changed = ui:editNumber("##" .. tostring(i), `{id}/{i}`, value[i], if pixels then 1 else nil)
				if changed then
					attempt("set", function()
						value[i] = v
					end)
				end
			end
			if convertible then
				ui:sameLine()
				if ui:smallButton(if vectorN == 2 then "->4" else "->2") then
					if vectorN == 2 then
						attempt("set", function()
							owner[key] = { 0, value[1], 0, value[2] }
						end)
					else
						attempt("set", function()
							owner[key] = { value[2], value[4] }
						end)
					end
				end
				ui:tooltip(
					if vectorN == 2
						then "switch to {scaleX, offsetX, scaleY, offsetY}"
						else "switch to {x, y} (the offsets; the scales are dropped)"
				)
			end
			removeButton(env, owner, key, removable)
		else
			ui:treeRow(label, 0, function()
				ui:textDisabled(summary(value))
				removeButton(env, owner, key, removable)
			end, function()
				if depth >= MAX_DEPTH then
					ui:nextRow()
					ui:nextColumn()
					ui:textDisabled("(too deep)")
				elseif env.visited[value] then
					ui:nextRow()
					ui:nextColumn()
					ui:textDisabled("(the same table as one above)")
				else
					env.visited[value] = true
					impl.editTable(env, value, id, if type(key) == "string" then key else parentKey, depth + 1)
					env.visited[value] = nil
				end
			end)
		end
	else
		ui:text(label)
		ui:nextColumn()
		const choices = if type(key) == "string" then (ENUMS[`{parentKey}.{key}`] or ENUMS[key]) else nil
		if t == "boolean" and not (choices ~= nil and FALSE_ITEM[key] == true) then
			const v, changed = ui:editBool("##v", id, value)
			if changed then
				attempt("set", function()
					owner[key] = v
				end)
			end
			removeButton(env, owner, key, removable)
		elseif t == "number" then
			ui:itemWidth(reserve)
			const v, changed = ui:editNumber("##v", id, value)
			if changed then
				attempt("set", function()
					owner[key] = v
				end)
			end
			removeButton(env, owner, key, removable)
		elseif choices ~= nil and (t == "string" or (value == false and FALSE_ITEM[key] == true)) then
			const items: { string } = table.clone(choices)
			const current = if value == false then "false" else value :: string
			local index = table.find(items, current)
			if index == nil then
				table.insert(items, current) -- a value that is not in the list stays selectable
				index = #items
			end
			ui:itemWidth(reserve)
			const picked, changed = ui:editCombo("##v", id, items, index :: number)
			if changed then
				const chosen = items[picked]
				attempt("set", function()
					owner[key] = if chosen == "false" and FALSE_ITEM[key] == true then false else chosen
				end)
			end
			removeButton(env, owner, key, removable)
		elseif t == "string" then
			if #(value :: string) > 1000 then
				ui:textDisabled(`{short(value :: string, 40)} ({#(value :: string)} characters, too long to edit here)`)
			else
				ui:itemWidth(reserve)
				const v, changed = ui:editText("##v", id, value)
				if changed then
					attempt("set", function()
						owner[key] = v
					end)
				end
			end
			removeButton(env, owner, key, removable)
		else
			ui:textDisabled(short(tostring(value), 70))
			removeButton(env, owner, key, removable)
		end
	end
	ui:popId()
end

-- the "+ add" node at the end of a table
function impl.addRow(env: Env, owner: any, path: string, parentKey: string, depth: number)
	const ui = env.ui
	ui:nextRow()
	ui:nextColumn()
	ui:pushId(path .. "/+add")
	ui:treeRow("+ add", 0, function() end, function()
		const form = adderFor(path)
		const known = SUGGESTIONS[if depth == 0 then "" else parentKey]
		if known ~= nil then
			const names: { string } = { "(choose)" }
			const open: { Suggestion } = {}
			for _, s in known do
				if owner[s.name] == nil then
					table.insert(names, s.name)
					table.insert(open, s)
				end
			end
			if #open > 0 then
				ui:nextRow()
				ui:nextColumn()
				ui:text("known")
				ui:nextColumn()
				ui:itemWidth(-1)
				-- always shown as "(choose)": picking an entry adds it
				const picked, changed = ui:editCombo("##known", path .. "/known", names, 1)
				if changed and picked > 1 then
					const s = open[picked - 1]
					const value = s.value
					attempt("add", function()
						owner[s.name] = if type(value) == "table" then Sift.Dictionary.copyDeep(value) else value
					end)
				end
			end
		end
		ui:nextRow()
		ui:nextColumn()
		ui:text("name")
		ui:nextColumn()
		ui:itemWidth(-1)
		const typed, nameChanged = ui:editText("##name", path .. "/name", form.name, 63)
		if nameChanged then
			form.name = typed
		end
		ui:nextRow()
		ui:nextColumn()
		ui:text("type")
		ui:nextColumn()
		ui:itemWidth(-1)
		const typeIndex, typeChanged = ui:editCombo("##type", path .. "/type", TYPE_LABELS, form.typeIndex)
		if typeChanged then
			form.typeIndex = typeIndex
		end
		ui:nextRow()
		ui:nextColumn()
		ui:nextColumn()
		if ui:button("add") then
			const name = form.name
			const make = TYPES[form.typeIndex].make
			local added = false
			if name == "" then
				if depth == 0 then
					fail("type a name for the new field")
				else
					added = attempt("add", function()
						table.insert(owner :: { any }, make())
					end)
				end
			else
				const key: any = if string.match(name, "^%d+$") ~= nil then tonumber(name) else name
				if depth == 0 and type(key) == "string" and (HIDDEN[key] or string.sub(key, 1, 1) == "_") then
					fail(`"{name}" is reserved`)
				elseif owner[key] ~= nil then
					fail(`"{name}" already exists (as a field, or as a method of the widget)`)
				else
					added = attempt("add", function()
						owner[key] = make()
					end)
				end
			end
			if added then
				form.name = ""
			end
		end
		if depth > 0 then
			ui:sameLine()
			ui:textDisabled("(no name: append)")
		end
	end)
	ui:popId()
end

function impl.editTable(env: Env, owner: any, path: string, parentKey: string, depth: number)
	const keys = sortedKeys(owner, if depth == 0 then HIDDEN else nil)
	for i, key in keys do
		if i > MAX_ROWS then
			env.ui:nextRow()
			env.ui:nextColumn()
			env.ui:textDisabled(`... {#keys - MAX_ROWS} more`)
			break
		end
		impl.editRow(env, owner, key, path, parentKey, depth)
	end
	impl.addRow(env, owner, path, parentKey, depth)
end

---------------------------------------------------------------------------

-- The editor for `w` (a widget or any table). Call it inside a panel. Several can be on screen if `id` differs.
function propedit.draw(ui: any, w: any, id: string?)
	const base = id or "w"
	const env: Env = { ui = ui, locked = if w.kind ~= nil then lockedFor(w) else {}, visited = { [w] = true } }
	ui:propertyTable("props:" .. base, function()
		impl.editTable(env, w, base, "", 0)
	end)
	if status.message ~= "" then
		ui:text(status.message, if status.failed then RED else GRAY)
	end
end

-- The last failed change (also shown under the list); "" when the last change worked
function propedit.lastError(): string
	return if status.failed then status.message else ""
end

return propedit
