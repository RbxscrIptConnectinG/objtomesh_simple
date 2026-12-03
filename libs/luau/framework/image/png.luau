--!strict
--[[
	png.luau - PNG decoder and a small encoder (png.encode(width, height, rgba) -> file bytes, see below)

	const width, height, rgba = png.decode(fileContents)       -- rgba: buffer, width*height*4 bytes (RGBA8, non-premultiplied, top row first)

	Everything the PNG specification allows is decoded: colour types 0 (grey), 2 (RGB), 3 (palette), 4 (grey + alpha), 6 (RGBA) at every legal
	bit depth (1, 2, 4, 8, 16), palettes with tRNS, grey / RGB colour keys (tRNS), and Adam7 interlacing. Animated PNG (APNG) is supported.
	Uses zune.serde.zlib.

	More control:
	const image = png.decodeEx(fileContents, {
		output = "rgba16",        -- "rgba8" (default) | "rgba16": 8 bytes per pixel, four little-endian u16 (0..65535); keeps 16-bit precision
		frames = true,            -- also decode every APNG frame (see image.frames)
		checkCrc = true,          -- verify every chunk's CRC-32 (default false)
		tolerant = true,          -- truncated / damaged pixel data: the missing rows stay zero instead of raising an error
		maxPixels = 4096 * 4096,  -- refuse bigger images (default 16384 * 16384)
	})
	image.width, image.height, image.pixels, image.format, image.info, image.frames

	const info = png.info(fileContents)                   -- everything except the pixels (cheap, nothing is decompressed except text / profile chunks)
	info.width, info.height, info.bitDepth, info.colorTypeName ("grayscale" | "rgb" | "indexed" | "grayscale-alpha" | "rgba"),
	info.channels, info.interlaced, info.hasAlpha (alpha channel or tRNS), info.palette ({ {r, g, b, a} }), info.gamma (gAMA, e.g. 0.45455),
	info.srgbIntent (0..3), info.chromaticities (cHRM), info.iccProfileName / info.iccProfile (iCCP), info.physical ({ x, y, unit }, pixels per
	metre when unit == "meter"), info.background ({ r, g, b } 0..255), info.significantBits (sBIT), info.modified (tIME), info.text
	({ [keyword] = text } from tEXt / zTXt / iTXt), info.exif (eXIf bytes), info.animation ({ frames, plays, defaultIsFrame }) for APNG.

	APNG: image.pixels is the default image (what a viewer without animation support shows). With `frames = true`, image.frames is a list of
	{ pixels, delay, x, y, width, height, dispose, blend }: `pixels` is the whole canvas (width * height RGBA8) as it looks while that frame is
	shown, i.e. already composited with dispose / blend applied, so you can upload each one as a texture; `delay` is in seconds; x / y / width /
	height / dispose / blend ("none" | "background" | "previous", "source" | "over") describe the frame's own rectangle. Animation frames are always RGBA8.

	16-bit samples become 8-bit by rounding (v * 255 / 65535), not by dropping the low byte. Gamma, ICC profiles and cHRM are reported, never applied.
]]

const png = {}

const SIGNATURE = { 137, 80, 78, 71, 13, 10, 26, 10 }
const ADAM7: { { number } } = {
	{ 0, 0, 8, 8 },
	{ 4, 0, 8, 8 },
	{ 0, 4, 4, 8 },
	{ 2, 0, 4, 4 },
	{ 0, 2, 2, 4 },
	{ 1, 0, 2, 2 },
	{ 0, 1, 1, 2 },
}
const DEFAULT_MAX_PIXELS = 16384 * 16384

export type Palette = { { number } } -- { {r, g, b, a} } with 0..255 values

export type Info = {
	width: number,
	height: number,
	bitDepth: number,
	colorType: number, -- 0, 2, 3, 4 or 6
	colorTypeName: string,
	channels: number,
	interlaced: boolean,
	hasAlpha: boolean,
	palette: Palette?,
	gamma: number?,
	srgbIntent: number?,
	chromaticities: {
		whiteX: number,
		whiteY: number,
		redX: number,
		redY: number,
		greenX: number,
		greenY: number,
		blueX: number,
		blueY: number,
	}?,
	iccProfileName: string?,
	iccProfile: buffer?,
	physical: { x: number, y: number, unit: string }?, -- unit: "meter" | "unknown"
	background: { r: number, g: number, b: number }?,
	significantBits: { number }?,
	modified: { year: number, month: number, day: number, hour: number, minute: number, second: number }?,
	text: { [string]: string },
	exif: buffer?,
	animation: { frames: number, plays: number, defaultIsFrame: boolean }?, -- plays = 0: forever
}

export type Frame = {
	pixels: buffer, -- the whole canvas (width * height RGBA8) while this frame is shown
	delay: number, -- seconds
	x: number,
	y: number,
	width: number,
	height: number,
	dispose: string, -- "none" | "background" | "previous"
	blend: string, -- "source" | "over"
}

export type Image = {
	width: number,
	height: number,
	pixels: buffer,
	format: string, -- "rgba8" | "rgba16"
	info: Info,
	frames: { Frame }?,
}

