--!strict
-- rbxm/binary/zstd.luau - Zstandard (RFC 8878) decompressor.
--
-- Newer Roblox Studio builds compress .rbxm / .rbxl chunks with Zstandard
-- instead of LZ4. Each chunk is one ordinary Zstandard frame (magic
-- 28 B5 2F FD); this module decodes frames made of raw, RLE and compressed
-- blocks, including Huffman-coded literals (1 or 4 streams, tree reuse),
-- FSE-coded sequences (predefined / RLE / explicit / repeated tables) and the
-- repeat-offset history. Skippable frames are skipped.
--
-- Limits: dictionaries are not supported, and the optional XXH64 content
-- checksum is skipped, not verified (a corrupt stream still fails on the
-- structural checks below, and the chunk header's size must match exactly).
--
-- Decompression is whole-buffer: the caller says how many bytes to expect
-- (the chunk header's uncompressed length), which keeps the match copier a
-- plain buffer.copy with no window management.

local MAX_BLOCK = 131072 -- 128 KiB, the largest block a frame may hold
local MAX_HUF_BITS = 11 -- longest Huffman code
local MAGIC = 0xFD2FB528
local SKIPPABLE_MAGIC = 0x184D2A50

type Fse = {
	acc: number, -- accuracy log (the table has 2^acc states)
	sym: buffer, -- u8 per state: the symbol
	nb: buffer, -- u8 per state: bits to read for the next state
	base: buffer, -- u16 per state: added to those bits
}

type Huf = {
	mb: number, -- table log: every code is looked up with this many bits
	sym: buffer, -- u8 per entry
	nb: buffer, -- u8 per entry: the code's real length
}

type NCount = { counts: { number }, acc: number, next: number }
type HufRead = { tree: Huf, next: number }
type TableRead = { tab: Fse, next: number }

local function fail(message: string): never
	error(`rbxm: Zstandard data is corrupt ({message})`)
end

-- ── constant tables (index = code + 1) ────────────────────────────────────

local LL_BASE: { number } = {
	0,
	1,
	2,
	3,
	4,
	5,
	6,
	7,
	8,
	9,
	10,
	11,
	12,
	13,
	14,
	15,
	16,
	18,
	20,
	22,
	24,
	28,
	32,
	40,
	48,
	64,
	128,
	256,
	512,
	1024,
	2048,
	4096,
	8192,
	16384,
	32768,
	65536,
}
local LL_BITS: { number } = {
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	1,
	1,
	1,
	1,
	2,
	2,
	3,
	3,
	4,
	6,
	7,
	8,
	9,
	10,
	11,
	12,
	13,
	14,
	15,
	16,
}

local ML_BASE: { number } = {}
local ML_BITS: { number } = {}
do
	for code = 0, 31 do
		ML_BASE[code + 1] = code + 3
		ML_BITS[code + 1] = 0
	end
	local tailBase =
		{ 35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539 }
	local tailBits = { 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }
	for i, base in tailBase do
		ML_BASE[32 + i] = base
		ML_BITS[32 + i] = tailBits[i]
	end
end

-- { count, value } runs -> flat list.
local function runs(spec: { { number } }): { number }
	local out: { number } = {}
	for _, run in spec do
		for _ = 1, run[1] do
			table.insert(out, run[2])
		end
	end
	return out
end

-- Predefined distributions (RFC 8878 section 3.1.1.3.2.2). -1 = "less than one".
local LL_DEFAULT_COUNTS =
	runs({ { 1, 4 }, { 1, 3 }, { 11, 2 }, { 3, 1 }, { 9, 2 }, { 1, 3 }, { 1, 2 }, { 5, 1 }, { 4, -1 } })
local ML_DEFAULT_COUNTS = runs({ { 1, 1 }, { 1, 4 }, { 1, 3 }, { 6, 2 }, { 37, 1 }, { 7, -1 } })
local OF_DEFAULT_COUNTS = runs({ { 6, 1 }, { 3, 2 }, { 15, 1 }, { 5, -1 } })

-- ── bit readers ───────────────────────────────────────────────────────────

-- Backward streams (FSE states, Huffman codes, sequences): `pos` is the
-- number of bits still unread; the next n bits to read are the ones just
-- below it. This returns bits [pos - n, pos) as a number and does NOT move
-- `pos` - callers do `pos -= n`. Bits below the start of the stream read as 0.
-- `buf` must have at least 4 readable bytes past the last stream byte.
local function bits(buf: buffer, pos: number, n: number): number
	if n == 0 then
		return 0
	end
	if n > 24 then
		-- keep every readu32 window under 32 bits: split into two reads
		local hiN = n - 16
		return bits(buf, pos, hiN) * 65536 + bits(buf, pos - hiN, 16)
	end
	local lo = pos - n
	if lo >= 0 then
		return bit32.band(bit32.rshift(buffer.readu32(buf, lo // 8), lo % 8), bit32.lshift(1, n) - 1)
	end
	local avail = n + lo -- bits that actually exist: [0, pos)
	if avail <= 0 then
		return 0
	end
	local v = bit32.band(buffer.readu32(buf, 0), bit32.lshift(1, avail) - 1)
	return v * 2 ^ -lo
end

-- Copies src[start, start + length) into a new buffer with 8 spare zero bytes.
local function padded(src: buffer, start: number, length: number): buffer
	local out = buffer.create(length + 8)
	buffer.copy(out, 0, src, start, length)
	return out
end

-- A backward stream ends with a 1 bit just above its data; this returns that
-- bit's index (= how many data bits there are).
local function topBitPos(buf: buffer, length: number): number
	if length <= 0 then
		fail("empty bitstream")
	end
	local last = buffer.readu8(buf, length - 1)
	if last == 0 then
		fail("bitstream has no end marker")
	end
	return (length - 1) * 8 + (31 - bit32.countlz(last))
end

-- Forward little-endian bits (n <= 16) at bit offset `bitpos` from `start`;
-- bytes at or past `limit` read as 0.
local function fwdBits(buf: buffer, start: number, limit: number, bitpos: number, n: number): number
	local byte = start + bitpos // 8
	local acc = 0
	for k = 0, 2 do
		if byte + k < limit then
			acc += buffer.readu8(buf, byte + k) * 2 ^ (8 * k)
		end
	end
	return bit32.band(bit32.rshift(acc, bitpos % 8), bit32.lshift(1, n) - 1)
end

-- ── FSE ───────────────────────────────────────────────────────────────────

-- Decoding table for normalized counts (index = symbol + 1).
local function buildFse(counts: { number }, acc: number): Fse
	local n = #counts
	local size = bit32.lshift(1, acc)
	local sym = buffer.create(size)
	local nb = buffer.create(size)
	local base = buffer.create(size * 2)
	local nxt: { number } = table.create(n, 0)

	-- "less than one" symbols take the top states, in symbol order from the end
	local high = size - 1
	for i = 1, n do
		local c = counts[i]
		if c == -1 then
			buffer.writeu8(sym, high, i - 1)
			high -= 1
			nxt[i] = 1
		elseif c > 0 then
			nxt[i] = c
		end
	end

	-- everything else is spread over the remaining states
	local step = bit32.rshift(size, 1) + bit32.rshift(size, 3) + 3
	local mask = size - 1
	local pos = 0
	for i = 1, n do
		local c = counts[i]
		if c > 0 then
			for _ = 1, c do
				buffer.writeu8(sym, pos, i - 1)
				pos = bit32.band(pos + step, mask)
				while pos > high do
					pos = bit32.band(pos + step, mask)
				end
			end
		end
	end
	if pos ~= 0 then
		fail("invalid FSE distribution")
	end

	for st = 0, size - 1 do
		local s = buffer.readu8(sym, st)
		local x = nxt[s + 1]
		nxt[s + 1] = x + 1
		local nbits = acc - (31 - bit32.countlz(x))
		buffer.writeu8(nb, st, nbits)
		buffer.writeu16(base, st * 2, bit32.lshift(x, nbits) - size)
	end
	return { acc = acc, sym = sym, nb = nb, base = base }
end

-- A table with a single state that always yields `symbol` and reads no bits.
local function singleFse(symbol: number): Fse
	local sym = buffer.create(1)
	buffer.writeu8(sym, 0, symbol)
	return { acc = 0, sym = sym, nb = buffer.create(1), base = buffer.create(2) }
end

-- Reads a normalized-count table description at buf[start, limit).
local function readNCount(buf: buffer, start: number, limit: number, maxAcc: number, maxSyms: number): NCount
	local used = 0
	local acc = fwdBits(buf, start, limit, used, 4) + 5
	used += 4
	if acc > maxAcc then
		fail("FSE accuracy log too large")
	end

	local remaining = bit32.lshift(1, acc) + 1
	local threshold = bit32.lshift(1, acc)
	local nb = acc + 1
	local counts: { number } = {}
	local prevZero = false

	while remaining > 1 do
		if prevZero then
			-- a zero count is followed by 2-bit repeat flags (3 = "more follow")
			while true do
				local r = fwdBits(buf, start, limit, used, 2)
				used += 2
				for _ = 1, r do
					table.insert(counts, 0)
				end
				if r ~= 3 then
					break
				end
			end
			if #counts > maxSyms then
				fail("too many FSE symbols")
			end
		end

		local mx = (2 * threshold - 1) - remaining
		local low = bit32.band(fwdBits(buf, start, limit, used, nb), threshold - 1)
		local count: number
		if low < mx then
			count = low
			used += nb - 1
		else
			count = bit32.band(fwdBits(buf, start, limit, used, nb), 2 * threshold - 1)
			if count >= threshold then
				count -= mx
			end
			used += nb
		end

		count -= 1 -- stored +1 so that -1 ("less than one") fits
		remaining -= math.abs(count)
		table.insert(counts, count)
		prevZero = count == 0
		if #counts > maxSyms then
			fail("too many FSE symbols")
		end
		while remaining < threshold do
			nb -= 1
			threshold = bit32.rshift(threshold, 1)
		end
	end

	if remaining ~= 1 then
		fail("invalid FSE distribution")
	end
	local nextPos = start + (used + 7) // 8
	if nextPos > limit then
		fail("FSE table description is truncated")
	end
	return { counts = counts, acc = acc, next = nextPos }
end

-- ── Huffman ───────────────────────────────────────────────────────────────

-- Reads a Huffman tree description at src[start, limit).
local function readHuffman(src: buffer, start: number, limit: number): HufRead
	local pos = start
	if pos >= limit then
		fail("missing Huffman tree")
	end
	local hb = buffer.readu8(src, pos)
	pos += 1
	local weights: { number } = {}

	if hb >= 128 then
		-- hb - 127 weights, two per byte (high nibble first)
		local n = hb - 127
		local byteCount = (n + 1) // 2
		if pos + byteCount > limit then
			fail("Huffman weights run past the literals section")
		end
		for i = 0, n - 1 do
			local b = buffer.readu8(src, pos + i // 2)
			table.insert(weights, if i % 2 == 0 then bit32.rshift(b, 4) else bit32.band(b, 15))
		end
		pos += byteCount
	else
		-- hb bytes of FSE-compressed weights: a table, then two interleaved states
		if hb == 0 or pos + hb > limit then
			fail("bad Huffman header")
		end
		local header = readNCount(src, pos, pos + hb, 6, 256)
		local t = buildFse(header.counts, header.acc)
		local streamLen = pos + hb - header.next
		local stream = padded(src, header.next, streamLen)
		local bp = topBitPos(stream, streamLen)
		local s1 = bits(stream, bp, header.acc)
		bp -= header.acc
		local s2 = bits(stream, bp, header.acc)
		bp -= header.acc
		while true do
			table.insert(weights, buffer.readu8(t.sym, s1))
			local nbits = buffer.readu8(t.nb, s1)
			s1 = buffer.readu16(t.base, s1 * 2) + bits(stream, bp, nbits)
			bp -= nbits
			if bp < 0 then
				table.insert(weights, buffer.readu8(t.sym, s2))
				break
			end
			table.insert(weights, buffer.readu8(t.sym, s2))
			nbits = buffer.readu8(t.nb, s2)
			s2 = buffer.readu16(t.base, s2 * 2) + bits(stream, bp, nbits)
			bp -= nbits
			if bp < 0 then
				table.insert(weights, buffer.readu8(t.sym, s1))
				break
			end
			if #weights >= 256 then
				fail("too many Huffman weights")
			end
		end
		pos += hb
	end

	-- The last symbol's weight isn't stored: it's whatever makes the total a power of two.
	local total = 0
	for _, w in weights do
		if w > MAX_HUF_BITS then
			fail("Huffman weight too large")
		end
		if w > 0 then
			total += bit32.lshift(1, w - 1)
		end
	end
	if total == 0 then
		fail("empty Huffman tree")
	end
	local rest = bit32.lshift(1, 32 - bit32.countlz(total)) - total
	if rest <= 0 or bit32.band(rest, rest - 1) ~= 0 then
		fail("invalid Huffman weights")
	end
	table.insert(weights, 32 - bit32.countlz(rest)) -- log2(rest) + 1
	if #weights > 256 then
		fail("too many Huffman weights")
	end
	total += rest
	local mb = 31 - bit32.countlz(total)
	if bit32.lshift(1, mb) ~= total or mb > MAX_HUF_BITS then
		fail("invalid Huffman weights")
	end

	-- Decode table: shorter codes (higher weights) come last, symbols in order within a weight.
	local size = bit32.lshift(1, mb)
	local tsym = buffer.create(size)
	local tnb = buffer.create(size)
	local idx = 0
	for wt = 1, mb do
		local span = bit32.lshift(1, wt - 1)
		for s = 1, #weights do
			if weights[s] == wt then
				for k = 0, span - 1 do
					buffer.writeu8(tsym, idx + k, s - 1)
					buffer.writeu8(tnb, idx + k, mb + 1 - wt)
				end
				idx += span
			end
		end
	end
	if idx ~= size then
		fail("invalid Huffman weights")
	end
	return { tree = { mb = mb, sym = tsym, nb = tnb }, next = pos }
end

-- Decodes `count` literals from the backward stream src[start, start + length) into dst[doff...].
local function huffStream(
	tab: Huf,
	src: buffer,
	start: number,
	length: number,
	dst: buffer,
	doff: number,
	count: number
)
	local stream = padded(src, start, length)
	local bp = topBitPos(stream, length)
	local mb = tab.mb
	for i = 0, count - 1 do
		local entry = bits(stream, bp, mb)
		buffer.writeu8(dst, doff + i, buffer.readu8(tab.sym, entry))
		bp -= buffer.readu8(tab.nb, entry)
	end
	if bp ~= 0 then
		fail("Huffman stream length mismatch")
	end
end

-- ── sequences ─────────────────────────────────────────────────────────────

local DEFAULT_LL = buildFse(LL_DEFAULT_COUNTS, 6)
local DEFAULT_OF = buildFse(OF_DEFAULT_COUNTS, 5)
local DEFAULT_ML = buildFse(ML_DEFAULT_COUNTS, 6)

-- One of the three sequence tables: mode 0 predefined, 1 single symbol, 2 explicit, 3 same as last block.
local function readSeqTable(
	mode: number,
	src: buffer,
	p: number,
	limit: number,
	default: Fse,
	maxAcc: number,
	maxSyms: number,
	previous: Fse?
): TableRead
	if mode == 0 then
		return { tab = default, next = p }
	elseif mode == 1 then
		if p >= limit then
			fail("truncated sequence table")
		end
		local s = buffer.readu8(src, p)
		if s >= maxSyms then
			fail("sequence symbol out of range")
		end
		return { tab = singleFse(s), next = p + 1 }
	elseif mode == 2 then
		local header = readNCount(src, p, limit, maxAcc, maxSyms)
		return { tab = buildFse(header.counts, header.acc), next = header.next }
	end
	if previous == nil then
		-- (error, not fail: only the builtin narrows `previous` to non-nil afterwards)
		error("rbxm: Zstandard data is corrupt (a block reuses a sequence table that no earlier block defined)")
	end
	return { tab = previous, next = p }
end

local DICT_BYTES = { 0, 1, 2, 4 }

local Zstd = {}

Zstd.MAGIC = MAGIC

-- Decompresses the frame(s) in src[srcStart, srcEnd) into a new buffer of exactly dstSize bytes.
function Zstd.decompress(src: buffer, srcStart: number, srcEnd: number, dstSize: number): buffer
	local dst = buffer.create(dstSize)
	local dp = 0
	local pos = srcStart

	while pos < srcEnd do
		if pos + 4 > srcEnd then
			fail("truncated frame header")
		end
		local magic = buffer.readu32(src, pos)
		if bit32.band(magic, 0xFFFFFFF0) == SKIPPABLE_MAGIC then
			if pos + 8 > srcEnd then
				fail("truncated skippable frame")
			end
			pos += 8 + buffer.readu32(src, pos + 4)
			continue
		end
		if magic ~= MAGIC then
			fail("bad frame magic")
		end
		pos += 4

		-- frame header
		if pos >= srcEnd then
			fail("truncated frame header")
		end
		local descriptor = buffer.readu8(src, pos)
		pos += 1
		local sizeFlag = bit32.rshift(descriptor, 6)
		local singleSegment = bit32.band(bit32.rshift(descriptor, 5), 1) == 1
		local hasChecksum = bit32.band(bit32.rshift(descriptor, 2), 1) == 1
		local dictBytes = DICT_BYTES[bit32.band(descriptor, 3) + 1]
		if not singleSegment then
			pos += 1 -- window descriptor
		end
		if pos + dictBytes > srcEnd then
			fail("truncated frame header")
		end
		for k = 0, dictBytes - 1 do
			if buffer.readu8(src, pos + k) ~= 0 then
				fail("the frame needs a dictionary, which isn't supported")
			end
		end
		pos += dictBytes
		if sizeFlag == 0 then
			pos += if singleSegment then 1 else 0
		elseif sizeFlag == 1 then
			pos += 2
		elseif sizeFlag == 2 then
			pos += 4
		else
			pos += 8
		end

		-- state that carries from block to block
		local frameStart = dp
		local rep1, rep2, rep3 = 1, 4, 8
		local huf: Huf? = nil
		local llT: Fse? = nil
		local ofT: Fse? = nil
		local mlT: Fse? = nil

		local lastBlock = false
		repeat
			if pos + 3 > srcEnd then
				fail("truncated block header")
			end
			local header = buffer.readu8(src, pos)
				+ buffer.readu8(src, pos + 1) * 256
				+ buffer.readu8(src, pos + 2) * 65536
			pos += 3
			lastBlock = bit32.band(header, 1) == 1
			local blockType = bit32.band(bit32.rshift(header, 1), 3)
			local blockSize = bit32.rshift(header, 3)
			if blockSize > MAX_BLOCK then
				fail("block larger than 128 KiB")
			end

			if blockType == 0 then
				-- raw
				if pos + blockSize > srcEnd or dp + blockSize > dstSize then
					fail("raw block overflows")
				end
				if blockSize > 0 then
					buffer.copy(dst, dp, src, pos, blockSize)
				end
				dp += blockSize
				pos += blockSize
			elseif blockType == 1 then
				-- RLE: one byte repeated blockSize times
				if pos + 1 > srcEnd or dp + blockSize > dstSize then
					fail("RLE block overflows")
				end
				if blockSize > 0 then
					buffer.fill(dst, dp, buffer.readu8(src, pos), blockSize)
				end
				dp += blockSize
				pos += 1
			elseif blockType == 2 then
				-- compressed: literals section, then sequences section
				if blockSize == 0 or pos + blockSize > srcEnd then
					fail("compressed block overflows")
				end
				local blkEnd = pos + blockSize
				local p = pos
				pos = blkEnd

				local b0 = buffer.readu8(src, p)
				local litType = bit32.band(b0, 3)
				local sizeFormat = bit32.band(bit32.rshift(b0, 2), 3)
				local litSize: number
				local litBuf: buffer
				local litOff: number

				if litType < 2 then
					-- raw (0) or RLE (1) literals
					if sizeFormat == 0 or sizeFormat == 2 then
						litSize = bit32.rshift(b0, 3)
						p += 1
					elseif sizeFormat == 1 then
						litSize = bit32.rshift(b0, 4) + buffer.readu8(src, p + 1) * 16
						p += 2
					else
						litSize = bit32.rshift(b0, 4)
							+ buffer.readu8(src, p + 1) * 16
							+ buffer.readu8(src, p + 2) * 4096
						p += 3
					end
					if litSize > MAX_BLOCK then
						fail("literals larger than 128 KiB")
					end
					if litType == 0 then
						if p + litSize > blkEnd then
							fail("raw literals overflow the block")
						end
						litBuf = src -- used in place
						litOff = p
						p += litSize
					else
						if p + 1 > blkEnd then
							fail("RLE literals overflow the block")
						end
						litBuf = buffer.create(litSize)
						if litSize > 0 then
							buffer.fill(litBuf, 0, buffer.readu8(src, p), litSize)
						end
						litOff = 0
						p += 1
					end
				else
					-- Huffman-compressed literals (2), or compressed with the previous tree (3)
					local compSize: number
					local streams = 4
					if sizeFormat == 0 or sizeFormat == 1 then
						local h = b0 + buffer.readu8(src, p + 1) * 256 + buffer.readu8(src, p + 2) * 65536
						litSize = (h // 16) % 1024
						compSize = (h // 16384) % 1024
						p += 3
						if sizeFormat == 0 then
							streams = 1
						end
					elseif sizeFormat == 2 then
						local h = buffer.readu32(src, p)
						litSize = (h // 16) % 16384
						compSize = (h // 262144) % 16384
						p += 4
					else
						local h = buffer.readu32(src, p) + buffer.readu8(src, p + 4) * 4294967296
						litSize = (h // 16) % 262144
						compSize = (h // 4194304) % 262144
						p += 5
					end
					if litSize > MAX_BLOCK or p + compSize > blkEnd then
						fail("bad literals header")
					end
					local compEnd = p + compSize

					local tree: Huf
					if litType == 2 then
						local read = readHuffman(src, p, compEnd)
						tree = read.tree
						huf = tree
						p = read.next
					else
						if huf == nil then
							error("rbxm: Zstandard data is corrupt (treeless literals without an earlier Huffman tree)")
						end
						tree = huf
					end

					litBuf = buffer.create(litSize)
					litOff = 0
					if streams == 1 then
						huffStream(tree, src, p, compEnd - p, litBuf, 0, litSize)
					else
						if p + 6 > compEnd then
							fail("truncated Huffman jump table")
						end
						local s1 = buffer.readu16(src, p)
						local s2 = buffer.readu16(src, p + 2)
						local s3 = buffer.readu16(src, p + 4)
						local q = p + 6
						local s4 = compEnd - q - s1 - s2 - s3
						local each = (litSize + 3) // 4
						local lastCount = litSize - 3 * each
						if s4 < 1 or lastCount < 0 then
							fail("bad Huffman stream sizes")
						end
						huffStream(tree, src, q, s1, litBuf, 0, each)
						huffStream(tree, src, q + s1, s2, litBuf, each, each)
						huffStream(tree, src, q + s1 + s2, s3, litBuf, each * 2, each)
						huffStream(tree, src, q + s1 + s2 + s3, s4, litBuf, each * 3, lastCount)
					end
					p = compEnd
				end

				-- sequences section header
				if p >= blkEnd then
					fail("missing sequences section")
				end
				local count = buffer.readu8(src, p)
				p += 1
				local seqCount: number
				if count == 0 then
					seqCount = 0
				elseif count < 128 then
					seqCount = count
				elseif count < 255 then
					seqCount = (count - 128) * 256 + buffer.readu8(src, p)
					p += 1
				else
					seqCount = buffer.readu8(src, p) + buffer.readu8(src, p + 1) * 256 + 0x7F00
					p += 2
				end

				local litPos = 0
				if seqCount > 0 then
					if p >= blkEnd then
						fail("missing sequence table modes")
					end
					local modes = buffer.readu8(src, p)
					p += 1

					local llRead = readSeqTable(bit32.rshift(modes, 6), src, p, blkEnd, DEFAULT_LL, 9, 36, llT)
					p = llRead.next
					local ofRead =
						readSeqTable(bit32.band(bit32.rshift(modes, 4), 3), src, p, blkEnd, DEFAULT_OF, 8, 32, ofT)
					p = ofRead.next
					local mlRead =
						readSeqTable(bit32.band(bit32.rshift(modes, 2), 3), src, p, blkEnd, DEFAULT_ML, 9, 53, mlT)
					p = mlRead.next
					local llTab, ofTab, mlTab = llRead.tab, ofRead.tab, mlRead.tab
					llT, ofT, mlT = llTab, ofTab, mlTab

					local llSym, llNb, llBase = llTab.sym, llTab.nb, llTab.base
					local ofSym, ofNb, ofBase = ofTab.sym, ofTab.nb, ofTab.base
					local mlSym, mlNb, mlBase = mlTab.sym, mlTab.nb, mlTab.base

					-- the sequence bitstream is the rest of the block
					local streamLen = blkEnd - p
					local stream = padded(src, p, streamLen)
					local bp = topBitPos(stream, streamLen)
					local sll = bits(stream, bp, llTab.acc)
					bp -= llTab.acc
					local sof = bits(stream, bp, ofTab.acc)
					bp -= ofTab.acc
					local sml = bits(stream, bp, mlTab.acc)
					bp -= mlTab.acc

					for i = 1, seqCount do
						local ofCode = buffer.readu8(ofSym, sof)
						local mlCode = buffer.readu8(mlSym, sml)
						local llCode = buffer.readu8(llSym, sll)

						local ofValue = 2 ^ ofCode + bits(stream, bp, ofCode)
						bp -= ofCode
						local extra = ML_BITS[mlCode + 1]
						local matchLen = ML_BASE[mlCode + 1] + bits(stream, bp, extra)
						bp -= extra
						extra = LL_BITS[llCode + 1]
						local litLen = LL_BASE[llCode + 1] + bits(stream, bp, extra)
						bp -= extra

						if i < seqCount then
							local nbits = buffer.readu8(llNb, sll)
							sll = buffer.readu16(llBase, sll * 2) + bits(stream, bp, nbits)
							bp -= nbits
							nbits = buffer.readu8(mlNb, sml)
							sml = buffer.readu16(mlBase, sml * 2) + bits(stream, bp, nbits)
							bp -= nbits
							nbits = buffer.readu8(ofNb, sof)
							sof = buffer.readu16(ofBase, sof * 2) + bits(stream, bp, nbits)
							bp -= nbits
						end

						-- offset values 1-3 refer to the three most recent offsets
						local offset: number
						if ofValue > 3 then
							offset = ofValue - 3
							rep3 = rep2
							rep2 = rep1
							rep1 = offset
						else
							local which = ofValue - 1 + (if litLen == 0 then 1 else 0)
							if which == 0 then
								offset = rep1
							elseif which == 1 then
								offset = rep2
								rep2 = rep1
								rep1 = offset
							elseif which == 2 then
								offset = rep3
								rep3 = rep2
								rep2 = rep1
								rep1 = offset
							else
								offset = rep1 - 1
								rep3 = rep2
								rep2 = rep1
								rep1 = offset
							end
						end

						if litPos + litLen > litSize then
							fail("sequence reads past the literals")
						end
						if dp + litLen + matchLen > dstSize then
							fail("sequence overflows the output")
						end
						if litLen > 0 then
							buffer.copy(dst, dp, litBuf, litOff + litPos, litLen)
							litPos += litLen
							dp += litLen
						end

						if offset <= 0 or offset > dp - frameStart then
							fail("match offset out of range")
						end
						-- Copy in doubling steps: each step only reads bytes that are already
						-- final, and never overlaps its own destination.
						local copied = 0
						while copied < matchLen do
							local n = math.min(matchLen - copied, offset + copied)
							buffer.copy(dst, dp + copied, dst, dp - offset, n)
							copied += n
						end
						dp += matchLen
					end

					if bp ~= 0 then
						fail("sequence bitstream not fully consumed")
					end
				end

				-- whatever literals the sequences didn't use come last
				local rest = litSize - litPos
				if dp + rest > dstSize then
					fail("literals overflow the output")
				end
				if rest > 0 then
					buffer.copy(dst, dp, litBuf, litOff + litPos, rest)
					dp += rest
				end
			else
				fail("reserved block type")
			end
		until lastBlock

		if hasChecksum then
			pos += 4 -- XXH64 (low 32 bits); not verified
		end
	end

	if dp ~= dstSize then
		error(`rbxm: Zstandard produced {dp} bytes, the chunk header promised {dstSize}`)
	end
	return dst
end

return Zstd
