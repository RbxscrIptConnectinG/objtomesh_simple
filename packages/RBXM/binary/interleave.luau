--!strict
-- rbxm/binary/interleave.luau - Roblox's array transforms: byte interleaving
-- (all first bytes, then all second bytes, ...), big-endian multi-byte
-- values, zigzag signed integers, the "Roblox float" (sign bit rotated to the
-- bottom) and delta-coded referents.

local Reader = require("./reader")
local Writer = require("./writer")

type Reader = Reader.Reader
type Writer = Writer.Writer

export type Int64Parts = { hi: number, lo: number } -- hi: signed 32, lo: unsigned 32

local TWO32 = 4294967296
local TWO31 = 2147483648

local Interleave = {}

-- ── u32 (big-endian, interleaved) ───────────────────────────────────────────

function Interleave.readU32s(r: Reader, n: number): { number }
	Reader.need(r, n * 4)
	local b, p = r.buf, r.pos
	local out: { number } = table.create(n)
	for i = 0, n - 1 do
		out[i + 1] = buffer.readu8(b, p + i) * 16777216
			+ buffer.readu8(b, p + n + i) * 65536
			+ buffer.readu8(b, p + 2 * n + i) * 256
			+ buffer.readu8(b, p + 3 * n + i)
	end
	r.pos = p + n * 4
	return out
end

