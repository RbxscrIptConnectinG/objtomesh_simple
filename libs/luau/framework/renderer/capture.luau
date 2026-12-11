--[[
	renderer/capture.luau - screenshots: one frame's draw commands replayed at ANY size into an offscreen image, as one picture and one image per owner (widget).

	renderer:requestCapture({
		scale = 2,                -- size = window size * scale (default 1)   OR   size = { 3840, 2160 }: the biggest size that fits that box, keeping the window's aspect ratio (may be above the window's size)
		flat = true,              -- the whole picture in one image (default true)
		layers = true,            -- also one image per owner: every widget (and every overlay, e.g. the debug panel) on its own (default true)
		skipOverlays = false,     -- leave out what gui:addOverlay draws (the debug panel)
		onDone = function(result) end,
	})
	result = { width, height, scale, flat = buffer?, layers = { { name, x, y, width, height, rgba } }, seconds }   (or { error = "..." }; every image is RGBA8, NOT premultiplied, top row first)

	Scene models: the scene renderer (ui/scene/render.luau) marks every model of a 3D view (and its highlight) with a group, so each model becomes a layer of its own,
	named `Model "<name>"` (or `Model <n>`), cut to what it covers. A model's layer is its picture as it is in the whole frame: the other models of the view are replayed
	depth-only, so what they hide is missing from the layer, and what it hides of them is not drawn there. The shadows it receives are in it, its own highlight too;
	the shadows it casts onto other models are in THEIR layers. Switching layers on and off in the BOB therefore shows / hides models. Models inside a widget that
	has `shaders` stay part of that widget's layer.

	The request is answered after the NEXT frame has been drawn (the owners are only labelled in that frame, see markOwner; the UI does this when `renderer.capturing`): that frame is
	recorded as always, shown as always, and then its command list is replayed once for the picture and once per layer.

	How it looks at a size above the window's
	  - Quads (the UI's rectangles, text, images) and models are replayed as they are: positions are in window pixels and scaled by the viewport, so rectangles and 3D models are as sharp as the
	    size allows. Text glyphs and images are the textures that were rasterised for the window's size, so they get soft when enlarged.
	  - Effect layers (`shaders`, highlights, ambient occlusion) are NOT run again: the images they had in the live frame are stretched. Shader settings are in pixels, and re-running them at another
	    size would change how they look.
	  - Everything is drawn once more, so a screenshot costs about as much as (number of widgets + 1) small frames, plus reading the pixels back and converting them on the CPU
	    (a 4K picture takes a few seconds in Luau). The limits are the GPU's maximum image size and 100 million pixels.
]]

const vk = require("./vk")
const ffi = zune.ffi
const C = vk.C

const UI_STRIDE = require("../configs/renderer").UI_STRIDE

const MAX_PIXELS = 100000000

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

-- Asks for a screenshot of the next frame that is drawn (see the header). Errors when one is already waiting.
function methods:requestCapture(options: any?)
	if self.captureReq ~= nil then
		error("renderer: a screenshot is already waiting for the next frame", 2)
	end
	self.captureReq = options or {}
end