export type DecodeOptions = {
	output: string?, -- "rgba8" (default) | "rgba16"
	frames: boolean?,
	checkCrc: boolean?,
	tolerant: boolean?,
	maxPixels: number?,
}

type Chunk = { name: string, offset: number, size: number } -- offset = first byte of the chunk's data

type Header = {
	width: number,
	height: number,
	depth: number,
	ctype: number,
	channels: number,
	interlace: number,
}

--------------------------------------------------------------------------
-- Byte helpers
--------------------------------------------------------------------------

const function be32(b: buffer, o: number): number
	return buffer.readu8(b, o) * 16777216
		+ buffer.readu8(b, o + 1) * 65536
		+ buffer.readu8(b, o + 2) * 256
		+ buffer.readu8(b, o + 3)
end

const function be16(b: buffer, o: number): number
	return buffer.readu8(b, o) * 256 + buffer.readu8(b, o + 1)
end

const function toBuffer(data: string | buffer): buffer
	if type(data) == "string" then
		return buffer.fromstring(data)
	end
	return data
end

local crcTable: buffer? = nil

const function crc32(b: buffer, from: number, count: number): number
	local t: buffer
	const existing = crcTable
	if existing ~= nil then
		t = existing
	else
		t = buffer.create(1024)
		for n = 0, 255 do
			local c = n
			for _ = 1, 8 do
				if bit32.band(c, 1) == 1 then
					c = bit32.bxor(0xEDB88320, bit32.rshift(c, 1))
				else
					c = bit32.rshift(c, 1)
				end
			end
			buffer.writeu32(t, n * 4, c)
		end
		crcTable = t
	end
	local c = 0xFFFFFFFF
	for i = from, from + count - 1 do
		c = bit32.bxor(buffer.readu32(t, bit32.band(bit32.bxor(c, buffer.readu8(b, i)), 0xFF) * 4), bit32.rshift(c, 8))
	end
	return bit32.bxor(c, 0xFFFFFFFF)
end

const function zlibDecompress(data: buffer): buffer
	const zlib = zune.serde and zune.serde.zlib
	if not zlib then
		error(
			"png: zune.serde.zlib is unavailable; decode the image yourself and call renderer:createTexture(w, h, rgba)",
			3
		)
	end
	return (zlib.decompress :: (buffer) -> buffer)(data) -- cast: zlib.decompress is overloaded (buffer | string)
end

-- first NUL at or after `from` (before `limit`), or nil
const function findNul(b: buffer, from: number, limit: number): number?
	for i = from, limit - 1 do
		if buffer.readu8(b, i) == 0 then
			return i
		end
	end
	return nil
end

const function scaleTo8(v: number, depth: number): number
	if depth == 8 then
		return v
	elseif depth == 16 then
		return (v * 255 + 32767) // 65535
	end
	return v * 255 // (bit32.lshift(1, depth) - 1)
end

--------------------------------------------------------------------------
-- Chunks and header
--------------------------------------------------------------------------

const COLOR_NAMES: { [number]: string } = {
	[0] = "grayscale",
	[2] = "rgb",
	[3] = "indexed",
	[4] = "grayscale-alpha",
	[6] = "rgba",
}
const CHANNELS: { [number]: number } = { [0] = 1, [2] = 3, [3] = 1, [4] = 2, [6] = 4 }

const function scan(b: buffer, checkCrc: boolean): { Chunk }
	const len = buffer.len(b)
	if len < 33 then
		error("png: file too small", 3)
	end
	for i = 1, 8 do
		if buffer.readu8(b, i - 1) ~= SIGNATURE[i] then
			error("png: bad signature", 3)
		end
	end
	const chunks: { Chunk } = {}
	local pos = 8
	while pos + 12 <= len do
		const size = be32(b, pos)
		const name = buffer.readstring(b, pos + 4, 4)
		const body = pos + 8
		if body + size + 4 > len then
			if checkCrc then
				error(`png: chunk {name} is truncated`, 3)
			end
			break
		end
		if checkCrc and crc32(b, pos + 4, size + 4) ~= be32(b, body + size) then
			error(`png: bad CRC in chunk {name}`, 3)
		end
		table.insert(chunks, { name = name, offset = body, size = size })
		if name == "IEND" then
			break
		end
		pos = body + size + 4
	end
	if #chunks == 0 or chunks[1].name ~= "IHDR" then
		error("png: missing IHDR", 3)
	end
	return chunks
end

const function readHeader(b: buffer, chunks: { Chunk }): Header
	const c = chunks[1]
	if c.size ~= 13 then
		error("png: bad IHDR", 3)
	end
	const o = c.offset
	const width, height = be32(b, o), be32(b, o + 4)
	const depth, ctype = buffer.readu8(b, o + 8), buffer.readu8(b, o + 9)
	const compression, filter, interlace = buffer.readu8(b, o + 10), buffer.readu8(b, o + 11), buffer.readu8(b, o + 12)
	if width == 0 or height == 0 or width > 2147483647 or height > 2147483647 then
		error(`png: bad image size {width}x{height}`, 3)
	end
	const channels = CHANNELS[ctype]
	if channels == nil then
		error("png: unsupported colour type " .. ctype, 3)
	end
	const validDepth = if ctype == 0
		then (depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16)
		elseif ctype == 3 then (depth == 1 or depth == 2 or depth == 4 or depth == 8)
		else (depth == 8 or depth == 16)
	if not validDepth then
		error(`png: invalid bit depth {depth} for colour type {ctype}`, 3)
	end
	if compression ~= 0 or filter ~= 0 then
		error("png: unknown compression / filter method", 3)
	end
	if interlace > 1 then
		error("png: unknown interlace method", 3)
	end
	return { width = width, height = height, depth = depth, ctype = ctype, channels = channels, interlace = interlace }
