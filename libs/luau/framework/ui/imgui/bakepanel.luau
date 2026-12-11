--!strict
--[[
	ui/imgui/bakepanel.luau - the "Bake" panel of the debug overlay (ui/imgui/debug.luau): run the lightmap bake and the shadow bake of a scene with every option at hand,
	to fine tune them. Everything is live: change a value, press Bake, look at the result, repeat.

	Lightmaps   method (Gather / Source / Quake2 / Hybrid) and the options of that method (the ones the method does not use are not shown), "Bake lightmaps" runs the
	            bake in slices of a few milliseconds per frame (the app stays responsive; progress bar, Cancel), "Unbake" brings the ordinary lighting back.
	            The values of every method are kept while you switch between methods. "Reset" puts the defaults back.
	Shadows     "Bake shadows" (resolution or texelsPerUnit, margin) and "Unbake". This one blocks for a moment (it waits for the GPU).
	Code        below each bake: the call that repeats it, with the values that differ from the defaults: copy it into your program (Ctrl+A, Ctrl+C in the box) or print it.

	Which scene: the panel looks for ViewportFrame widgets that have a `scene` (a World or a table scene) in the gui; with several, pick one in the list. A scene that is
	not shown in a widget is added with  dbg:addWorld("name", world).  A bake started here uses the overlay's renderer (the app's renderer).

	WHEN things happen: baking, unbaking and the steps of a running bake create and destroy GPU resources (the atlas, the lightmapped model copies). Doing that while a frame is
	being drawn would destroy things that the frame's draw commands already point at (a freeze, flicker), so the buttons only queue the work: bakepanel.tick (the debug overlay
	calls it from gui:onRender, at the start of every frame, before anything is drawn) runs it. Do the same in your own code: call world:bakeLightmaps / unbakeLightmaps /
	job:step / world:bake / world:unbake outside of the draw (at load time, in the `step` function of app:run, or in a gui:onRender callback).

	Untested. Typechecked with luau-lsp.
]]

const Lightmap = require("@libs/luau/framework/ui/scene/lightmap")
const Shadows = require("@libs/luau/framework/ui/scene/shadows")

const bakepanel = {}

type Kind = "number" | "int" | "bool" | "choice" | "pow2"
type Field = {
	key: string, label: string, kind: Kind, default: any,
	min: number?, max: number?, speed: number?, choices: { string }?, tip: string?,
	when: (({ [string]: any }) -> boolean)?, -- shown (and passed) only while this is true
}

const METHODS = { "Gather", "Source", "Quake2", "Hybrid" }
const METHOD_TIPS: { [string]: string } = {
	Gather = "Rays from every luxel: sun, sky and bounces gathered by path tracing. The simple one.",
	Source = "Valve's vrad: patch radiosity (light passed between patches until it settles), supersampled luxels, soft sun.",
	Quake2 = "qrad3 / ArghRad style: hard sun shadows, 8 bit linear lightmaps, minlight, 8 bounces.",
	Hybrid = "Patch radiosity for the bounces, a final gather from every luxel for the result.",
}

const INTERPOLATIONS = { "Bilinear", "Nearest" }
const SUN_SHADOWS = { "Map", "Lightmap" }