-- Called by the UI before it draws something that belongs to one owner (a widget, an overlay): the commands that follow, until the next mark, are that owner's layer.
-- The scene renderer passes `group` (one table per 3D view) and `key` (one per model): the marks of one group + key are ONE layer of that model, even when they are apart
-- (the model, then its highlight), and the other models of the group are replayed depth-only in it.
-- Does nothing (and costs nothing) unless a screenshot is being taken (`renderer.capturing`), nor inside a shader layer (its commands are not in the frame's list).
function methods:markOwner(label: string, group: any?, key: any?)
	if not self.capturing or #self.layerStack > 0 then
		return
	end
	table.insert(self.captureMarks, { index = #self.cmds + 1, label = label, group = group, key = key })
	self.cur = nil -- quads of two owners must not share a batch
end

-- After the models of a view: what follows belongs to the owner that was marked before the first model again (the rest of the ViewportFrame widget).
function methods:markResume()
	if not self.capturing or #self.layerStack > 0 then
		return
	end
	table.insert(self.captureMarks, { index = #self.cmds + 1, label = "", resume = true })
	self.cur = nil
end

-- GPU pixels (premultiplied, RGBA or BGRA) -> RGBA8 that is not premultiplied, optionally over a background colour {r, g, b, a} (0..1).
-- With `w` (the image's width) it also returns the bounding box (minX, minY, maxX, maxY) of the pixels that are not fully transparent (maxX < 0 = none).
-- Whole pixels are read as one u32: transparent ones (most of a layer) are skipped, opaque ones are only reordered; just the rest is computed per channel.
const function convert(
	raw: buffer,
	count: number,
	bgra: boolean,
	bg: { number }?,
	w: number?
): (buffer, number?, number?, number?, number?)
	const out = buffer.create(count * 4)
	local pr, pg, pb, pa = 0.0, 0.0, 0.0, 0.0 -- the background, premultiplied, 0..255
	local hasBg = false
	if bg ~= nil and bg[4] > 0 then
		hasBg = true
		pr, pg, pb, pa = bg[1] * bg[4] * 255, bg[2] * bg[4] * 255, bg[3] * bg[4] * 255, bg[4] * 255
	end
	local minX, minY, maxX, maxY = math.huge, math.huge, -1, -1
	for i = 0, count - 1 do
		const o = i * 4
		const px = buffer.readu32(raw, o)
		const a = bit32.rshift(px, 24)
		if a == 0 and not hasBg then
			continue
		end
		if a == 255 then
			-- opaque: no background shows through, no division; BGRA only needs red and blue swapped
			buffer.writeu32(
				out,
				o,
				if bgra
					then bit32.bor(
						bit32.band(px, 0xFF00FF00),
						bit32.lshift(bit32.band(px, 255), 16),
						bit32.band(bit32.rshift(px, 16), 255)
					)
					else px
			)
		else
			local r, g, b
			if bgra then
				r, g, b =
					bit32.band(bit32.rshift(px, 16), 255), bit32.band(bit32.rshift(px, 8), 255), bit32.band(px, 255)
			else
				r, g, b =
					bit32.band(px, 255), bit32.band(bit32.rshift(px, 8), 255), bit32.band(bit32.rshift(px, 16), 255)
			end
			local fa: number = a
			if hasBg then
				const k = (255 - a) / 255
				r, g, b, fa = r + pr * k, g + pg * k, b + pb * k, a + pa * k
			end
			if fa >= 254.5 then
				buffer.writeu8(out, o, math.min(255, math.floor(r + 0.5)))
				buffer.writeu8(out, o + 1, math.min(255, math.floor(g + 0.5)))
				buffer.writeu8(out, o + 2, math.min(255, math.floor(b + 0.5)))
				buffer.writeu8(out, o + 3, 255)
			elseif fa > 0 then
				const inv = 255 / fa
				buffer.writeu8(out, o, math.min(255, math.floor(r * inv + 0.5)))
				buffer.writeu8(out, o + 1, math.min(255, math.floor(g * inv + 0.5)))
				buffer.writeu8(out, o + 2, math.min(255, math.floor(b * inv + 0.5)))
				buffer.writeu8(out, o + 3, math.floor(fa + 0.5))
			else
				continue
			end
		end
		if w ~= nil then
			const y = i // w
			const x = i - y * w
			if x < minX then
				minX = x
			end
			if x > maxX then
				maxX = x
			end
			if y < minY then
				minY = y
			end
			maxY = y
		end
	end
	if w == nil then
		return out, nil, nil, nil, nil
	end
	return out, minX, minY, maxX, maxY
end

-- The rectangle (window pixels) the commands list[from..to] can draw into: x0, y0, x1, y1; nil when they draw nothing.
function methods:_captureBounds(list: { any }, from: number, to: number): (number?, number?, number?, number?)
	local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
	const buf = self.cpu :: buffer
	const function add(x0: number, y0: number, x1: number, y1: number, clip: { number }?)
		if clip ~= nil then
			x0, y0, x1, y1 =
				math.max(x0, clip[1]),
				math.max(y0, clip[2]),
				math.min(x1, clip[1] + clip[3]),
				math.min(y1, clip[2] + clip[4])
		end
		if x1 > x0 and y1 > y0 then
			minX, minY, maxX, maxY = math.min(minX, x0), math.min(minY, y0), math.max(maxX, x1), math.max(maxY, y1)
		end
	end
	for i = from, to do
		const cmd = list[i]
		if cmd.kind == "quads" then
			local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
			for v = cmd.first, cmd.first + cmd.count - 1 do
				const o = v * UI_STRIDE
				const px, py = buffer.readf32(buf, o), buffer.readf32(buf, o + 4)
				x0, y0, x1, y1 = math.min(x0, px), math.min(y0, py), math.max(x1, px), math.max(y1, py)
			end
			add(x0, y0, x1, y1, cmd.clip)
		elseif cmd.kind == "model" or cmd.kind == "sky" then
			add(cmd.rect[1], cmd.rect[2], cmd.rect[1] + cmd.rect[3], cmd.rect[2] + cmd.rect[4], cmd.clip)
		elseif cmd.kind == "layer" then
			const s = cmd.scissor
			if s ~= nil and cmd.result ~= nil and not cmd.hidden then
				add(s[1], s[2], s[1] + s[3], s[2] + s[4], nil)
			end
		end
	end
	if maxX <= minX or maxY <= minY then
		return nil, nil, nil, nil
	end
	return minX, minY, maxX, maxY
end

-- Replays `list` into the canvas (cw x ch pixels) and returns the pixels of the rectangle x, y, w, h as the GPU wrote them (premultiplied, RGBA or BGRA order).
function methods:_captureRender(
	canvas: any,
	cw: number,
	ch: number,
	list: { any },
	x: number,
	y: number,
	w: number,
	h: number
): buffer
	const L = self.L
	const size = w * h * 4
	const staging = self:_makeBuffer(size, C.BUFFER_TRANSFER_DST, C.MEM_HOST_VISIBLE + C.MEM_HOST_COHERENT)
	self:_oneTime(function(cb)
		self:_beginPass(cb, self.layerPass, canvas.fbLayer, 2, cw, ch) -- clears to transparent + depth 1
		self.targetW, self.targetH = cw, ch
		self:_replay(cb, list)
		self.targetW, self.targetH = nil, nil
		L.vkCmdEndRenderPass(cb)
		self:_barrier(
			cb,
			canvas.image.image,
			C.LAYOUT_SHADER_READ_ONLY,
			C.LAYOUT_TRANSFER_SRC,
			0,
			C.ACCESS_TRANSFER_READ,
			C.STAGE_FRAGMENT_SHADER,
			C.STAGE_TRANSFER,
			C.ASPECT_COLOR
		)
		ffi.scope(function(a)
			const region = vk.new(
				"VkBufferImageCopy",
				{ aspectMask = C.ASPECT_COLOR, layerCount = 1, ox = x, oy = y, width = w, height = h, depth = 1 },
				a
			)
			L.vkCmdCopyImageToBuffer(cb, canvas.image.image, C.LAYOUT_TRANSFER_SRC, staging.buffer, 1, region)
		end)
	end)
	const raw = buffer.create(size)
	staging.mapped:read(0, raw, 0, size)
	self:_destroyBuffer(staging)
	return raw
end

-- An RGBA image (w x h) cut to the rectangle minX..maxX, minY..maxY (inclusive).
const function cropTo(
	rgba: buffer,
	w: number,
	minX: number,
	minY: number,
	maxX: number,
	maxY: number
): (buffer, number, number)
	const nw, nh = maxX - minX + 1, maxY - minY + 1
	const out = buffer.create(nw * nh * 4)
	for y = 0, nh - 1 do
		buffer.copy(out, y * nw * 4, rgba, ((minY + y) * w + minX) * 4, nw * 4)
	end
	return out, nw, nh
end

-- One image per owner (see the header). `result.layers` gets { name, x, y, width, height, rgba } in draw order.
function methods:_captureLayers(canvas: any, cw: number, ch: number, kx: number, ky: number, bgra: boolean, result: any)
	const root: { any } = self.root
	const marks: { any } = self.captureMarks

	-- 1. the owners in draw order: every mark starts a range (to the next mark); marks with the same group + key, and the resumed owner, are ONE owner of several ranges
	type Owner = { label: string, ranges: { { number } }, group: any?, model: boolean }
	const owners: { Owner } = {}
	const byKey: { [any]: { [any]: Owner } } = {}
	local lastPlain: Owner? = nil
	const function add(owner: Owner, from: number, to: number)
		if to >= from then
			table.insert(owner.ranges, { from, to })
		end
	end
	if #marks == 0 or marks[1].index > 1 then
		const frame: Owner = { label = "Frame", ranges = {}, group = nil, model = false }
		table.insert(owners, frame)
		lastPlain = frame
		add(frame, 1, if #marks == 0 then #root else marks[1].index - 1)
	end
	for i, m in marks do
		const to = if marks[i + 1] ~= nil then marks[i + 1].index - 1 else #root
		if m.resume then
			if lastPlain ~= nil then
				add(lastPlain, m.index, to)
			end
		elseif m.group ~= nil then
			local perGroup = byKey[m.group]
			if perGroup == nil then
				perGroup = {}
				byKey[m.group] = perGroup
			end
			local owner = perGroup[m.key]
			if owner == nil then
				owner = { label = m.label, ranges = {}, group = m.group, model = true }
				perGroup[m.key] = owner
				table.insert(owners, owner)
			end
			add(owner, m.index, to)
		else
			const owner: Owner = { label = m.label, ranges = {}, group = nil, model = false }
			table.insert(owners, owner)
			lastPlain = owner
			add(owner, m.index, to)
		end
	end

	-- the replay list of a view's model: every command of the view in order; the other models only as depth
	const spans: { [any]: { from: number, to: number, ownerOf: { [number]: Owner } } } = {}
	for _, owner in owners do
		if owner.model then
			local span = spans[owner.group]
			if span == nil then
				span = { from = math.huge, to = 0, ownerOf = {} }
				spans[owner.group] = span
			end
			for _, r in owner.ranges do
				span.from, span.to = math.min(span.from, r[1]), math.max(span.to, r[2])
				for i = r[1], r[2] do
					span.ownerOf[i] = owner
				end
			end
		end
	end

	const used: { [string]: number } = {}
	for _, owner in owners do
		-- the rectangle (window pixels) this owner draws into
		local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
		for _, r in owner.ranges do
			const a, b, c, d = self:_captureBounds(root, r[1], r[2])
			if a ~= nil and b ~= nil and c ~= nil and d ~= nil then
				x0, y0, x1, y1 = math.min(x0, a), math.min(y0, b), math.max(x1, c), math.max(y1, d)
			end
		end
		if x1 > x0 and y1 > y0 then
			const px0, py0 = math.clamp(math.floor(x0 * kx), 0, cw), math.clamp(math.floor(y0 * ky), 0, ch)
			const px1, py1 = math.clamp(math.ceil(x1 * kx), 0, cw), math.clamp(math.ceil(y1 * ky), 0, ch)
			if px1 > px0 and py1 > py0 then
				const slice: { any } = {}
				if owner.model then
					const span = spans[owner.group]
					for i = span.from, span.to do
						const cmd = root[i]
						const who = span.ownerOf[i]
						if who == owner then
							table.insert(slice, cmd)
						elseif who ~= nil and cmd.kind == "model" then
							if cmd.pass == nil then
								const depthOnly = table.clone(cmd)
								depthOnly.pass = "depth"
								table.insert(slice, depthOnly)
							elseif cmd.pass == "depth" then
								table.insert(slice, cmd)
							end
						end
					end
				else
					for _, r in owner.ranges do
						for i = r[1], r[2] do
							table.insert(slice, root[i])
						end
					end
				end
				local w, h = px1 - px0, py1 - py0
				const raw = self:_captureRender(canvas, cw, ch, slice, px0, py0, w, h)
				local rgba: buffer? = nil
				local ox, oy = px0, py0
				if owner.model then
					-- the viewport is big, the model usually is not: cut the image to the pixels that were drawn (found while converting)
					const full, minX, minY, maxX, maxY = convert(raw, w * h, bgra, nil, w)
					if minX ~= nil and minY ~= nil and maxX ~= nil and maxY ~= nil and maxX >= minX then
						const cut, nw, nh = cropTo(full, w, minX, minY, maxX, maxY)
						rgba, ox, oy, w, h = cut, px0 + minX, py0 + minY, nw, nh
					end
				else
					rgba = (convert(raw, w * h, bgra, nil))
				end
				if rgba ~= nil then
					local name = owner.label
					const n = (used[name] or 0) + 1
					used[name] = n
					if n > 1 then
						name = `{name} ({n})`
					end
					table.insert(result.layers, { name = name, x = ox, y = oy, width = w, height = h, rgba = rgba })
				end
			end
		end
	end
end

function methods:_captureWork(req: any, canvas: any, cw: number, ch: number): any
	const kx, ky = cw / self.width, ch / self.height
	const root: { any } = self.root

	-- the models read the ambient occlusion image at gl_FragCoord * (1 / size): that size is the canvas now (the entries are rewritten by the next frame that uses this slot)
	const ubo = self.shadowUbo
	for _, cmd in root do
		if cmd.kind == "model" and cmd.occlusion ~= nil and cmd.shadowOffset ~= nil then
			ubo.mapped:writef32(cmd.shadowOffset + 212, 1 / cw)
			ubo.mapped:writef32(cmd.shadowOffset + 216, 1 / ch)
		end
	end

	const bgra = self.format == C.FORMAT_B8G8R8A8_UNORM
	const result: any = { width = cw, height = ch, scale = cw / self.width, layers = {}, background = self.clearColor }

	if req.flat ~= false then
		const raw = self:_captureRender(canvas, cw, ch, root, 0, 0, cw, ch)
		result.flat = (convert(raw, cw * ch, bgra, self.clearColor))
	end

	if req.layers ~= false then
		self:_captureLayers(canvas, cw, ch, kx, ky, bgra, result)
	end
	return result
end

function methods:_capture(req: any): any
	const W, H = self.width, self.height
	local s = req.scale or 1
	if req.size ~= nil then
		s = math.min(req.size[1] / W, req.size[2] / H)
	end
	if not (s > 0) then
		error("screenshot: the scale / size must be above 0", 0)
	end
	const cw, ch = math.max(1, math.floor(W * s + 0.5)), math.max(1, math.floor(H * s + 0.5))
	const limit: number = self.maxImageDim or 4096
	if cw > limit or ch > limit then
		error(`screenshot: {cw} x {ch} is above the biggest image this GPU can make ({limit} pixels per side)`, 0)
	end
	if cw * ch > MAX_PIXELS then
		error(
			`screenshot: {cw} x {ch} is {math.floor(cw * ch / 1e6)} million pixels, the limit is {MAX_PIXELS / 1e6} million`,
			0
		)
	end

	return self:_withCaptureCanvas(cw, ch, function(canvas)
		return self:_captureWork(req, canvas, cw, ch)
	end)
end

-- Makes the canvas of a screenshot (the same kind of image as an effect layer, with a depth image of its own size), runs fn(canvas) and frees it again. Returns what fn returns.
function methods:_withCaptureCanvas(cw: number, ch: number, fn: (any) -> any): any
	const L, dev = self.L, self.dev
	L.vkDeviceWaitIdle(dev)
	const depth = self:_makeImage(cw, ch, self.depthFormat, C.IMAGE_DEPTH_ATTACHMENT, C.MEM_DEVICE_LOCAL)
	const depthView = self:_makeView(depth.image, self.depthFormat, if self.hasStencil then 6 else C.ASPECT_DEPTH)
	const canvas = self:_newTarget(cw, ch, { transferSrc = true, depthView = depthView })
	const ok, res = pcall(fn, canvas)
	self.targetW, self.targetH = nil, nil
	L.vkDeviceWaitIdle(dev)
	self:_destroyTarget(canvas)
	L.vkDestroyImageView(dev, depthView, nil)
	L.vkDestroyImage(dev, depth.image, nil)
	L.vkFreeMemory(dev, depth.memory, nil)
	if not ok then
		error(res, 0)
	end
	return res
end

-- Called by endFrame after the frame that was asked for has been submitted.
function methods:_runCapture()
	const req = self.captureReq
	self.captureReq, self.capturing = nil, false
	const started = os.clock()
	const ok, res = pcall(function()
		return self:_capture(req)
	end)
	const result: any = if ok then res else { error = tostring(res) }
	result.seconds = os.clock() - started
	self.captureMarks = {}
	if type(req.onDone) == "function" then
		const done, err = pcall(req.onDone, result)
		if not done then
			warn(`vkui: the screenshot callback failed: {err}`)
		end
	end
end

return {
	methods = methods,
}