end

const function firstChunk(chunks: { Chunk }, name: string): Chunk?
	for _, c in chunks do
		if c.name == name then
			return c
		end
	end
	return nil
end

const function readPalette(b: buffer, chunks: { Chunk }, header: Header): Palette?
	const plte = firstChunk(chunks, "PLTE")
	if plte == nil then
		return nil
	end
	const count = math.min(plte.size // 3, 256)
	const trns = firstChunk(chunks, "tRNS")
	const palette: Palette = {}
	for i = 0, count - 1 do
		local alpha = 255
		if trns ~= nil and header.ctype == 3 and i < trns.size then
			alpha = buffer.readu8(b, trns.offset + i)
		end
		const o = plte.offset + i * 3
		table.insert(palette, { buffer.readu8(b, o), buffer.readu8(b, o + 1), buffer.readu8(b, o + 2), alpha })
	end
	return palette
end

const function latin1(b: buffer, from: number, to: number): string
	return buffer.readstring(b, from, math.max(0, to - from))
end

const function inflateSlice(b: buffer, from: number, to: number): buffer?
	const part = buffer.create(math.max(0, to - from))
	buffer.copy(part, 0, b, from, to - from)
	const ok, result = pcall(zlibDecompress, part)
	if ok then
		return result
	end
	return nil
end

const function bufferText(data: buffer): string
	return buffer.readstring(data, 0, buffer.len(data))
end

const function readInfo(b: buffer, chunks: { Chunk }, header: Header): Info
	const ctype = header.ctype
	const info: Info = {
		width = header.width,
		height = header.height,
		bitDepth = header.depth,
		colorType = ctype,
		colorTypeName = COLOR_NAMES[ctype] or "unknown",
		channels = header.channels,
		interlaced = header.interlace == 1,
		hasAlpha = ctype == 4 or ctype == 6,
		palette = readPalette(b, chunks, header),
		gamma = nil,
		srgbIntent = nil,
		chromaticities = nil,
		iccProfileName = nil,
		iccProfile = nil,
		physical = nil,
		background = nil,
		significantBits = nil,
		modified = nil,
		text = {},
		exif = nil,
		animation = nil,
	}

	local seenIdat = false
	local defaultIsFrame = false
	for _, c in chunks do
		const o, size, name = c.offset, c.size, c.name
		if name == "tRNS" then
			info.hasAlpha = true
		elseif name == "gAMA" and size >= 4 then
			info.gamma = be32(b, o) / 100000
		elseif name == "sRGB" and size >= 1 then
			info.srgbIntent = buffer.readu8(b, o)
		elseif name == "cHRM" and size >= 32 then
			info.chromaticities = {
				whiteX = be32(b, o) / 100000,
				whiteY = be32(b, o + 4) / 100000,
				redX = be32(b, o + 8) / 100000,
				redY = be32(b, o + 12) / 100000,
				greenX = be32(b, o + 16) / 100000,
				greenY = be32(b, o + 20) / 100000,
				blueX = be32(b, o + 24) / 100000,
				blueY = be32(b, o + 28) / 100000,
			}
		elseif name == "iCCP" then
			const nul = findNul(b, o, o + size)
			if nul ~= nil and nul + 2 <= o + size then
				info.iccProfileName = latin1(b, o, nul)
				info.iccProfile = inflateSlice(b, nul + 2, o + size)
			end
		elseif name == "pHYs" and size >= 9 then
			info.physical = {
				x = be32(b, o),
				y = be32(b, o + 4),
				unit = if buffer.readu8(b, o + 8) == 1 then "meter" else "unknown",
			}
		elseif name == "bKGD" then
			const depth = header.depth
			if ctype == 3 and size >= 1 then
				const palette = info.palette
				const entry = if palette then palette[buffer.readu8(b, o) + 1] else nil
				if entry ~= nil then
					info.background = { r = entry[1], g = entry[2], b = entry[3] }
				end
			elseif (ctype == 0 or ctype == 4) and size >= 2 then
				const v = scaleTo8(be16(b, o), depth)
				info.background = { r = v, g = v, b = v }
			elseif (ctype == 2 or ctype == 6) and size >= 6 then
				info.background = {
					r = scaleTo8(be16(b, o), depth),
					g = scaleTo8(be16(b, o + 2), depth),
					b = scaleTo8(be16(b, o + 4), depth),
				}
			end
		elseif name == "sBIT" then
			const bits: { number } = {}
			for i = 0, size - 1 do
				table.insert(bits, buffer.readu8(b, o + i))
			end
			info.significantBits = bits
		elseif name == "tIME" and size >= 7 then
			info.modified = {
				year = be16(b, o),
				month = buffer.readu8(b, o + 2),
				day = buffer.readu8(b, o + 3),
				hour = buffer.readu8(b, o + 4),
				minute = buffer.readu8(b, o + 5),
				second = buffer.readu8(b, o + 6),
			}
		elseif name == "eXIf" then
			const copy = buffer.create(size)
			buffer.copy(copy, 0, b, o, size)
			info.exif = copy
		elseif name == "tEXt" then
			const nul = findNul(b, o, o + size)
			if nul ~= nil then
				info.text[latin1(b, o, nul)] = latin1(b, nul + 1, o + size)
			end
		elseif name == "zTXt" then
			const nul = findNul(b, o, o + size)
			if nul ~= nil and nul + 2 <= o + size then
				const data = inflateSlice(b, nul + 2, o + size)
				if data ~= nil then
					info.text[latin1(b, o, nul)] = bufferText(data)
				end
			end
		elseif name == "iTXt" then
			const nul = findNul(b, o, o + size)
			if nul ~= nil and nul + 3 <= o + size then
				const compressed = buffer.readu8(b, nul + 1) == 1
				const langEnd = findNul(b, nul + 3, o + size)
				const transEnd = if langEnd ~= nil then findNul(b, langEnd + 1, o + size) else nil
				if transEnd ~= nil then
					if compressed then
						const data = inflateSlice(b, transEnd + 1, o + size)
						if data ~= nil then
							info.text[latin1(b, o, nul)] = bufferText(data)
						end
					else
						info.text[latin1(b, o, nul)] = latin1(b, transEnd + 1, o + size)
					end
				end
			end
		elseif name == "acTL" and size >= 8 then
			info.animation = { frames = be32(b, o), plays = be32(b, o + 4), defaultIsFrame = false }
		elseif name == "fcTL" then
			if not seenIdat then
				defaultIsFrame = true
			end
		elseif name == "IDAT" then
			seenIdat = true
		end
	end
	const animation = info.animation
	if animation ~= nil then
		animation.defaultIsFrame = defaultIsFrame
	end
	return info
end

-- Header + metadata only. Raises an error for files that are not PNG.
function png.info(data: string | buffer, options: { checkCrc: boolean? }?): Info
	const b = toBuffer(data)
	const chunks = scan(b, options ~= nil and options.checkCrc == true)
	return readInfo(b, chunks, readHeader(b, chunks))
end

--------------------------------------------------------------------------
-- Pixel decoding
--------------------------------------------------------------------------

type Ctx = {
	header: Header,
	palette: Palette?,
	keyR: number, -- tRNS colour key (raw sample values), -1 when there is none
	keyG: number,
	keyB: number,
	tolerant: boolean,
}

-- value (0 .. 2^depth - 1) -> output sample: u8 entries (narrow) or u16 entries (wide)
const lutCache: { [string]: buffer } = {}

const function scaleLut(depth: number, wide: boolean): buffer
	const key = `{depth}:{wide}`
	const cached = lutCache[key]
	if cached ~= nil then
		return cached
	end
	const count = bit32.lshift(1, depth)
	const maxv = count - 1
	const lut = buffer.create(count * (if wide then 2 else 1))
	for v = 0, maxv do
		if wide then
			const out = if depth == 16 then v elseif depth == 8 then v * 257 else v * 65535 // maxv
			buffer.writeu16(lut, v * 2, out)
		else
			const out = if depth == 8 then v elseif depth == 16 then (v * 255 + 32767) // 65535 else v * 255 // maxv
			buffer.writeu8(lut, v, out)
		end
	end
	lutCache[key] = lut
	return lut
end

const function passRowBytes(width: number, bitsPerPixel: number): number
	return (width * bitsPerPixel + 7) // 8
end

const function expectedRawSize(header: Header, width: number, height: number): number
	const bits = header.channels * header.depth
	if header.interlace == 0 then
		return (passRowBytes(width, bits) + 1) * height
	end
	local total = 0
	for _, p in ADAM7 do
		const pw = (width - p[1] + p[3] - 1) // p[3]
		const ph = (height - p[2] + p[4] - 1) // p[4]
		if pw > 0 and ph > 0 then
			total += (passRowBytes(pw, bits) + 1) * ph
		end
	end
	return total
end

-- Reverses the scanline filters of one pass. Returns the unfiltered rows (rowBytes * ph bytes).
const function unfilter(raw: buffer, offset: number, rowBytes: number, ph: number, bpp: number): buffer
	const pix = buffer.create(rowBytes * ph)
	for y = 0, ph - 1 do
		local src = offset + y * (rowBytes + 1)
		const filter = buffer.readu8(raw, src)
		src += 1
		const row = y * rowBytes
		const prev = row - rowBytes -- the row above (valid when y > 0)
		if filter == 0 then
			buffer.copy(pix, row, raw, src, rowBytes)
		elseif filter == 1 then
			for x = 0, math.min(bpp, rowBytes) - 1 do
				buffer.writeu8(pix, row + x, buffer.readu8(raw, src + x))
			end
			for x = bpp, rowBytes - 1 do
				buffer.writeu8(pix, row + x, (buffer.readu8(raw, src + x) + buffer.readu8(pix, row + x - bpp)) % 256)
			end
		elseif filter == 2 then
			if y == 0 then
				buffer.copy(pix, row, raw, src, rowBytes)
			else
				for x = 0, rowBytes - 1 do
					buffer.writeu8(pix, row + x, (buffer.readu8(raw, src + x) + buffer.readu8(pix, prev + x)) % 256)
				end
			end
		elseif filter == 3 then
			for x = 0, rowBytes - 1 do
				const a = if x >= bpp then buffer.readu8(pix, row + x - bpp) else 0
				const up = if y > 0 then buffer.readu8(pix, prev + x) else 0
				buffer.writeu8(pix, row + x, (buffer.readu8(raw, src + x) + (a + up) // 2) % 256)
			end
		elseif filter == 4 then
			for x = 0, rowBytes - 1 do
				const a = if x >= bpp then buffer.readu8(pix, row + x - bpp) else 0
				const up = if y > 0 then buffer.readu8(pix, prev + x) else 0
				const c = if x >= bpp and y > 0 then buffer.readu8(pix, prev + x - bpp) else 0
				const p = a + up - c
				const pa, pb, pc = math.abs(p - a), math.abs(p - up), math.abs(p - c)
				const pr = if pa <= pb and pa <= pc then a elseif pb <= pc then up else c
				buffer.writeu8(pix, row + x, (buffer.readu8(raw, src + x) + pr) % 256)
			end
		else
			error("png: bad filter type " .. filter, 0)
		end
	end
	return pix
end

-- Converts the unfiltered rows of one pass to RGBA (8 or 16 bit samples) and stores them in `out` (the whole image) at
-- (x0 + px * dx, y0 + py * dy).
const function convertPass(
	ctx: Ctx,
	pix: buffer,
	rowBytes: number,
	pw: number,
	ph: number,
	out: buffer,
	outWidth: number,
	x0: number,
	y0: number,
	dx: number,
	dy: number,
	wide: boolean
)
	const header = ctx.header
	const depth, ctype = header.depth, header.ctype
	const ps = if wide then 8 else 4
	const lut = scaleLut(depth, wide)
	const opaque = if wide then 65535 else 255
	const maxv = bit32.lshift(1, depth) - 1
	const keyR, keyG, keyB = ctx.keyR, ctx.keyG, ctx.keyB
	const palette = ctx.palette
	const palCount = if palette then #palette else 0

	const function put(o: number, r: number, g: number, bl: number, a: number)
		if wide then
			buffer.writeu16(out, o, r)
			buffer.writeu16(out, o + 2, g)
			buffer.writeu16(out, o + 4, bl)
			buffer.writeu16(out, o + 6, a)
		else
			buffer.writeu8(out, o, r)
			buffer.writeu8(out, o + 1, g)
			buffer.writeu8(out, o + 2, bl)
			buffer.writeu8(out, o + 3, a)
		end
	end

	const function sc(v: number): number
		if wide then
			return buffer.readu16(lut, v * 2)
		end
		return buffer.readu8(lut, v)
	end

	-- fast path: RGBA8 -> RGBA8 copies whole rows / pixels
	if ctype == 6 and depth == 8 and not wide then
		for py = 0, ph - 1 do
			const oy = y0 + py * dy
			if dx == 1 then
				buffer.copy(out, (oy * outWidth + x0) * 4, pix, py * rowBytes, pw * 4)
			else
				for px = 0, pw - 1 do
					buffer.writeu32(
						out,
						(oy * outWidth + x0 + px * dx) * 4,
						buffer.readu32(pix, py * rowBytes + px * 4)
					)
				end
			end
		end
		return
	end

	for py = 0, ph - 1 do
		const rowBase = py * rowBytes
		const oy = y0 + py * dy
		for px = 0, pw - 1 do
			const o = (oy * outWidth + x0 + px * dx) * ps
			if ctype == 3 then
				local idx: number
				if depth == 8 then
					idx = buffer.readu8(pix, rowBase + px)
				else
					const bit = px * depth
					idx = bit32.band(bit32.rshift(buffer.readu8(pix, rowBase + bit // 8), 8 - depth - bit % 8), maxv)
				end
				const entry = if palette ~= nil and idx < palCount then palette[idx + 1] else nil
				if entry ~= nil then
					if wide then
						put(o, entry[1] * 257, entry[2] * 257, entry[3] * 257, entry[4] * 257)
					else
						put(o, entry[1], entry[2], entry[3], entry[4])
					end
				else
					put(o, 0, 0, 0, opaque)
				end
			elseif ctype == 0 then
				local v: number
				if depth == 8 then
					v = buffer.readu8(pix, rowBase + px)
				elseif depth == 16 then
					v = be16(pix, rowBase + px * 2)
				else
					const bit = px * depth
					v = bit32.band(bit32.rshift(buffer.readu8(pix, rowBase + bit // 8), 8 - depth - bit % 8), maxv)
				end
				const g = sc(v)
				put(o, g, g, g, if v == keyR then 0 else opaque)
			elseif ctype == 4 then
				if depth == 8 then
					const g = sc(buffer.readu8(pix, rowBase + px * 2))
					put(o, g, g, g, sc(buffer.readu8(pix, rowBase + px * 2 + 1)))
				else
					const g = sc(be16(pix, rowBase + px * 4))
					put(o, g, g, g, sc(be16(pix, rowBase + px * 4 + 2)))
				end
			elseif ctype == 2 then
				local vr, vg, vb = 0, 0, 0
				if depth == 8 then
					const i = rowBase + px * 3
					vr = buffer.readu8(pix, i)
					vg = buffer.readu8(pix, i + 1)
					vb = buffer.readu8(pix, i + 2)
				else
					const i = rowBase + px * 6
					vr = be16(pix, i)
					vg = be16(pix, i + 2)
					vb = be16(pix, i + 4)
				end
				const keyed = vr == keyR and vg == keyG and vb == keyB
				put(o, sc(vr), sc(vg), sc(vb), if keyed then 0 else opaque)
			else -- 6: RGBA at 16 bit, or RGBA8 into a wide output
				if depth == 8 then
					const i = rowBase + px * 4
					put(
						o,
						sc(buffer.readu8(pix, i)),
						sc(buffer.readu8(pix, i + 1)),
						sc(buffer.readu8(pix, i + 2)),
						sc(buffer.readu8(pix, i + 3))
					)
				else
					const i = rowBase + px * 8
					put(o, sc(be16(pix, i)), sc(be16(pix, i + 2)), sc(be16(pix, i + 4)), sc(be16(pix, i + 6)))
				end
			end
		end
	end
end

-- Decompresses `compressed` (concatenated zlib data) and decodes a width x height image (all passes) into a new RGBA buffer.
const function decodePixels(ctx: Ctx, compressed: buffer, width: number, height: number, wide: boolean): buffer
	const header = ctx.header
	local raw: buffer
	const ok, result = pcall(zlibDecompress, compressed)
	if ok then
		raw = result
	elseif ctx.tolerant then
		raw = buffer.create(0)
	else
		error(`png: corrupt image data ({result})`, 0)
	end
	const expected = expectedRawSize(header, width, height)
	if buffer.len(raw) < expected then
		if not ctx.tolerant then
			error("png: truncated image data", 0)
		end
		const padded = buffer.create(expected) -- zero rows: filter 0, all samples 0
		buffer.copy(padded, 0, raw, 0, buffer.len(raw))
		raw = padded
	end

	const ps = if wide then 8 else 4
	const out = buffer.create(width * height * ps)
	const bits = header.channels * header.depth
	const bpp = math.max(1, bits // 8)

	if header.interlace == 0 then
		const rowBytes = passRowBytes(width, bits)
		const pix = unfilter(raw, 0, rowBytes, height, bpp)
		convertPass(ctx, pix, rowBytes, width, height, out, width, 0, 0, 1, 1, wide)
	else
		local offset = 0
		for _, p in ADAM7 do
			const x0, y0, dx, dy = p[1], p[2], p[3], p[4]
			const pw = (width - x0 + dx - 1) // dx
			const ph = (height - y0 + dy - 1) // dy
			if pw > 0 and ph > 0 then
				const rowBytes = passRowBytes(pw, bits)
				const pix = unfilter(raw, offset, rowBytes, ph, bpp)
				convertPass(ctx, pix, rowBytes, pw, ph, out, width, x0, y0, dx, dy, wide)
				offset += (rowBytes + 1) * ph
			end
		end
	end
	return out
end

-- Concatenates the data of the given chunks (skipping `skip` leading bytes of each: 4 for fdAT's sequence number).
const function gather(b: buffer, parts: { Chunk }, skip: number): buffer
	local total = 0
	for _, c in parts do
		total += math.max(0, c.size - skip)
	end
	const out = buffer.create(total)
	local at = 0
	for _, c in parts do
		const n = math.max(0, c.size - skip)
		buffer.copy(out, at, b, c.offset + skip, n)
		at += n
	end
	return out
end

const function makeCtx(b: buffer, chunks: { Chunk }, header: Header, info: Info, tolerant: boolean): Ctx
	const ctype = header.ctype
	if ctype == 3 and info.palette == nil then
		error("png: palette image without PLTE", 0)
	end
	const trns = firstChunk(chunks, "tRNS")
	local keyR: number, keyG: number, keyB: number = -1, -1, -1
	if trns ~= nil then
		if ctype == 0 and trns.size >= 2 then
			keyR = be16(b, trns.offset)
		elseif ctype == 2 and trns.size >= 6 then
			keyR = be16(b, trns.offset)
			keyG = be16(b, trns.offset + 2)
			keyB = be16(b, trns.offset + 4)
		end
	end
	return { header = header, palette = info.palette, keyR = keyR, keyG = keyG, keyB = keyB, tolerant = tolerant }
end

--------------------------------------------------------------------------
-- APNG
--------------------------------------------------------------------------

type FrameChunk = {
	width: number,
	height: number,
	x: number,
	y: number,
	delayNum: number,
	delayDen: number,
	dispose: number,
	blend: number,
	parts: { Chunk }, -- IDAT / fdAT chunks
	skip: number, -- bytes to skip in each part: 0 for IDAT, 4 for fdAT
	usesIdat: boolean,
}

const DISPOSE_NAMES: { [number]: string } = { [0] = "none", [1] = "background", [2] = "previous" }
const BLEND_NAMES: { [number]: string } = { [0] = "source", [1] = "over" }

const function collectFrames(b: buffer, chunks: { Chunk }): { FrameChunk }
	const frames: { FrameChunk } = {}
	local current: FrameChunk? = nil
	local seenIdat = false
	for _, c in chunks do
		if c.name == "fcTL" and c.size >= 26 then
			const o = c.offset
			const frame: FrameChunk = {
				width = be32(b, o + 4),
				height = be32(b, o + 8),
				x = be32(b, o + 12),
				y = be32(b, o + 16),
				delayNum = be16(b, o + 20),
				delayDen = be16(b, o + 22),
				dispose = buffer.readu8(b, o + 24),
				blend = buffer.readu8(b, o + 25),
				parts = {},
				skip = 0,
				usesIdat = not seenIdat,
			}
			current = frame
			table.insert(frames, frame)
		elseif c.name == "IDAT" then
			seenIdat = true
			if current ~= nil and current.usesIdat then
				table.insert(current.parts, c)
			end
		elseif c.name == "fdAT" and c.size >= 4 then
			if current ~= nil and not current.usesIdat then
				current.skip = 4
				table.insert(current.parts, c)
			end
		end
	end
	return frames
end

const function clearRect(canvas: buffer, canvasWidth: number, x: number, y: number, w: number, h: number)
	for row = y, y + h - 1 do
		buffer.fill(canvas, (row * canvasWidth + x) * 4, 0, w * 4)
	end
end

-- Draws an RGBA8 frame onto the canvas. over = alpha-composite (non-premultiplied), otherwise the pixels replace the canvas.
const function drawFrame(
	canvas: buffer,
	canvasWidth: number,
	frame: buffer,
	x: number,
	y: number,
	w: number,
	h: number,
	over: boolean
)
	for row = 0, h - 1 do
		const srcRow = row * w * 4
		const dstRow = ((y + row) * canvasWidth + x) * 4
		if not over then
			buffer.copy(canvas, dstRow, frame, srcRow, w * 4)
		else
			for col = 0, w - 1 do
				const s = srcRow + col * 4
				const d = dstRow + col * 4
				const sa = buffer.readu8(frame, s + 3)
				if sa == 255 then
					buffer.writeu32(canvas, d, buffer.readu32(frame, s))
				elseif sa > 0 then
					const da = buffer.readu8(canvas, d + 3)
					if da == 0 then
						buffer.writeu32(canvas, d, buffer.readu32(frame, s))
					else
						const sf = sa / 255
						const df = (da / 255) * (1 - sf)
						const oa = sf + df
						for k = 0, 2 do
							const v = (buffer.readu8(frame, s + k) * sf + buffer.readu8(canvas, d + k) * df) / oa
							buffer.writeu8(canvas, d + k, math.floor(v + 0.5))
						end
						buffer.writeu8(canvas, d + 3, math.floor(oa * 255 + 0.5))
					end
				end
			end
		end
	end
end

const function decodeFrames(b: buffer, chunks: { Chunk }, ctx: Ctx, header: Header): { Frame }
	const list = collectFrames(b, chunks)
	const width, height = header.width, header.height
	const canvas = buffer.create(width * height * 4)
	const frames: { Frame } = {}
	local previous: FrameChunk? = nil
	local saved: buffer? = nil -- the canvas before the previous frame was drawn (for dispose "previous")

	for i, f in list do
		if f.width == 0 or f.height == 0 or f.x + f.width > width or f.y + f.height > height then
			error(`png: animation frame {i} does not fit the image`, 0)
		end
		-- undo the previous frame as it asked
		if previous ~= nil then
			local dispose = previous.dispose
			if dispose == 2 and i == 2 then
				dispose = 1 -- "previous" on the first frame means "background"
			end
			if dispose == 1 then
				clearRect(canvas, width, previous.x, previous.y, previous.width, previous.height)
			elseif dispose == 2 and saved ~= nil then
				buffer.copy(canvas, 0, saved, 0, buffer.len(saved))
			end
		end
		if f.dispose == 2 then
			const copy = buffer.create(buffer.len(canvas))
			buffer.copy(copy, 0, canvas, 0, buffer.len(canvas))
			saved = copy
		end

		const pixels = decodePixels(ctx, gather(b, f.parts, f.skip), f.width, f.height, false)
		drawFrame(canvas, width, pixels, f.x, f.y, f.width, f.height, f.blend == 1)

		const snapshot = buffer.create(buffer.len(canvas))
		buffer.copy(snapshot, 0, canvas, 0, buffer.len(canvas))
		const den = if f.delayDen == 0 then 100 else f.delayDen
		table.insert(frames, {
			pixels = snapshot,
			delay = f.delayNum / den,
			x = f.x,
			y = f.y,
			width = f.width,
			height = f.height,
			dispose = DISPOSE_NAMES[f.dispose] or "none",
			blend = BLEND_NAMES[f.blend] or "source",
		})
		previous = f
	end
	return frames
end

--------------------------------------------------------------------------
-- Public decode
--------------------------------------------------------------------------

function png.decodeEx(data: string | buffer, options: DecodeOptions?): Image
	const o: DecodeOptions = options or {}
	const b = toBuffer(data)
	const chunks = scan(b, o.checkCrc == true)
	const header = readHeader(b, chunks)
	const info = readInfo(b, chunks, header)

	const maxPixels = o.maxPixels or DEFAULT_MAX_PIXELS
	if header.width * header.height > maxPixels then
		error(`png: image is too large ({header.width}x{header.height}, limit {maxPixels} pixels)`, 2)
	end
	const output = o.output or "rgba8"
	if output ~= "rgba8" and output ~= "rgba16" then
		error(`png: unknown output "{output}" (use "rgba8" or "rgba16")`, 2)
	end

	const ctx = makeCtx(b, chunks, header, info, o.tolerant == true)

	const idat: { Chunk } = {}
	for _, c in chunks do
		if c.name == "IDAT" then
			table.insert(idat, c)
		end
	end
	if #idat == 0 then
		error("png: no image data", 2)
	end

	const ok, pixels = pcall(decodePixels, ctx, gather(b, idat, 0), header.width, header.height, output == "rgba16")
	if not ok then
		error(pixels, 2)
	end

	const image: Image = {
		width = header.width,
		height = header.height,
		pixels = pixels,
		format = output,
		info = info,
		frames = nil,
	}

	if o.frames == true and info.animation ~= nil then
		const framesOk, frames = pcall(decodeFrames, b, chunks, ctx, header)
		if not framesOk then
			error(frames, 2)
		end
		image.frames = frames
	end
	return image
end

const function writeBE32(b: buffer, o: number, v: number)
	buffer.writeu8(b, o, bit32.band(bit32.rshift(v, 24), 255))
	buffer.writeu8(b, o + 1, bit32.band(bit32.rshift(v, 16), 255))
	buffer.writeu8(b, o + 2, bit32.band(bit32.rshift(v, 8), 255))
	buffer.writeu8(b, o + 3, bit32.band(v, 255))
end

-- Writes one chunk (length, type, data already in place at at + 8, CRC) and returns the offset after it.
const function sealChunk(out: buffer, at: number, kind: string, dataLength: number): number
	writeBE32(out, at, dataLength)
	buffer.writestring(out, at + 4, kind)
	writeBE32(out, at + 8 + dataLength, crc32(out, at + 4, 4 + dataLength))
	return at + 12 + dataLength
end

--[[
	Encoder: RGBA8 (not premultiplied, top row first) -> the bytes of a PNG file (colour type 6, 8 bits, no filter, no interlacing). Uses zune.serde.zlib; level = zlib's (default: its own).
	const file = png.encode(width, height, rgba, level?)      -- then zune.fs.writeFileSync(path, file)
	No filter keeps it fast on big pictures (a 4K screenshot is one buffer copy per row); the files are somewhat bigger than from an encoder that tries filters.
]]
function png.encode(width: number, height: number, rgba: buffer, level: number?): buffer
	if width < 1 or height < 1 or width ~= math.floor(width) or height ~= math.floor(height) then
		error("png.encode: width and height must be whole numbers above 0", 2)
	end
	const rowBytes = width * 4
	if buffer.len(rgba) < rowBytes * height then
		error(
			`png.encode: the pixel buffer holds {buffer.len(rgba)} bytes, {rowBytes * height} are needed for {width} x {height}`,
			2
		)
	end
	const zlib = zune.serde and zune.serde.zlib
	if not zlib then
		error("png.encode: zune.serde.zlib is unavailable", 2)
	end
	const raw = buffer.create(height * (rowBytes + 1)) -- every row: a filter byte (0 = none) + the pixels
	for y = 0, height - 1 do
		buffer.copy(raw, y * (rowBytes + 1) + 1, rgba, y * rowBytes, rowBytes)
	end
	const packed = (zlib.compress :: (buffer, { level: number? }?) -> buffer)(
		raw,
		if level ~= nil then { level = level } else nil
	)
	const n = buffer.len(packed)
	const out = buffer.create(8 + (12 + 13) + (12 + n) + 12)
	for i, byte in { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A } do
		buffer.writeu8(out, i - 1, byte)
	end
	writeBE32(out, 16, width)
	writeBE32(out, 20, height)
	buffer.writeu8(out, 24, 8) -- bit depth
	buffer.writeu8(out, 25, 6) -- colour type: RGBA
	-- compression, filter and interlace methods: 0 (the buffer starts zeroed)
	local at = sealChunk(out, 8, "IHDR", 13)
	buffer.copy(out, at + 8, packed, 0, n)
	at = sealChunk(out, at, "IDAT", n)
	sealChunk(out, at, "IEND", 0)
	return out
end

-- Compatible with the previous API: RGBA8 pixels only.
function png.decode(data: string | buffer): (number?, number?, buffer?)
	const image = png.decodeEx(data)
	return image.width, image.height, image.pixels
end

return png