const function common(texels: number, angle: number): { Field }
	return {
		{ key = "texelsPerUnit", label = "texelsPerUnit", kind = "number", default = texels, min = 0.05, max = 1000, speed = 0.1, tip = "lightmap luxels per world unit" },
		{ key = "maxSize", label = "maxSize", kind = "pow2", default = 2048, min = 64, max = 4096, tip = "largest atlas side; the density is lowered until everything fits" },
		{ key = "bias", label = "bias", kind = "number", default = 0.01, min = 0, max = 100, speed = 0.002, tip = "ray start offset along the normal (world units)" },
		{ key = "maxChartAngle", label = "maxChartAngle", kind = "number", default = angle, min = 1, max = 89, speed = 0.5, tip = "triangles whose normals differ by less than this (degrees) share a chart" },
		{ key = "smooth", label = "smooth", kind = "number", default = 0, min = 0, max = 8, speed = 0.05, tip = "blur radius (luxels) of the sky and bounce light; the sun's shadow stays sharp" },
		{ key = "sunShadows", label = "sunShadows", kind = "choice", default = "Map", choices = SUN_SHADOWS, tip = "Map: the sun's shadows come from the baked shadow map (same softness for static and moving models, environment.bakedSoftness); Lightmap: baked into the lightmap" },
		{ key = "shadowSmooth", label = "shadowSmooth", kind = "number", default = 0, min = 0, max = 8, speed = 0.05, tip = "blur radius (luxels) of the sun's light: softens the edges of its shadows", when = function(v) return v.sunShadows == "Lightmap" end },
		{ key = "threads", label = "threads", kind = "int", default = -1, min = -1, max = 64, speed = 0.1, tip = "worker threads for the rays: -1 = automatic (cpuLimit of the physical CPU cores), 0 = bake on one thread, n = n workers" },
		{ key = "cpuLimit", label = "cpuLimit", kind = "number", default = 0.5, min = 0.05, max = 1, speed = 0.01, tip = "with automatic threads: the share of the physical CPU cores the worker threads may use (0.5 = half); the rest stays free", when = function(v) return v.threads < 0 end },
		{ key = "shadows", label = "also bake shadows", kind = "bool", default = true, tip = "after the lightmap, bake the shadow map of the static models too (if there is none yet), so that moving models are shadowed by the scenery" },
		{ key = "checkGeometry", label = "check models", kind = "bool", default = true, tip = "warn about two models with faces in the same place (they z-fight and are lit differently)" },
	}
end

const function join(a: { Field }, b: { Field }): { Field }
	const out: { Field } = table.clone(a)
	for _, f in b do
		table.insert(out, f)
	end
	return out
end

const function interp(): Field
	return { key = "interpolation", label = "interpolation", kind = "choice", default = "Bilinear", choices = INTERPOLATIONS, tip = "how the patch light is read between patch centres" }
end

