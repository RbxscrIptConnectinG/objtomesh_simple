--[[
	image.luau - image importer (PNG, SVG, BOB)

	const w, h, rgba = image.decode(bytes, options?)       -- PNG, SVG or BOB file contents (string or buffer)
	const w, h, rgba = image.decodeFile("textures/brick.png", options?)
	const levels = image.mipChain(rgba, w, h)              -- { {width=, height=, data=}, ... } level 0 = the input

	PNG (all colour types / bit depths, interlaced or not - see png.luau), SVG (see svg/) and BOB (our own layered format - see bob/ and
	bob/BOB.md; its layers are flattened) are supported. An SVG is rasterized at its
	intrinsic size; `options` = { width =, height =, scale =, color =, background =, preserveAspectRatio =, bleed = } picks another size or
	look (they are the svg.rasterize options; PNG ignores them).
	Output is RGBA8 (non-premultiplied) in a buffer, top row first.
	image.libs.svg / image.libs.png / image.libs.bob give direct access to svg/ / png.luau / bob/ (bob.encode, bob.decodeLayers ...).
	Errors are thrown with a message that names the problem (use pcall when importing user files).
]]

const png = require("@self/png")
const svg = require("@self/svg")
const bob = require("@self/bob")
const hdr = require("@self/hdr")

const image = {}

-- The format libraries, so other modules need only require("@libs/luau/framework/image"): image.libs.svg (parse / render / rasterize ...), image.libs.png, image.libs.bob
image.libs = { png = png, svg = svg, bob = bob, hdr = hdr } -- (hdr: Radiance .hdr pictures with floating point colours, see hdr.luau; image.decode does not read them)

function image.isPNG(data: string | buffer): boolean
	const b: buffer = if type(data) == "string" then buffer.fromstring(data) else data
	return buffer.len(b) >= 8 and buffer.readu8(b, 0) == 137 and buffer.readstring(b, 1, 3) == "PNG"
end

function image.isBOB(data: string | buffer): boolean
	return bob.isBOB(data)
end

function image.isSVG(data: string | buffer): boolean
	return svg.isSVG(data)
end

function image.decode(data: string | buffer, options: { [string]: any }?): (number?, number?, buffer?)
	if image.isPNG(data) then
		return png.decode(data)
	end
	if bob.isBOB(data) then
		return bob.decode(data, options)
	end
	if svg.isSVG(data) then
		return svg.rasterize(data, options and options.width, options and options.height, options)
	end
	error("image: only PNG, SVG and BOB files are supported")
end

function image.extension(path: string): string?
	const ext = string.match(path, "%.([%w]+)$")
	return if ext then string.lower(ext) else nil
end

function image.basename(path: string): string
	return string.match(path, "([^/\\]+)$") or path
end

function image.decodeFile(path: string, options: { [string]: any }?): (number?, number?, buffer?)
	return image.decode(zune.fs.readFileSync(path, true), options)
end

-- In-place vertical flip.
function image.flipY(rgba: buffer, width: number, height: number)
	const rowBytes = width * 4
	const tmp = buffer.create(rowBytes)
	for y = 0, height // 2 - 1 do
		const a, bb = y * rowBytes, (height - 1 - y) * rowBytes
		buffer.copy(tmp, 0, rgba, a, rowBytes)
		buffer.copy(rgba, a, rgba, bb, rowBytes)
		buffer.copy(rgba, bb, tmp, 0, rowBytes)
	end
end

-- Box-filtered mip chain (alpha-weighted so transparent texels do not darken the edges).
-- Returns { { width, height, data } ... } with level 0 being the input buffer itself.
function image.mipChain(rgba: buffer, width: number, height: number): { { [string]: any } }
	const levels = { { width = width, height = height, data = rgba } }
	local cw, ch, cur = width, height, rgba
	while cw > 1 or ch > 1 do
		const nw, nh = math.max(1, cw // 2), math.max(1, ch // 2)
		const nxt = buffer.create(nw * nh * 4)
		for y = 0, nh - 1 do
			const y0, y1 = math.min(2 * y, ch - 1), math.min(2 * y + 1, ch - 1)
			for x = 0, nw - 1 do
				const x0, x1 = math.min(2 * x, cw - 1), math.min(2 * x + 1, cw - 1)
				local sa, sr, sg, sb = 0, 0, 0, 0
				local ur, ug, ub = 0, 0, 0
				for i = 1, 4 do
					const sx = if i % 2 == 1 then x0 else x1
					const sy = if i <= 2 then y0 else y1
					const o = (sy * cw + sx) * 4
					const r, g, bl, a = buffer.readu8(cur, o), buffer.readu8(cur, o + 1), buffer.readu8(cur, o + 2), buffer.readu8(cur, o + 3)
					sa += a
					sr += r * a
					sg += g * a
					sb += bl * a
					ur += r
					ug += g
					ub += bl
				end
				const o = (y * nw + x) * 4
				if sa > 0 then
					buffer.writeu8(nxt, o, math.floor(sr / sa + 0.5))
					buffer.writeu8(nxt, o + 1, math.floor(sg / sa + 0.5))
					buffer.writeu8(nxt, o + 2, math.floor(sb / sa + 0.5))
				else
					buffer.writeu8(nxt, o, (ur + 2) // 4)
					buffer.writeu8(nxt, o + 1, (ug + 2) // 4)
					buffer.writeu8(nxt, o + 2, (ub + 2) // 4)
				end
				buffer.writeu8(nxt, o + 3, (sa + 2) // 4)
			end
		end
		table.insert(levels, { width = nw, height = nh, data = nxt })
		cw, ch, cur = nw, nh, nxt
	end
	return levels
end

return image