function Interleave.writeU32s(w: Writer, values: { number })
	local n = #values
	Writer.ensure(w, n * 4)
	local b, p = w.buf, w.pos
	for i, v in values do
		local u = v % TWO32
		local o = i - 1
		buffer.writeu8(b, p + o, u // 16777216)
		buffer.writeu8(b, p + n + o, u // 65536 % 256)
		buffer.writeu8(b, p + 2 * n + o, u // 256 % 256)
		buffer.writeu8(b, p + 3 * n + o, u % 256)
	end
	w.pos = p + n * 4
end

-- ── i32 (zigzag) ────────────────────────────────────────────────────────────

local function unzigzag(z: number): number
	if z % 2 == 0 then
		return z / 2
	end
	return -(z + 1) / 2
end

local function zigzag(x: number): number
	if x >= 0 then
		return x * 2
	end
	return -x * 2 - 1
end

function Interleave.readI32s(r: Reader, n: number): { number }
	local raw = Interleave.readU32s(r, n)
	for i, z in raw do
		raw[i] = unzigzag(z)
	end
	return raw
end

function Interleave.writeI32s(w: Writer, values: { number })
	local raw: { number } = table.create(#values)
	for i, x in values do
		raw[i] = zigzag(x)
	end
	Interleave.writeU32s(w, raw)
end

-- ── Roblox float ────────────────────────────────────────────────────────────

local scratch = buffer.create(4)

local function floatToRoblox(x: number): number
	buffer.writef32(scratch, 0, x)
	local bits = buffer.readu32(scratch, 0)
	return (bits * 2) % TWO32 + (if bits >= TWO31 then 1 else 0)
end

local function robloxToFloat(rot: number): number
	local bits = rot // 2 + (rot % 2) * TWO31
	buffer.writeu32(scratch, 0, bits)
	return buffer.readf32(scratch, 0)
end

function Interleave.readFloats(r: Reader, n: number): { number }
	local raw = Interleave.readU32s(r, n)
	for i, rot in raw do
		raw[i] = robloxToFloat(rot)
	end
	return raw
end

function Interleave.writeFloats(w: Writer, values: { number })
	local raw: { number } = table.create(#values)
	for i, x in values do
		raw[i] = floatToRoblox(x)
	end
	Interleave.writeU32s(w, raw)
end

-- ── Referents (delta + zigzag) ──────────────────────────────────────────────

function Interleave.readRefs(r: Reader, n: number): { number }
	local deltas = Interleave.readI32s(r, n)
	local acc = 0
	for i, d in deltas do
		acc += d
		deltas[i] = acc
	end
	return deltas
end

function Interleave.writeRefs(w: Writer, values: { number })
	local deltas: { number } = table.create(#values)
	local prev = 0
	for i, v in values do
		deltas[i] = v - prev
		prev = v
	end
	Interleave.writeI32s(w, deltas)
end

-- ── i64 (big-endian, zigzag, interleaved) ───────────────────────────────────

function Interleave.readI64s(r: Reader, n: number): { Int64Parts }
	Reader.need(r, n * 8)
	local b, p = r.buf, r.pos
	local out: { Int64Parts } = table.create(n)
	for i = 0, n - 1 do
		local zhi = buffer.readu8(b, p + i) * 16777216
			+ buffer.readu8(b, p + n + i) * 65536
			+ buffer.readu8(b, p + 2 * n + i) * 256
			+ buffer.readu8(b, p + 3 * n + i)
		local zlo = buffer.readu8(b, p + 4 * n + i) * 16777216
			+ buffer.readu8(b, p + 5 * n + i) * 65536
			+ buffer.readu8(b, p + 6 * n + i) * 256
			+ buffer.readu8(b, p + 7 * n + i)
		local lo = zlo // 2 + (zhi % 2) * TWO31
		local hi = zhi // 2
		if zlo % 2 == 1 then
			lo = bit32.bxor(lo, 0xFFFFFFFF)
			hi = bit32.bxor(hi, 0xFFFFFFFF)
		end
		if hi >= TWO31 then
			hi -= TWO32
		end
		out[i + 1] = { hi = hi, lo = lo }
	end
	r.pos = p + n * 8
	return out
end

function Interleave.writeI64s(w: Writer, values: { Int64Parts })
	local n = #values
	Writer.ensure(w, n * 8)
	local b, p = w.buf, w.pos
	for i, v in values do
		local hi = v.hi % TWO32
		local lo = v.lo % TWO32
		local zlo = (lo * 2) % TWO32
		local zhi = (hi * 2 + lo // TWO31) % TWO32
		if hi >= TWO31 then
			zlo = bit32.bxor(zlo, 0xFFFFFFFF)
			zhi = bit32.bxor(zhi, 0xFFFFFFFF)
		end
		local o = i - 1
		buffer.writeu8(b, p + o, zhi // 16777216)
		buffer.writeu8(b, p + n + o, zhi // 65536 % 256)
		buffer.writeu8(b, p + 2 * n + o, zhi // 256 % 256)
		buffer.writeu8(b, p + 3 * n + o, zhi % 256)
		buffer.writeu8(b, p + 4 * n + o, zlo // 16777216)
		buffer.writeu8(b, p + 5 * n + o, zlo // 65536 % 256)
		buffer.writeu8(b, p + 6 * n + o, zlo // 256 % 256)
		buffer.writeu8(b, p + 7 * n + o, zlo % 256)
	end
	w.pos = p + n * 8
end

-- ── Raw interleaved records (no transform) ──────────────────────────────────

-- n records of `width` bytes each, returned as arrays of byte values.
function Interleave.readRecords(r: Reader, n: number, width: number): { { number } }
	Reader.need(r, n * width)
	local b, p = r.buf, r.pos
	local out: { { number } } = table.create(n)
	for i = 0, n - 1 do
		local rec: { number } = table.create(width)
		for k = 0, width - 1 do
			rec[k + 1] = buffer.readu8(b, p + k * n + i)
		end
		out[i + 1] = rec
	end
	r.pos = p + n * width
	return out
end

function Interleave.writeRecords(w: Writer, records: { { number } }, width: number)
	local n = #records
	Writer.ensure(w, n * width)
	local b, p = w.buf, w.pos
	for i, rec in records do
		for k = 0, width - 1 do
			buffer.writeu8(b, p + k * n + (i - 1), rec[k + 1] or 0)
		end
	end
	w.pos = p + n * width
end

return Interleave