const FIELDS: { [string]: { Field } } = {
	Gather = join(common(4, 40), {
		{ key = "rays", label = "rays", kind = "int", default = 32, min = 1, max = 4096, speed = 1, tip = "sky / bounce rays per luxel" },
		{ key = "bounces", label = "bounces", kind = "int", default = 2, min = 0, max = 64, speed = 0.1 },
		{ key = "sunSamples", label = "sunSamples", kind = "int", default = 4, min = 1, max = 256, speed = 0.2, tip = "shadow rays per luxel towards the sun disc" },
		{ key = "sunAngle", label = "sunAngle", kind = "number", default = 1.5, min = 0, max = 45, speed = 0.05, tip = "angular width of the sun in degrees (the penumbra)" },
	}),
	Source = join(common(4, 40), {
		{ key = "bounces", label = "bounces", kind = "int", default = 100, min = 0, max = 1000, speed = 0.5, tip = "at most; stops earlier when the light settles (threshold)" },
		{ key = "threshold", label = "threshold", kind = "number", default = 0.005, min = 0, max = 1, speed = 0.0005, tip = "stop when a bounce changes the light by less than this share" },
		{ key = "chop", label = "chop", kind = "int", default = 4, min = 1, max = 64, speed = 0.1, tip = "patch size in luxels" },
		{ key = "extra", label = "extra", kind = "bool", default = true, tip = "supersampled luxels (-extra)" },
		{ key = "extrasky", label = "extrasky", kind = "number", default = 1, min = 0.25, max = 64, speed = 0.05, tip = "sky rays: 32 times this" },
		{ key = "softsun", label = "softsun", kind = "number", default = 1.5, min = 0, max = 45, speed = 0.05, tip = "angular width of the sun in degrees" },
		{ key = "maxPatches", label = "maxPatches", kind = "int", default = 2000, min = 16, max = 20000, speed = 10, tip = "patches per chart at most (the chop grows to fit)" },
		{ key = "bounceScale", label = "bounceScale", kind = "number", default = 1, min = 0, max = 64, speed = 0.05, tip = "multiplies the light that comes from the bounces (1 = physical; 3 to 6 for a room lit through a window)" },
		interp(),
	}),
	Quake2 = join(common(1, 20), {
		{ key = "bounces", label = "bounces", kind = "int", default = 8, min = 0, max = 1000, speed = 0.1 },
		{ key = "chop", label = "chop", kind = "int", default = 4, min = 1, max = 64, speed = 0.1, tip = "patch size in luxels" },
		{ key = "extra", label = "extra", kind = "bool", default = false, tip = "5 samples per luxel (-extra)" },
		{ key = "softsun", label = "softsun", kind = "number", default = 0, min = 0, max = 45, speed = 0.05, tip = "0 = a point sun, hard shadows; above it a penumbra of this many degrees" },
		{ key = "sunSamples", label = "sunSamples", kind = "int", default = 32, min = 1, max = 1024, speed = 0.5, tip = "shadow rays per luxel for the soft sun",
			when = function(v) return (v.softsun :: number) > 0 end },
		{ key = "skyRays", label = "skyRays", kind = "int", default = 16, min = 1, max = 4096, speed = 0.5, tip = "sky rays per luxel (the grain of the sky light)" },
		{ key = "lightScale", label = "lightScale", kind = "number", default = 1, min = 0, max = 1000, speed = 0.01, tip = "-scale" },
		{ key = "ambient", label = "ambient", kind = "number", default = 0, min = 0, max = 1000, speed = 0.005, tip = "-ambient: a light added everywhere" },
		{ key = "minLight", label = "minLight", kind = "number", default = 0, min = 0, max = 1000, speed = 0.005, tip = "the darkest a luxel gets" },
		{ key = "maxLight", label = "maxLight", kind = "number", default = 1.53, min = 0.01, max = 1000, speed = 0.01, tip = "the hue-keeping clamp (-maxlight)" },
		{ key = "overbright", label = "overbright", kind = "number", default = 2, min = 1, max = 16, speed = 0.05, tip = "the lightmap stores light up to this multiple of 1" },
		{ key = "maxPatches", label = "maxPatches", kind = "int", default = 2000, min = 16, max = 20000, speed = 10 },
		{ key = "bounceScale", label = "bounceScale", kind = "number", default = 1, min = 0, max = 64, speed = 0.05, tip = "multiplies the light that comes from the bounces (1 = physical)" },
		interp(),
	}),
	Hybrid = join(common(4, 40), {
		{ key = "bounces", label = "bounces", kind = "int", default = 8, min = 0, max = 1000, speed = 0.1 },
		{ key = "threshold", label = "threshold", kind = "number", default = 0.005, min = 0, max = 1, speed = 0.0005 },
		{ key = "chop", label = "chop", kind = "int", default = 8, min = 1, max = 64, speed = 0.1 },
		{ key = "extra", label = "extra", kind = "bool", default = true },
		{ key = "extrasky", label = "extrasky", kind = "number", default = 1, min = 0.25, max = 64, speed = 0.05 },
		{ key = "softsun", label = "softsun", kind = "number", default = 1.5, min = 0, max = 45, speed = 0.05 },
		{ key = "finalGather", label = "finalGather", kind = "int", default = 32, min = 1, max = 4096, speed = 0.5, tip = "rays per luxel of the final gather" },
		{ key = "maxPatches", label = "maxPatches", kind = "int", default = 2000, min = 16, max = 20000, speed = 10 },
		{ key = "bounceScale", label = "bounceScale", kind = "number", default = 1, min = 0, max = 64, speed = 0.05, tip = "multiplies the light that comes from the bounces (1 = physical)" },
	}),
}

const POW2_NAMES = { "64", "128", "256", "512", "1024", "2048", "4096" }

