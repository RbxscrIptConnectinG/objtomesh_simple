--!strict
--[[
	bob.luau - the BOB image format: layers, 0..64 bits per pixel, optional compression. Decoder and encoder.
	The file layout is documented in BOB.md (next to this file, in this folder).

	Decode:
		const w, h, rgba = bob.decode(fileContents, options?)      -- the layers flattened into one RGBA8 image (what renderer:loadImage wants)
		const doc = bob.decodeLayers(fileContents, options?)       -- every layer on its own, see Document
		const info = bob.info(fileContents)                        -- header only: { version, width, height, srgb, codec, rawSize, storedSize }
		bob.isBOB(fileContents)
	fileContents is a string or a buffer. Output is RGBA8, non-premultiplied, top row first. options = { maxPixels = 16384 * 16384 }.
	Document = { width, height, srgb, metadata = { [key] = value }, codec, layers = { Layer } }, bottom layer first.
	Layer    = { name, x, y, width, height, opacity (0..1), blend, visible, rgba (RGBA8 buffer), depth, mode }
	  `depth` / `mode` say how the layer was stored (bits per pixel; "black" | "gray" | "grayAlpha" | "rgb" | "rgba" | "indexed").
	  16-bit samples are reduced to 8 bits when decoded. `blend` is "normal" | "multiply" | "screen" | "add" | "overlay".

	Encode:
		const file = bob.fromRGBA(width, height, rgba, options?)   -- one layer, RGBA8 buffer in, file (buffer) out
		const file = bob.encode({ width = 64, height = 64, srgb = true, metadata = { author = "me" },
			layers = { { name = "background", rgba = bg }, { name = "text", rgba = txt, x = 8, y = 8, width = 32, height = 16, opacity = 0.8, blend = "multiply" } } }, options?)
	Layer fields besides `rgba` are optional (x / y = 0, width / height = the document's, opacity = 1, blend = "normal", visible = true).
	Layer names are unique in the file: when several layers share a name the one with the most data (stored pixel bytes) keeps it and the
	others become name1, name2, ... (numbers already taken by another layer are skipped).
	By default every layer is stored the smallest lossless way: solid black (no data), 1 / 2 / 4 / 8 bit gray, a palette of up to 256 colours,
	gray + alpha, RGB or RGBA. `depth = n` on a layer forces one (and may lose information): 0 = solid black, 1 / 2 / 4 / 8 = gray (alpha dropped),
	16 = gray + alpha, 24 = RGB (alpha dropped), 32 = RGBA. The encoder writes up to 32 bits per pixel (the decoder reads up to 64).
	options = {
		effort = "max",          -- "max" (default): smallest file, slow. Per layer it also tries the second-best layout and five row-filter
		                         --   strategies and keeps what compresses best; the body goes through zstd (level 22), brotli (11) and zlib (9)
		                         --   and the smallest wins. "fast": one layout, adaptive filters, zlib.
		codec = "best",          -- "best" (default for effort "max") | "raw" | "zlib" | "zstd" | "brotli" | "lz4" | "ac" | "smallest" | a codec
		                         --   added with registerCodec (stored raw when compressing would not make the file smaller).
		                         --   "ac" = arithmetic coding with context mixing (ac.luau): usually 25-60% smaller than xz / zstd / brotli
		                         --   class codecs on pixel data, but very slow to write AND to read (minutes per megabyte), so "best" never picks it.
		                         --   "smallest" = "best" plus "ac".
		level = nil,             -- compression level for the codec (default: the strongest the codec supports)
		filter = true,           -- row filters like PNG's: true = as chosen by `effort`, "fast" = none / sub / up, false = none
		cleanTransparent = true, -- zero the colour of fully transparent pixels (invisible, but it compresses much better)
	}

	Codecs: the byte at offset 7 of the file says how the body is compressed: 0 raw, 1 zlib, 2 zstd, 3 lz4, 4 ac, 5 brotli (bob.info(file).codec
	gives the name). bob.registerCodec(id, name, compress, decompress) adds one (ids 6..255 are free; this file ships the ones Zune has built in
	plus "ac", which is written in Luau, see ac.luau).
		compress(raw: buffer, level: number?, hints: Hints?) -> buffer, decompress(stored: buffer, rawSize: number) -> buffer
	`hints` is { bob = { metadata = boolean } } for a BOB body (only "ac" uses it: it reads the layer structure itself); ac.Hints in ac.luau.

	Errors are thrown with a message that names the problem (use pcall when importing user files).
]]

const ac = require("@self/ac")

const MAGIC = "\0\0BOB"
const VERSION = 1
const HEADER_SIZE = 24
const DEFAULT_MAX_PIXELS = 16384 * 16384
const MAX_BODY_BYTES = 2 ^ 30

const FLAG_SRGB = 1
const FLAG_METADATA = 2
const LAYER_VISIBLE = 1

const MODE_GRAY = 0
const MODE_GRAY_ALPHA = 1
const MODE_RGB = 2
const MODE_RGBA = 3
const MODE_INDEXED = 4

const MODE_NAMES: { [number]: string } = { [0] = "gray", [1] = "grayAlpha", [2] = "rgb", [3] = "rgba", [4] = "indexed" }
const BLEND_NAMES: { [number]: string } = { [0] = "normal", [1] = "multiply", [2] = "screen", [3] = "add", [4] = "overlay" }
const BLEND_IDS: { [string]: number } = {}
for id, name in BLEND_NAMES do
	BLEND_IDS[name] = id
end

export type Layer = {
	name: string,
	x: number,
	y: number,
	width: number,
	height: number,
	opacity: number,
	blend: string,
	visible: boolean,
	rgba: buffer,
	depth: number,
	mode: string,
}

export type Document = {
	width: number,
	height: number,
	srgb: boolean,
	metadata: { [string]: string },
	codec: string,
	layers: { Layer },
}

export type LayerInput = {
	rgba: buffer,
	name: string?,
	x: number?,
	y: number?,
	width: number?,
	height: number?,
	opacity: number?,
	blend: string?,
	visible: boolean?,
	depth: number?,
}

export type DocumentInput = {
	width: number,
	height: number,
	layers: { LayerInput },
	srgb: boolean?,
	metadata: { [string]: string }?,
}

export type Codec = {
	id: number,
	name: string,
	compress: (raw: buffer, level: number?, hints: ac.Hints?) -> buffer,
	decompress: (stored: buffer, rawSize: number) -> buffer,
}

type Header = {
	version: number,
	flags: number,
	codec: number,
	width: number,
	height: number,
	rawSize: number,
	storedSize: number,
}

type Reader = { b: buffer, pos: number, len: number }

const bob = {}

const function fail(message: string): never
	error("bob: " .. message, 0)
end

const function toBuffer(data: string | buffer): buffer
	if type(data) == "string" then
		return buffer.fromstring(data)
	end
	return data
end

-- ---------------------------------------------------------------------------------------------------------------------
-- codecs
-- ---------------------------------------------------------------------------------------------------------------------

const codecsById: { [number]: Codec } = {}
const codecIds: { [string]: number } = {}

function bob.registerCodec(
	id: number,
	name: string,
	compress: (raw: buffer, level: number?, hints: ac.Hints?) -> buffer,
	decompress: (stored: buffer, rawSize: number) -> buffer
)
	if id ~= math.floor(id) or id < 0 or id > 255 then
		fail("codec id must be an integer from 0 to 255")
	end
	codecsById[id] = { id = id, name = name, compress = compress, decompress = decompress }
	codecIds[name] = id
end

const function serdeLib(name: string): any
	const lib = (zune.serde :: any)[name]
	if not lib then
		fail(`zune.serde.{name} is not available`)
	end
	return lib
end

const function levelOptions(level: number?): { level: number? }?
	if level == nil then
		return nil
	end
	return { level = level }
end

bob.registerCodec(0, "raw", function(raw: buffer, _level: number?): buffer
	return raw
end, function(stored: buffer, _rawSize: number): buffer
	return stored
end)

bob.registerCodec(1, "zlib", function(raw: buffer, level: number?): buffer
	return (serdeLib("zlib").compress :: (buffer, { level: number? }?) -> buffer)(raw, levelOptions(level))
end, function(stored: buffer, _rawSize: number): buffer
	return (serdeLib("zlib").decompress :: (buffer) -> buffer)(stored)
end)

bob.registerCodec(2, "zstd", function(raw: buffer, level: number?): buffer
	return (serdeLib("zstd").compress :: (buffer, { level: number? }?) -> buffer)(raw, levelOptions(level))
end, function(stored: buffer, _rawSize: number): buffer
	return (serdeLib("zstd").decompress :: (buffer) -> buffer)(stored)
end)

bob.registerCodec(5, "brotli", function(raw: buffer, level: number?): buffer
	return (serdeLib("brotli").compress :: (buffer, { level: number? }?) -> buffer)(raw, levelOptions(level))
end, function(stored: buffer, _rawSize: number): buffer
	return (serdeLib("brotli").decompress :: (buffer) -> buffer)(stored)
end)

bob.registerCodec(3, "lz4", function(raw: buffer, _level: number?): buffer
	return (serdeLib("lz4").compress :: (buffer) -> buffer)(raw)
end, function(stored: buffer, rawSize: number): buffer
	return (serdeLib("lz4").decompress :: (buffer, number) -> buffer)(stored, rawSize)
end)

bob.registerCodec(4, "ac", function(raw: buffer, _level: number?, hints: ac.Hints?): buffer
	return ac.compress(raw, hints)
end, function(stored: buffer, rawSize: number): buffer
	return ac.decompress(stored, rawSize)
end)

-- ---------------------------------------------------------------------------------------------------------------------
-- header
-- ---------------------------------------------------------------------------------------------------------------------

function bob.isBOB(data: string | buffer): boolean
	const b = toBuffer(data)
	return buffer.len(b) >= 6 and buffer.readstring(b, 0, 5) == MAGIC
end

const function readHeader(b: buffer, maxPixels: number): Header
	if not bob.isBOB(b) then
		fail("not a BOB file (bad signature)")
	end
	if buffer.len(b) < HEADER_SIZE then
		fail("file is truncated (incomplete header)")
	end
	const version = buffer.readu8(b, 5)
	if version ~= VERSION then
		fail(`unsupported version {version} (this reader knows version {VERSION})`)
	end
	const header: Header = {
		version = version,
		flags = buffer.readu8(b, 6),
		codec = buffer.readu8(b, 7),
		width = buffer.readu32(b, 8),
		height = buffer.readu32(b, 12),
		rawSize = buffer.readu32(b, 16),
		storedSize = buffer.readu32(b, 20),
	}
	if header.width < 1 or header.height < 1 or header.width * header.height > maxPixels then
		fail(`bad image size {header.width}x{header.height}`)
	end
	if header.rawSize > MAX_BODY_BYTES then
		fail("the file claims an unreasonably large body")
	end
	if HEADER_SIZE + header.storedSize > buffer.len(b) then
		fail("file is truncated (the stored data is shorter than the header says)")
	end
	return header
end

const function codecName(id: number): string
	const codec = codecsById[id]
	if codec then
		return codec.name
	end
	return `#{id}`
end

function bob.info(data: string | buffer): { [string]: any }
	const b = toBuffer(data)
	const header = readHeader(b, math.huge)
	return {
		version = header.version,
		width = header.width,
		height = header.height,
		srgb = bit32.band(header.flags, FLAG_SRGB) ~= 0,
		codec = codecName(header.codec),
		rawSize = header.rawSize,
		storedSize = header.storedSize,
	}
end

-- ---------------------------------------------------------------------------------------------------------------------
-- decoding
-- ---------------------------------------------------------------------------------------------------------------------

const function take(r: Reader, n: number): number
	if n < 0 or r.pos + n > r.len then
		fail("file is truncated or damaged")
	end
	const p = r.pos
	r.pos = p + n
	return p
end

const function readU8(r: Reader): number
	return buffer.readu8(r.b, take(r, 1))
end

const function readU16(r: Reader): number
	return buffer.readu16(r.b, take(r, 2))
end

const function readU32(r: Reader): number
	return buffer.readu32(r.b, take(r, 4))
end

const function readI32(r: Reader): number
	return buffer.readi32(r.b, take(r, 4))
end

const function readString(r: Reader, n: number): string
	return buffer.readstring(r.b, take(r, n), n)
end

const function validDepth(mode: number, depth: number): boolean
	if mode == MODE_GRAY then
		return depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16
	elseif mode == MODE_GRAY_ALPHA then
		return depth == 16 or depth == 32
	elseif mode == MODE_RGB then
		return depth == 24 or depth == 48
	elseif mode == MODE_RGBA then
		return depth == 32 or depth == 64
	elseif mode == MODE_INDEXED then
		return depth == 1 or depth == 2 or depth == 4 or depth == 8
	end
	return false
end

const function paeth(a: number, b: number, c: number): number
	const p = a + b - c
	const pa = math.abs(p - a)
	const pb = math.abs(p - b)
	const pc = math.abs(p - c)
	if pa <= pb and pa <= pc then
		return a
	elseif pb <= pc then
		return b
	end
	return c
end

-- Undo a row filter in place: `cur` is the filtered row, `prev` the already reconstructed row above it (zeros for the first row).
const function unfilterRow(filter: number, cur: buffer, prev: buffer, rowBytes: number, step: number)
	if filter == 0 then
		return
	elseif filter == 1 then
		for i = step, rowBytes - 1 do
			buffer.writeu8(cur, i, (buffer.readu8(cur, i) + buffer.readu8(cur, i - step)) % 256)
		end
	elseif filter == 2 then
		for i = 0, rowBytes - 1 do
			buffer.writeu8(cur, i, (buffer.readu8(cur, i) + buffer.readu8(prev, i)) % 256)
		end
	elseif filter == 3 then
		for i = 0, rowBytes - 1 do
			const a = if i >= step then buffer.readu8(cur, i - step) else 0
			buffer.writeu8(cur, i, (buffer.readu8(cur, i) + (a + buffer.readu8(prev, i)) // 2) % 256)
		end
	elseif filter == 4 then
		for i = 0, rowBytes - 1 do
			const a = if i >= step then buffer.readu8(cur, i - step) else 0
			const c = if i >= step then buffer.readu8(prev, i - step) else 0
			buffer.writeu8(cur, i, (buffer.readu8(cur, i) + paeth(a, buffer.readu8(prev, i), c)) % 256)
		end
	else
		fail(`unknown row filter {filter}`)
	end
end

-- 16-bit sample (0..65535) -> 8-bit, rounded
const function to8(v: number): number
	return (v * 255 + 32767) // 65535
end

-- sample `x` of a row packed with `depth` (1, 2, 4 or 8) bits per sample, most significant bits first
const function packedSample(row: buffer, x: number, depth: number): number
	if depth == 8 then
		return buffer.readu8(row, x)
	end
	const bitPos = x * depth
	return bit32.band(bit32.rshift(buffer.readu8(row, bitPos // 8), 8 - depth - bitPos % 8), bit32.lshift(1, depth) - 1)
end

-- One unfiltered row of any layout -> RGBA8 pixels written at `o` in `out`.
const function rowToRgba(mode: number, depth: number, row: buffer, w: number, out: buffer, o: number, palette: buffer?, paletteCount: number)
	if mode == MODE_RGBA then
		if depth == 32 then
			buffer.copy(out, o, row, 0, w * 4)
		else
			for x = 0, w - 1 do
				const s = x * 8
				buffer.writeu8(out, o + x * 4, to8(buffer.readu16(row, s)))
				buffer.writeu8(out, o + x * 4 + 1, to8(buffer.readu16(row, s + 2)))
				buffer.writeu8(out, o + x * 4 + 2, to8(buffer.readu16(row, s + 4)))
				buffer.writeu8(out, o + x * 4 + 3, to8(buffer.readu16(row, s + 6)))
			end
		end
	elseif mode == MODE_RGB then
		if depth == 24 then
			for x = 0, w - 1 do
				const s = x * 3
				buffer.writeu8(out, o + x * 4, buffer.readu8(row, s))
				buffer.writeu8(out, o + x * 4 + 1, buffer.readu8(row, s + 1))
				buffer.writeu8(out, o + x * 4 + 2, buffer.readu8(row, s + 2))
				buffer.writeu8(out, o + x * 4 + 3, 255)
			end
		else
			for x = 0, w - 1 do
				const s = x * 6
				buffer.writeu8(out, o + x * 4, to8(buffer.readu16(row, s)))
				buffer.writeu8(out, o + x * 4 + 1, to8(buffer.readu16(row, s + 2)))
				buffer.writeu8(out, o + x * 4 + 2, to8(buffer.readu16(row, s + 4)))
				buffer.writeu8(out, o + x * 4 + 3, 255)
			end
		end
	elseif mode == MODE_GRAY_ALPHA then
		for x = 0, w - 1 do
			local g, a
			if depth == 16 then
				g = buffer.readu8(row, x * 2)
				a = buffer.readu8(row, x * 2 + 1)
			else
				g = to8(buffer.readu16(row, x * 4))
				a = to8(buffer.readu16(row, x * 4 + 2))
			end
			buffer.writeu8(out, o + x * 4, g)
			buffer.writeu8(out, o + x * 4 + 1, g)
			buffer.writeu8(out, o + x * 4 + 2, g)
			buffer.writeu8(out, o + x * 4 + 3, a)
		end
	elseif mode == MODE_GRAY then
		if depth == 16 then
			for x = 0, w - 1 do
				const g = to8(buffer.readu16(row, x * 2))
				buffer.writeu8(out, o + x * 4, g)
				buffer.writeu8(out, o + x * 4 + 1, g)
				buffer.writeu8(out, o + x * 4 + 2, g)
				buffer.writeu8(out, o + x * 4 + 3, 255)
			end
		else
			const scale = 255 // (bit32.lshift(1, depth) - 1) -- 1 bit: 255, 2 bits: 85, 4 bits: 17, 8 bits: 1
			for x = 0, w - 1 do
				const g = packedSample(row, x, depth) * scale
				buffer.writeu8(out, o + x * 4, g)
				buffer.writeu8(out, o + x * 4 + 1, g)
				buffer.writeu8(out, o + x * 4 + 2, g)
				buffer.writeu8(out, o + x * 4 + 3, 255)
			end
		end
	else -- indexed
		const pal = palette :: buffer
		for x = 0, w - 1 do
			const index = packedSample(row, x, depth)
			if index < paletteCount then
				buffer.writeu32(out, o + x * 4, buffer.readu32(pal, index * 4))
			else
				buffer.writeu32(out, o + x * 4, 0) -- index outside the palette: transparent
			end
		end
	end
end

const function readLayer(r: Reader, maxPixels: number): Layer
	const nameLength = readU8(r)
	const name = readString(r, nameLength)
	const x = readI32(r)
	const y = readI32(r)
	const w = readU32(r)
	const h = readU32(r)
	const opacity = readU8(r) / 255
	const blendId = readU8(r)
	const layerFlags = readU8(r)
	const mode = readU8(r)
	const depth = readU8(r)
	if w < 1 or h < 1 or w * h > maxPixels then
		fail(`layer "{name}" has a bad size {w}x{h}`)
	end
	const blend = BLEND_NAMES[blendId]
	if not blend then
		fail(`layer "{name}" uses an unknown blend mode {blendId}`)
	end
	const rgba = buffer.create(w * h * 4)
	local modeName = "black"

	if depth == 0 then
		-- solid black, no data stored
		for i = 0, w * h - 1 do
			buffer.writeu32(rgba, i * 4, 0xFF000000)
		end
	else
		if not validDepth(mode, depth) then
			fail(`layer "{name}": {depth} bits per pixel is not valid for mode {mode}`)
		end
		modeName = MODE_NAMES[mode] :: string
		local palette: buffer? = nil
		local paletteCount = 0
		if mode == MODE_INDEXED then
			paletteCount = readU16(r)
			if paletteCount < 1 or paletteCount > 256 then
				fail(`layer "{name}": bad palette size {paletteCount}`)
			end
			const pal = buffer.create(paletteCount * 4)
			buffer.copy(pal, 0, r.b, take(r, paletteCount * 4), paletteCount * 4)
			palette = pal
		end

		const rowBytes = (w * depth + 7) // 8
		const step = math.max(1, depth // 8) -- bytes per pixel for the row filters
		local dataPos = take(r, h * (rowBytes + 1))
		local cur = buffer.create(rowBytes)
		local prev = buffer.create(rowBytes)
		for row = 0, h - 1 do
			const filter = buffer.readu8(r.b, dataPos)
			if filter > 4 then
				fail(`layer "{name}": unknown row filter {filter}`)
			end
			buffer.copy(cur, 0, r.b, dataPos + 1, rowBytes)
			dataPos += rowBytes + 1
			unfilterRow(filter, cur, prev, rowBytes, step)
			rowToRgba(mode, depth, cur, w, rgba, row * w * 4, palette, paletteCount)
			const done = cur
			cur = prev
			prev = done
		end
	end

	return {
		name = name,
		x = x,
		y = y,
		width = w,
		height = h,
		opacity = opacity,
		blend = blend,
		visible = bit32.band(layerFlags, LAYER_VISIBLE) ~= 0,
		rgba = rgba,
		depth = depth,
		mode = modeName,
	}
end

const function openBody(b: buffer, header: Header): Reader
	if header.codec == 0 then
		if header.storedSize ~= header.rawSize then
			fail("damaged header: a raw body must have equal stored and raw sizes")
		end
		return { b = b, pos = HEADER_SIZE, len = HEADER_SIZE + header.storedSize }
	end
	const codec = codecsById[header.codec]
	if not codec then
		fail(`unknown codec {header.codec} (add it with bob.registerCodec({header.codec}, name, compress, decompress))`)
	end
	const stored = buffer.create(header.storedSize)
	buffer.copy(stored, 0, b, HEADER_SIZE, header.storedSize)
	const body = codec.decompress(stored, header.rawSize)
	if buffer.len(body) ~= header.rawSize then
		fail("the decompressed size does not match the header")
	end
	return { b = body, pos = 0, len = header.rawSize }
end

function bob.decodeLayers(data: string | buffer, options: { [string]: any }?): Document
	const maxPixels: number = if options and type(options.maxPixels) == "number" then options.maxPixels else DEFAULT_MAX_PIXELS
	const b = toBuffer(data)
	const header = readHeader(b, maxPixels)
	const r = openBody(b, header)

	const layerCount = readU16(r)
	if layerCount < 1 then
		fail("the file has no layers")
	end
	const metadata: { [string]: string } = {}
	if bit32.band(header.flags, FLAG_METADATA) ~= 0 then
		for _ = 1, readU16(r) do
			const key = readString(r, readU8(r))
			metadata[key] = readString(r, readU16(r))
		end
	end
	const layers: { Layer } = {}
	for i = 1, layerCount do
		layers[i] = readLayer(r, maxPixels)
	end
	return {
		width = header.width,
		height = header.height,
		srgb = bit32.band(header.flags, FLAG_SRGB) ~= 0,
		metadata = metadata,
		codec = codecName(header.codec),
		layers = layers,
	}
end

-- ---------------------------------------------------------------------------------------------------------------------
-- flattening
-- ---------------------------------------------------------------------------------------------------------------------

-- cb = backdrop colour, cs = source colour (both 0..1)
const function blendChannel(blend: number, cb: number, cs: number): number
	if blend == 1 then -- multiply
		return cb * cs
	elseif blend == 2 then -- screen
		return cb + cs - cb * cs
	elseif blend == 3 then -- add
		return math.min(1, cb + cs)
	elseif blend == 4 then -- overlay
		if cb <= 0.5 then
			return 2 * cb * cs
		end
		return 1 - 2 * (1 - cb) * (1 - cs)
	end
	return cs
end

-- Draw `layer` onto `dst` (RGBA8 canvas of W x H, non-premultiplied) with the W3C "source over" rule and the layer's blend mode.
const function composite(dst: buffer, W: number, H: number, layer: Layer)
	const lw, src = layer.width, layer.rgba
	const blend = BLEND_IDS[layer.blend] or 0
	const opacity = layer.opacity
	const x0 = math.max(0, -layer.x)
	const x1 = math.min(lw, W - layer.x) -- exclusive
	const y0 = math.max(0, -layer.y)
	const y1 = math.min(layer.height, H - layer.y)
	for ly = y0, y1 - 1 do
		local so = (ly * lw + x0) * 4
		local d = ((ly + layer.y) * W + x0 + layer.x) * 4
		for _ = x0, x1 - 1 do
			const sa8 = buffer.readu8(src, so + 3)
			if sa8 > 0 then
				const sa = sa8 / 255 * opacity
				if sa > 0 then
					const da8 = buffer.readu8(dst, d + 3)
					if blend == 0 and sa >= 1 then
						buffer.writeu32(dst, d, buffer.readu32(src, so))
					elseif blend == 0 and da8 == 0 then
						const alpha = math.floor(sa * 255 + 0.5)
						buffer.writeu32(dst, d, bit32.bor(bit32.band(buffer.readu32(src, so), 0x00FFFFFF), bit32.lshift(alpha, 24)))
					else
						const da = da8 / 255
						const ra = sa + da * (1 - sa)
						for c = 0, 2 do
							const cs = buffer.readu8(src, so + c) / 255
							const cb = buffer.readu8(dst, d + c) / 255
							const mixed = if blend == 0 then cs else (1 - da) * cs + da * blendChannel(blend, cb, cs)
							const rc = (sa * mixed + (1 - sa) * da * cb) / ra
							buffer.writeu8(dst, d + c, math.min(255, math.floor(rc * 255 + 0.5)))
						end
						buffer.writeu8(dst, d + 3, math.min(255, math.floor(ra * 255 + 0.5)))
					end
				end
			end
			so += 4
			d += 4
		end
	end
end

-- All visible layers drawn bottom to top onto a transparent W x H canvas.
const function flatten(doc: Document): buffer
	const W, H = doc.width, doc.height
	const visible: { Layer } = {}
	for _, layer in doc.layers do
		if layer.visible then
			table.insert(visible, layer)
		end
	end
	if #visible == 1 then
		const only = visible[1]
		if only.x == 0 and only.y == 0 and only.width == W and only.height == H and only.opacity >= 1 and only.blend == "normal" then
			return only.rgba -- nothing to blend
		end
	end
	const canvas = buffer.create(W * H * 4)
	for _, layer in visible do
		composite(canvas, W, H, layer)
	end
	return canvas
end

function bob.decode(data: string | buffer, options: { [string]: any }?): (number?, number?, buffer?)
	const doc = bob.decodeLayers(data, options)
	return doc.width, doc.height, flatten(doc)
end

-- ---------------------------------------------------------------------------------------------------------------------
-- encoding
-- ---------------------------------------------------------------------------------------------------------------------

type Plan = { mode: number, depth: number, palette: { number }?, index: { [number]: number }? }

type Analysis = {
	black: boolean, -- every pixel is opaque black
	opaque: boolean,
	gray: boolean, -- r == g == b everywhere
	levels: number, -- gray only: 1, 2, 4 or 8 = the fewest bits that keep every value exactly
	colors: number, -- distinct RGBA colours, counted up to 257
	palette: { number }, -- the colours (as little-endian u32 = r | g << 8 | b << 16 | a << 24) in order of first use; only valid when colors <= 256
	index: { [number]: number },
}

const function analyze(rgba: buffer, count: number): Analysis
	local opaque = true
	local gray = true
	local black = true
	local on1, on2, on4 = true, true, true -- all gray values are multiples of 255 / 85 / 17
	const palette: { number } = {}
	const index: { [number]: number } = {}
	local colors = 0
	local last = -1
	for i = 0, count - 1 do
		const c = buffer.readu32(rgba, i * 4)
		if c == last then
			continue -- the same colour as the pixel before: nothing new to learn (layers are mostly runs of one colour)
		end
		last = c
		const r = bit32.band(c, 255)
		const g = bit32.band(bit32.rshift(c, 8), 255)
		const b = bit32.band(bit32.rshift(c, 16), 255)
		const a = bit32.rshift(c, 24)
		if a ~= 255 then
			opaque = false
		end
		if r ~= g or g ~= b then
			gray = false
		elseif r % 255 ~= 0 then
			on1 = false
			if r % 85 ~= 0 then
				on2 = false
				if r % 17 ~= 0 then
					on4 = false
				end
			end
		end
		if r ~= 0 or g ~= 0 or b ~= 0 or a ~= 255 then
			black = false
		end
		if colors <= 256 and index[c] == nil then
			colors += 1
			if colors <= 256 then
				index[c] = colors - 1
				palette[colors] = c
			end
		end
	end
	return {
		black = black,
		opaque = opaque,
		gray = gray,
		levels = if on1 then 1 elseif on2 then 2 elseif on4 then 4 else 8,
		colors = colors,
		palette = palette,
		index = index,
	}
end

const function rowSize(w: number, depth: number): number
	return (w * depth + 7) // 8
end

type Found = { size: number, order: number, plan: Plan }

-- Layouts that can hold the layer, smallest (by raw size) first. With `wanted` (an explicit depth) just that one.
const function plansFor(rgba: buffer, w: number, h: number, wanted: number?): { Plan }
	if wanted ~= nil then
		if wanted == 0 then
			return { { mode = MODE_GRAY, depth = 0 } }
		elseif wanted == 1 or wanted == 2 or wanted == 4 or wanted == 8 then
			return { { mode = MODE_GRAY, depth = wanted } }
		elseif wanted == 16 then
			return { { mode = MODE_GRAY_ALPHA, depth = 16 } }
		elseif wanted == 24 then
			return { { mode = MODE_RGB, depth = 24 } }
		elseif wanted == 32 then
			return { { mode = MODE_RGBA, depth = 32 } }
		end
		fail("a layer's depth must be 0, 1, 2, 4, 8, 16, 24 or 32 (or nil for the smallest lossless one)")
	end

	const an = analyze(rgba, w * h)
	if an.black then
		return { { mode = MODE_GRAY, depth = 0 } }
	end
	const found: { Found } = {}
	const function consider(size: number, plan: Plan)
		table.insert(found, { size = size, order = #found, plan = plan })
	end
	consider(4 * w * h, { mode = MODE_RGBA, depth = 32 })
	if an.gray and an.opaque then
		consider(h * rowSize(w, an.levels), { mode = MODE_GRAY, depth = an.levels })
	end
	if an.colors <= 256 then
		const bits = if an.colors <= 2 then 1 elseif an.colors <= 4 then 2 elseif an.colors <= 16 then 4 else 8
		consider(h * rowSize(w, bits) + an.colors * 4 + 2, { mode = MODE_INDEXED, depth = bits, palette = an.palette, index = an.index })
	end
	if an.gray then
		consider(2 * w * h, { mode = MODE_GRAY_ALPHA, depth = 16 })
	end
	if an.opaque then
		consider(3 * w * h, { mode = MODE_RGB, depth = 24 })
	end
	table.sort(found, function(a: Found, b: Found): boolean
		if a.size ~= b.size then
			return a.size < b.size
		end
		return a.order < b.order
	end)
	const plans: { Plan } = {}
	for _, entry in found do
		table.insert(plans, entry.plan)
	end
	return plans
end

const function luminance(r: number, g: number, b: number): number
	return (r * 299 + g * 587 + b * 114 + 500) // 1000
end

-- RGBA8 -> the unfiltered rows of the plan's layout, packed one after another (rowSize(w, depth) bytes each)
const function packRows(rgba: buffer, w: number, h: number, plan: Plan): buffer
	const mode, depth = plan.mode, plan.depth
	const rowBytes = rowSize(w, depth)
	const raw = buffer.create(rowBytes * h)
	if mode == MODE_RGBA then
		buffer.copy(raw, 0, rgba, 0, w * h * 4)
	elseif mode == MODE_RGB then
		for i = 0, w * h - 1 do
			buffer.writeu8(raw, i * 3, buffer.readu8(rgba, i * 4))
			buffer.writeu8(raw, i * 3 + 1, buffer.readu8(rgba, i * 4 + 1))
			buffer.writeu8(raw, i * 3 + 2, buffer.readu8(rgba, i * 4 + 2))
		end
	elseif mode == MODE_GRAY_ALPHA then
		for i = 0, w * h - 1 do
			buffer.writeu8(raw, i * 2, luminance(buffer.readu8(rgba, i * 4), buffer.readu8(rgba, i * 4 + 1), buffer.readu8(rgba, i * 4 + 2)))
			buffer.writeu8(raw, i * 2 + 1, buffer.readu8(rgba, i * 4 + 3))
		end
	else
		-- gray (1 / 2 / 4 / 8 bits) or indexed (1 / 2 / 4 / 8 bits)
		const mask = bit32.lshift(1, depth) - 1
		const index = plan.index
		for y = 0, h - 1 do
			for x = 0, w - 1 do
				const p = (y * w + x) * 4
				local sample: number
				if mode == MODE_INDEXED then
					sample = (index :: { [number]: number })[buffer.readu32(rgba, p)]
				else
					sample = math.floor(luminance(buffer.readu8(rgba, p), buffer.readu8(rgba, p + 1), buffer.readu8(rgba, p + 2)) * mask / 255 + 0.5)
				end
				if depth == 8 then
					buffer.writeu8(raw, y * rowBytes + x, sample)
				else
					const bitPos = x * depth
					const at = y * rowBytes + bitPos // 8
					buffer.writeu8(raw, at, bit32.bor(buffer.readu8(raw, at), bit32.lshift(sample, 8 - depth - bitPos % 8)))
				end
			end
		end
	end
	return raw
end

-- Filter one row of `raw` (at `off`; the row above is at `poff` in `prev`) into `out`. Returns the sum of the filtered bytes as signed values.
const function filterRow(filter: number, raw: buffer, off: number, prev: buffer, poff: number, out: buffer, rowBytes: number, step: number): number
	local score = 0
	for i = 0, rowBytes - 1 do
		const x = buffer.readu8(raw, off + i)
		local pred = 0
		if filter == 1 then
			pred = if i >= step then buffer.readu8(raw, off + i - step) else 0
		elseif filter == 2 then
			pred = buffer.readu8(prev, poff + i)
		elseif filter == 3 then
			const a = if i >= step then buffer.readu8(raw, off + i - step) else 0
			pred = (a + buffer.readu8(prev, poff + i)) // 2
		elseif filter == 4 then
			const a = if i >= step then buffer.readu8(raw, off + i - step) else 0
			const c = if i >= step then buffer.readu8(prev, poff + i - step) else 0
			pred = paeth(a, buffer.readu8(prev, poff + i), c)
		end
		const v = (x - pred) % 256
		buffer.writeu8(out, i, v)
		score += if v < 128 then v else 256 - v
	end
	return score
end

const function concat(parts: { buffer }): buffer
	local total = 0
	for _, part in parts do
		total += buffer.len(part)
	end
	const out = buffer.create(total)
	local pos = 0
	for _, part in parts do
		buffer.copy(out, pos, part)
		pos += buffer.len(part)
	end
	return out
end

-- Pixels with alpha 0 carry colour nobody can see; zeroing it makes the data compress better (the flattened result is identical).
const function clearHidden(rgba: buffer, count: number): buffer
	local out: buffer? = nil
	for i = 0, count - 1 do
		const c = buffer.readu32(rgba, i * 4)
		if c ~= 0 and bit32.rshift(c, 24) == 0 then
			if out == nil then
				const copy = buffer.create(count * 4)
				buffer.copy(copy, 0, rgba)
				out = copy
			end
			buffer.writeu32(out :: buffer, i * 4, 0)
		end
	end
	return out or rgba
end

-- Rows of the plan's layout, each prefixed by its filter byte. `tryFilters` = the filters to choose from per row (smallest sum of |bytes| wins).
const function filterRows(raw: buffer, w: number, h: number, depth: number, tryFilters: { number }): buffer
	const rowBytes = rowSize(w, depth)
	const step = math.max(1, depth // 8)
	const data = buffer.create(h * (rowBytes + 1))
	if #tryFilters == 1 and tryFilters[1] == 0 then
		for y = 0, h - 1 do
			buffer.copy(data, y * (rowBytes + 1) + 1, raw, y * rowBytes, rowBytes)
		end
		return data
	end
	const zeroRow = buffer.create(rowBytes)
	const candidate = buffer.create(rowBytes)
	const bestRow = buffer.create(rowBytes)
	-- shortcuts that give exactly what the loop below would choose: an all-zero row (transparent / black layers) is stored as it is with filter 0; a row equal to the one above
	-- (filter 2 turns it into zeros, the smallest possible score) uses filter 2. Both are compared four bytes at a time.
	const words = rowBytes // 4
	const function sameRows(aOff: number, bOff: number, other: buffer): boolean
		for i = 0, words - 1 do
			if buffer.readu32(raw, aOff + i * 4) ~= buffer.readu32(other, bOff + i * 4) then
				return false
			end
		end
		for i = words * 4, rowBytes - 1 do
			if buffer.readu8(raw, aOff + i) ~= buffer.readu8(other, bOff + i) then
				return false
			end
		end
		return true
	end
	const hasFilter2 = table.find(tryFilters, 2) ~= nil
	const first = tryFilters[1]
	for y = 0, h - 1 do
		const at = y * (rowBytes + 1)
		if first == 0 and sameRows(y * rowBytes, 0, zeroRow) then
			continue -- filter byte 0 and zeros: the buffer is zero already
		end
		if hasFilter2 and y > 0 and first == 0 and sameRows(y * rowBytes, (y - 1) * rowBytes, raw) then
			buffer.writeu8(data, at, 2)
			continue -- (the filtered row is zeros)
		end
		const prev = if y == 0 then zeroRow else raw
		const poff = if y == 0 then 0 else (y - 1) * rowBytes
		local bestFilter = 0
		local bestScore = math.huge
		for _, filter in tryFilters do
			const score = filterRow(filter, raw, y * rowBytes, prev, poff, candidate, rowBytes, step)
			if score < bestScore then
				bestScore = score
				bestFilter = filter
				buffer.copy(bestRow, 0, candidate, 0, rowBytes)
			end
		end
		buffer.writeu8(data, at, bestFilter)
		buffer.copy(data, at + 1, bestRow, 0, rowBytes)
	end
	return data
end

-- Filter choices worth trying for a layout (each entry: the filters allowed per row).
const function filterStrategies(plan: Plan, effort: string, filterOption: any): { { number } }
	if filterOption == false or plan.depth < 8 then
		return { { 0 } }
	elseif filterOption == "fast" then
		return { { 0, 1, 2 } }
	elseif effort ~= "max" then
		return if plan.mode == MODE_INDEXED then { { 0 } } else { { 0, 1, 2, 3, 4 } }
	end
	return { { 0, 1, 2, 3, 4 }, { 0 }, { 1 }, { 2 }, { 4 } }
end

const function paletteBytes(plan: Plan): number
	const palette = plan.palette
	return if palette then 2 + #palette * 4 else 0
end

-- Size of the stored pixel data (before compression) in this layout.
const function dataSize(plan: Plan, w: number, h: number): number
	if plan.depth == 0 then
		return 0
	end
	return h * (rowSize(w, plan.depth) + 1) + paletteBytes(plan)
end

type Prepared = { input: LayerInput, w: number, h: number, rgba: buffer, plans: { Plan }, size: number, name: string }

const function prepareLayer(input: LayerInput, doc: DocumentInput, index: number, o: { [string]: any }): Prepared
	const w = input.width or doc.width
	const h = input.height or doc.height
	if w ~= math.floor(w) or h ~= math.floor(h) or w < 1 or h < 1 then
		fail(`layer {index}: width and height must be whole numbers >= 1`)
	end
	if buffer.len(input.rgba) ~= w * h * 4 then
		fail(`layer {index}: rgba must hold width * height * 4 = {w * h * 4} bytes (got {buffer.len(input.rgba)})`)
	end
	const blendName = input.blend or "normal"
	if BLEND_IDS[blendName] == nil then
		fail(`layer {index}: unknown blend mode "{blendName}"`)
	end
	const rgba = if o.cleanTransparent == false then input.rgba else clearHidden(input.rgba, w * h)
	const found = plansFor(rgba, w, h, input.depth)
	const plans: { Plan } = if o.effort == "fast" then { found[1] } else { found[1], found[2] }
	return { input = input, w = w, h = h, rgba = rgba, plans = plans, size = dataSize(plans[1], w, h), name = input.name or `Layer {index}` }
end

-- Layers that share a name: the one with the most data keeps it (the earliest on a tie), the others become name1, name2, ...
-- (skipping names that are taken).
const function uniqueNames(layers: { Prepared })
	const groups: { [string]: { number } } = {}
	const used: { [string]: boolean } = {}
	for i, layer in layers do
		used[layer.name] = true
		const group = groups[layer.name]
		if group then
			table.insert(group, i)
		else
			groups[layer.name] = { i }
		end
	end
	const renamed: { [number]: boolean } = {}
	for _, group in groups do
		if #group > 1 then
			local owner = group[1]
			for _, i in group do
				if layers[i].size > layers[owner].size then
					owner = i
				end
			end
			for _, i in group do
				if i ~= owner then
					renamed[i] = true
				end
			end
		end
	end
	for i, layer in layers do
		if renamed[i] then
			local n = 1
			while used[layer.name .. n] do
				n += 1
			end
			layer.name ..= n
			used[layer.name] = true
		end
	end
end

-- Returns the layer's bytes and, when it has pixel rows, where they are inside them: { offset (from the start of the layer's bytes),
-- stride (filter byte + one packed row), rows, bpp } - the hint the "ac" codec uses.
const function encodeLayer(p: Prepared, estimate: (buffer) -> number, effort: string, filterOption: any): buffer
	const w, h = p.w, p.h
	const input = p.input
	local plan: Plan = p.plans[1]
	local data = buffer.create(0)
	local bestSize = math.huge
	local choices = 0
	for _, candidate in p.plans do
		choices += if candidate.depth == 0 then 1 else #filterStrategies(candidate, effort, filterOption)
	end
	for _, candidate in p.plans do
		if candidate.depth == 0 then
			plan = candidate
			break
		end
		const raw = packRows(p.rgba, w, h, candidate)
		for _, filters in filterStrategies(candidate, effort, filterOption) do
			const rows = filterRows(raw, w, h, candidate.depth, filters)
			const size = if choices > 1 then estimate(rows) + paletteBytes(candidate) else 0
			if size < bestSize then
				bestSize = size
				plan = candidate
				data = rows
			end
		end
	end

	const name = p.name
	if #name > 255 then
		fail(`layer "{string.sub(name, 1, 20)}...": the name is longer than 255 bytes`)
	end
	const palette = plan.palette
	const head = buffer.create(1 + #name + 16 + 5 + paletteBytes(plan))
	buffer.writeu8(head, 0, #name)
	buffer.writestring(head, 1, name)
	local pos = 1 + #name
	buffer.writei32(head, pos, input.x or 0)
	buffer.writei32(head, pos + 4, input.y or 0)
	buffer.writeu32(head, pos + 8, w)
	buffer.writeu32(head, pos + 12, h)
	pos += 16
	buffer.writeu8(head, pos, math.floor(math.clamp(input.opacity or 1, 0, 1) * 255 + 0.5))
	buffer.writeu8(head, pos + 1, BLEND_IDS[input.blend or "normal"])
	buffer.writeu8(head, pos + 2, if input.visible == false then 0 else LAYER_VISIBLE)
	buffer.writeu8(head, pos + 3, plan.mode)
	buffer.writeu8(head, pos + 4, plan.depth)
	pos += 5
	if palette then
		buffer.writeu16(head, pos, #palette)
		for i, color in palette do
			buffer.writeu32(head, pos + 2 + (i - 1) * 4, color)
		end
	end
	return concat({ head, data })
end

-- ---- compressing the body

const MAX_LEVELS: { [string]: { number } } = { zstd = { 22, 19, 9 }, brotli = { 11, 9 }, zlib = { 9 } }
const BEST_CODECS: { string } = { "zstd", "brotli", "zlib" }
const SMALLEST_CODECS: { string } = { "zstd", "brotli", "zlib", "ac" } -- "ac" is last and slow

const function tryCompress(codec: Codec, raw: buffer, level: number?, hints: ac.Hints?): buffer?
	const ok, result = pcall(codec.compress, raw, level, hints)
	if ok and type(result) == "buffer" then
		return result
	end
	return nil
end

-- Strongest setting of the codec (the first level that works, highest first), or the given level.
const function compressMax(codec: Codec, raw: buffer, level: number?, hints: ac.Hints?): buffer?
	if level == nil then
		const levels = MAX_LEVELS[codec.name]
		if levels then
			for _, l in levels do
				const out = tryCompress(codec, raw, l, hints)
				if out then
					return out
				end
			end
		end
	end
	return tryCompress(codec, raw, level, hints)
end

function bob.encode(doc: DocumentInput, options: { [string]: any }?): buffer
	const o: { [string]: any } = options or {}
	const effort: string = if o.effort == "fast" then "fast" else "max"
	if o.effort ~= nil and o.effort ~= "fast" and o.effort ~= "max" then
		fail(`effort must be "max" or "fast"`)
	end
	const W, H = doc.width, doc.height
	if W ~= math.floor(W) or H ~= math.floor(H) or W < 1 or H < 1 then
		fail("the document's width and height must be whole numbers >= 1")
	end
	const layerCount = #doc.layers
	if layerCount < 1 or layerCount > 65535 then
		fail("a document needs 1 to 65535 layers")
	end

	const prepared: { Prepared } = {}
	for i, layer in doc.layers do
		prepared[i] = prepareLayer(layer, doc, i, o)
	end
	uniqueNames(prepared)

	-- cheap size estimate used to choose between layouts / filters (zstd, or zlib)
	const estimator = codecsById[2] or codecsById[1]
	const function estimate(data: buffer): number
		const packed = if estimator then tryCompress(estimator, data, 9) else nil
		return if packed then buffer.len(packed) else buffer.len(data)
	end

	const parts: { buffer } = {}
	const count = buffer.create(2)
	buffer.writeu16(count, 0, layerCount)
	table.insert(parts, count)

	local flags = if doc.srgb then FLAG_SRGB else 0
	local keys: { string } = {}
	if doc.metadata then
		for key in doc.metadata do
			table.insert(keys, key)
		end
		table.sort(keys)
	end
	if #keys > 0 then
		flags = bit32.bor(flags, FLAG_METADATA)
		const block: { buffer } = {}
		const n = buffer.create(2)
		buffer.writeu16(n, 0, #keys)
		table.insert(block, n)
		for _, key in keys do
			const value = (doc.metadata :: { [string]: string })[key]
			if #key > 255 or #value > 65535 then
				fail(`metadata entry "{key}" is too long (keys up to 255 bytes, values up to 65535)`)
			end
			const entry = buffer.create(1 + #key + 2 + #value)
			buffer.writeu8(entry, 0, #key)
			buffer.writestring(entry, 1, key)
			buffer.writeu16(entry, 1 + #key, #value)
			buffer.writestring(entry, 3 + #key, value)
			table.insert(block, entry)
		end
		table.insert(parts, concat(block))
	end

	for _, layer in prepared do
		table.insert(parts, encodeLayer(layer, estimate, effort, o.filter))
	end
	const body = concat(parts)
	const hints: ac.Hints = { bob = { metadata = #keys > 0 } } -- the "ac" codec reads the layer structure of the body itself

	-- compress: "best" tries zstd, brotli and zlib at their strongest settings and keeps the smallest result (raw if none helps);
	-- "smallest" tries "ac" as well (slow)
	const requested: string = if type(o.codec) == "string" then o.codec else (if effort == "max" then "best" else "zlib")
	const several = requested == "best" or requested == "smallest"
	const names: { string } = if requested == "best" then BEST_CODECS elseif requested == "smallest" then SMALLEST_CODECS else { requested }
	local stored = body
	local codecId = 0
	for _, name in names do
		const id = codecIds[name]
		if id == nil then
			if not several then
				fail(`unknown codec "{requested}"`)
			end
		elseif id ~= 0 then
			const packed = compressMax(codecsById[id], body, o.level, hints)
			if packed and buffer.len(packed) < buffer.len(stored) then
				stored = packed
				codecId = id
			end
		end
	end

	const out = buffer.create(HEADER_SIZE + buffer.len(stored))
	buffer.writestring(out, 0, MAGIC)
	buffer.writeu8(out, 5, VERSION)
	buffer.writeu8(out, 6, flags)
	buffer.writeu8(out, 7, codecId)
	buffer.writeu32(out, 8, W)
	buffer.writeu32(out, 12, H)
	buffer.writeu32(out, 16, buffer.len(body))
	buffer.writeu32(out, 20, buffer.len(stored))
	buffer.copy(out, HEADER_SIZE, stored)
	return out
end

-- One layer covering the whole image: `rgba` is width * height * 4 bytes (RGBA8, non-premultiplied, top row first).
function bob.fromRGBA(width: number, height: number, rgba: buffer, options: { [string]: any }?): buffer
	return bob.encode({ width = width, height = height, layers = { { rgba = rgba } } }, options)
end

return bob