const GRAY = { 0.65, 0.65, 0.7, 1 }
const RED = { 1, 0.35, 0.35, 1 }
const GREEN = { 0.5, 1, 0.55, 1 }

export type WorldEntry = { name: string, world: any }

export type Panel = {
	method: number,
	values: { [string]: { [string]: any } },
	selected: any, -- the chosen scene
	manual: { WorldEntry },
	found: { WorldEntry },
	scanIn: number, -- frames until the next scan of the gui
	pending: { () -> () }, -- work queued by the buttons, done by tick at the start of the next frame
	job: Lightmap.Job?,
	jobStart: number,
	jobMethod: string,
	budgetMs: number,
	lightmapMessage: string?,
	lightmapOk: boolean,
	shadowMode: number, -- 1 resolution, 2 texelsPerUnit
	shadowResolution: number,
	shadowTexels: number,
	shadowAutoMargin: boolean,
	shadowMargin: number,
	shadowMessage: string?,
	shadowOk: boolean,
}

function bakepanel.new(): Panel
	return {
		method = 1, values = {}, selected = nil, manual = {}, found = {}, scanIn = 0, pending = {}, job = nil, jobStart = 0, jobMethod = "Gather", budgetMs = 8,
		lightmapMessage = nil, lightmapOk = true, shadowMode = 1, shadowResolution = 4096, shadowTexels = 8, shadowAutoMargin = true, shadowMargin = 2,
		shadowMessage = nil, shadowOk = true,
	}
end

-- A scene of your own (not found in a ViewportFrame of the gui).
function bakepanel.addWorld(p: Panel, name: string, world: any)
	table.insert(p.manual, { name = name, world = world })
	p.scanIn = 0
end

function bakepanel.destroy(p: Panel)
	table.clear(p.pending)
	const job = p.job
	if job ~= nil then
		job:cancel()
		p.job = nil
	end
end

---------------------------------------------------------------------------
-- scenes
---------------------------------------------------------------------------

const function scan(p: Panel, root: any)
	const list: { WorldEntry } = {}
	const seen: { [any]: boolean } = {}
	for _, e in p.manual do
		if not seen[e.world] then
			seen[e.world] = true
			table.insert(list, e)
		end
	end
	local queue: { any } = { root }
	local head, budget = 1, 3000
	while head <= #queue and budget > 0 do
		const w = queue[head]
		head += 1
		budget -= 1
		const sc = w.scene
		if w.kind == "ViewportFrame" and sc ~= nil and not seen[sc] then
			seen[sc] = true
			const name = tostring(w.Name or w.name or "")
			table.insert(list, { name = if name ~= "" then `ViewportFrame "{name}"` else `ViewportFrame #{#list + 1}`, world = sc })
		end
		const kids: { any } = w.children or {}
		for _, c in kids do
			table.insert(queue, c)
		end
	end
	p.found = list
	local present = false
	for _, e in list do
		if e.world == p.selected then
			present = true
		end
	end
	if not present then
		p.selected = if list[1] ~= nil then list[1].world else nil
	end
end

---------------------------------------------------------------------------
-- values
---------------------------------------------------------------------------

const function valuesFor(p: Panel, method: string): { [string]: any }
	local v = p.values[method]
	if v == nil then
		v = {}
		for _, f in FIELDS[method] do
			v[f.key] = f.default
		end
		p.values[method] = v
	end
	return v :: { [string]: any }
end

const function round4(x: number): number
	return tonumber(string.format("%.4g", x)) or x
end

const function differs(a: any, b: any): boolean
	if type(a) == "number" and type(b) == "number" then
		return math.abs(a - b) > 1e-9
	end
	return a ~= b
end

-- The options table for Lightmap (every shown value passed explicitly), or only the ones that differ from the default (for the code text).
const function buildOptions(method: string, vals: { [string]: any }, onlyChanged: boolean): { [string]: any }
	const o: { [string]: any } = { method = method }
	for _, f in FIELDS[method] do
		if f.when == nil or f.when(vals) then
			const v = vals[f.key]
			if f.key == "shadows" then
				if v == false then
					o.shadows = false -- (true is the default of the option: only when there is none yet)
				end
			elseif not onlyChanged or differs(v, f.default) then
				o[f.key] = v
			end
		end
	end
	return o
end

const function literal(v: any): string
	if type(v) == "string" then
		return `"{v}"`
	end
	return tostring(v)
end

-- `{ method = "Quake2", texelsPerUnit = 32 }` with the keys in the order of the field list
const function tableText(method: string, o: { [string]: any }, withMethod: boolean): string
	const parts: { string } = {}
	if withMethod then
		table.insert(parts, `method = "{method}"`)
	end
	for _, f in FIELDS[method] do
		if o[f.key] ~= nil then
			table.insert(parts, `{f.key} = {literal(o[f.key])}`)
		end
	end
	return if #parts == 0 then "{}" else "{ " .. table.concat(parts, ", ") .. " }"
end

---------------------------------------------------------------------------
-- running
---------------------------------------------------------------------------

-- Called at the START of every frame, before anything is drawn (also while the overlay is hidden): does the work the buttons queued, then advances a running lightmap
-- bake by a slice.
function bakepanel.tick(p: Panel)
	if #p.pending > 0 then
		const work = p.pending
		p.pending = {}
		for _, fn in work do
			const ok, err = pcall(fn)
			if not ok then
				warn("vkui bake: " .. tostring(err))
				p.lightmapOk = false
				p.lightmapMessage = tostring(err)
			end
		end
	end
	const job = p.job
	if job == nil then
		return
	end
	if job:step(p.budgetMs / 1000) then
		p.job = nil
		p.lightmapOk = job.ok
		const seconds = os.clock() - p.jobStart
		p.lightmapMessage = `{p.jobMethod}: {if job.ok then "done" else "failed"} in {string.format("%.1f", seconds)} s` .. (if job.message ~= nil then ` - {job.message}` else "")
		if not job.ok then
			warn("vkui bake: lightmap bake failed: " .. tostring(job.message))
		end
	end
end

-- (queued: the options are copied now, the bake is created at the start of the next frame)
const function startLightmap(p: Panel, renderer: any, world: any, method: string, vals: { [string]: any })
	const options: any = buildOptions(method, vals, false)
	table.insert(p.pending, function()
		const previous = p.job
		if previous ~= nil then
			previous:cancel()
		end
		p.job = Lightmap.start(renderer, world, options)
		p.jobStart = os.clock()
		p.jobMethod = method
		p.lightmapMessage = nil
	end)
end

const function shadowOptions(p: Panel): { resolution: number?, texelsPerUnit: number?, margin: number? }
	return {
		resolution = if p.shadowMode == 1 then p.shadowResolution else nil,
		texelsPerUnit = if p.shadowMode == 2 then p.shadowTexels else nil,
		margin = if p.shadowAutoMargin then nil else p.shadowMargin,
	}
end

const function shadowCode(p: Panel): string
	const parts: { string } = {}
	if p.shadowMode == 1 then
		if p.shadowResolution ~= 4096 then
			table.insert(parts, `resolution = {p.shadowResolution}`)
		end
	else
		table.insert(parts, `texelsPerUnit = {p.shadowTexels}`)
	end
	if not p.shadowAutoMargin then
		table.insert(parts, `margin = {p.shadowMargin}`)
	end
	return if #parts == 0 then "world:bake(renderer)" else `world:bake(renderer, \{ {table.concat(parts, ", ")} \})`
end

---------------------------------------------------------------------------
-- drawing
---------------------------------------------------------------------------

const function drawField(ui: any, vals: { [string]: any }, f: Field, scope: string)
	const id = scope .. f.key
	const label = f.label .. "##" .. id
	ui:itemWidth(-170)
	if f.kind == "bool" then
		const v, changed = ui:editBool(label, id, vals[f.key] :: boolean)
		if changed then
			vals[f.key] = v
		end
	elseif f.kind == "number" or f.kind == "int" then
		const v, changed = ui:editNumber(label, id, vals[f.key] :: number, f.speed, if f.kind == "int" then "%.0f" else nil)
		if changed then
			local x = math.clamp(v, f.min or -math.huge, f.max or math.huge)
			x = if f.kind == "int" then math.floor(x + 0.5) else round4(x)
			vals[f.key] = x
		end
	elseif f.kind == "pow2" then
		local index = 1
		for i, name in POW2_NAMES do
			if tonumber(name) == vals[f.key] then
				index = i
			end
		end
		const i, changed = ui:editCombo(label, id, POW2_NAMES, index)
		if changed then
			vals[f.key] = tonumber(POW2_NAMES[i]) or f.default
		end
	else
		const choices = f.choices :: { string }
		local index = 1
		for i, name in choices do
			if name == vals[f.key] then
				index = i
			end
		end
		const i, changed = ui:editCombo(label, id, choices, index)
		if changed then
			vals[f.key] = choices[i]
		end
	end
	if f.tip ~= nil then
		ui:tooltip(f.tip)
	end
end

const function lightmapSection(p: Panel, ui: any, renderer: any, world: any)
	const methodIndex, methodChanged = ui:editCombo("method##bkMethod", "bkMethod", METHODS, p.method)
	if methodChanged then
		p.method = methodIndex
	end
	const method = METHODS[p.method]
	ui:text(METHOD_TIPS[method], GRAY)
	const vals = valuesFor(p, method)
	const scope = "bk" .. method .. ":"
	for _, f in FIELDS[method] do
		if f.when == nil or f.when(vals) then
			drawField(ui, vals, f, scope)
		end
	end
	if ui:button("Reset values##bkReset") then
		p.values[method] = nil
	end

	ui:separator()
	const job = p.job
	ui:itemWidth(-170)
	const budget, budgetChanged = ui:editNumber("ms per frame##bkBudget", "bkBudget", p.budgetMs, 0.5, "%.1f")
	if budgetChanged then
		p.budgetMs = math.clamp(budget, 1, 200)
	end
	ui:tooltip("how long the bake may take from every frame; more = faster bake, choppier app")
	if job == nil then
		if ui:button("Bake lightmaps##bkStart") then
			startLightmap(p, renderer, world, method, vals)
		end
	else
		if ui:button("Cancel##bkCancel") then
			job:cancel()
			p.job = nil
			p.lightmapOk = false
			p.lightmapMessage = "cancelled"
		end
		ui:sameLine()
		ui:progress(job.progress)
	end
	ui:sameLine()
	if ui:button("Unbake lightmaps##bkUnbake") then
		table.insert(p.pending, function()
			Lightmap.release(world)
			p.lightmapMessage = "lightmaps removed"
			p.lightmapOk = true
		end)
	end
	ui:sameLine()
	ui:text(if Lightmap.isBaked(world) then "baked" else "not baked", if Lightmap.isBaked(world) then GREEN else GRAY)
	if p.lightmapMessage ~= nil then
		ui:textWrapped(p.lightmapMessage)
	end

	const code = `world:bakeLightmaps(renderer, {tableText(method, buildOptions(method, vals, true), method ~= "Gather")})`
	const _, _edited = ui:editText("##bkCode", "bkCode:" .. method, code, 1000)
	if ui:button("Print code##bkPrint") then
		print(code)
	end
end

const function shadowSection(p: Panel, ui: any, renderer: any, world: any)
	ui:itemWidth(-170)
	const mode, modeChanged = ui:editCombo("size by##bkShMode", "bkShMode", { "resolution", "texelsPerUnit" }, p.shadowMode)
	if modeChanged then
		p.shadowMode = mode
	end
	ui:itemWidth(-170)
	if p.shadowMode == 1 then
		const v, changed = ui:editNumber("resolution##bkShRes", "bkShRes", p.shadowResolution, 16, "%.0f")
		if changed then
			p.shadowResolution = math.clamp(math.floor(v + 0.5), 64, 16384)
		end
		const okLimit, limit = pcall(function(): any
			return renderer:maxShadowSize()
		end)
		ui:tooltip(if okLimit then `pixels per side (the device allows {tostring(limit)})` else "pixels per side")
	else
		const v, changed = ui:editNumber("texelsPerUnit##bkShTex", "bkShTex", p.shadowTexels, 0.1, nil)
		if changed then
			p.shadowTexels = math.clamp(round4(v), 0.05, 1000)
		end
	end
	const auto, autoChanged = ui:editBool("margin: automatic##bkShAuto", "bkShAuto", p.shadowAutoMargin)
	if autoChanged then
		p.shadowAutoMargin = auto
	end
	if not p.shadowAutoMargin then
		ui:itemWidth(-170)
		const v, changed = ui:editNumber("margin##bkShMargin", "bkShMargin", p.shadowMargin, 0.05, nil)
		if changed then
			p.shadowMargin = math.max(0, round4(v))
		end
		ui:tooltip("world units added in front of / behind the models along the sun direction")
	end
	if ui:button("Bake shadows##bkShBake") then
		const options = shadowOptions(p)
		table.insert(p.pending, function()
			const ok, result, message = pcall(Shadows.bake, renderer, world, options)
			if not ok then
				p.shadowOk = false
				p.shadowMessage = tostring(result)
			else
				p.shadowOk = (result :: any) == true
				p.shadowMessage = if message ~= nil then tostring(message) else if p.shadowOk then "baked" else "failed"
			end
		end)
	end
	ui:tooltip("bakes the shadows of the static models; waits for the GPU (the app pauses for a moment)")
	ui:sameLine()
	if ui:button("Unbake shadows##bkShUnbake") then
		table.insert(p.pending, function()
			Shadows.unbake(world)
			p.shadowOk = true
			p.shadowMessage = "baked shadows removed"
		end)
	end
	ui:sameLine()
	const baked = Shadows.isBaked(world)
	ui:text(if baked then "baked" else "not baked", if baked then GREEN else GRAY)
	-- to find out which map makes a shadow: switch the other one off for a moment
	const useDyn = ui:editBool("read the dynamic map##bkShDbgDyn", "bkShDbgDyn", Shadows.debug.dynamic)
	Shadows.debug.dynamic = useDyn
	ui:sameLine()
	const useBaked = ui:editBool("read the baked map##bkShDbgBaked", "bkShDbgBaked", Shadows.debug.baked)
	Shadows.debug.baked = useBaked
	if p.shadowMessage ~= nil then
		ui:textWrapped(p.shadowMessage)
	end
	const code = shadowCode(p)
	const _, _edited = ui:editText("##bkShCode", "bkShCode", code, 300)
	if ui:button("Print code##bkShPrint") then
		print(code)
	end
end

function bakepanel.draw(p: Panel, ui: any, renderer: any, gui: any)
	p.scanIn -= 1
	if p.scanIn <= 0 then
		scan(p, gui.root)
		p.scanIn = 30
	end
	const worlds = p.found
	if #worlds == 0 then
		ui:textWrapped("No scene found: there is no ViewportFrame with a scene in the gui. Add one yourself with  dbg:addWorld(\"name\", world).", RED)
		return
	end
	local index = 1
	const names: { string } = {}
	for i, e in worlds do
		table.insert(names, e.name)
		if e.world == p.selected then
			index = i
		end
	end
	if #worlds > 1 then
		const i, changed = ui:editCombo("scene##bkWorld", "bkWorld", names, index)
		if changed then
			p.selected = worlds[i].world
			index = i
		end
	else
		ui:text("Scene: " .. names[1], GRAY)
	end
	const world = worlds[index].world
	ui:heading("Lightmaps")
	lightmapSection(p, ui, renderer, world)
	ui:heading("Shadows")
	shadowSection(p, ui, renderer, world)
end

return bakepanel
