--!strict
--[[
	image/bob/ac.luau - BOB body codec 4, "ac": a context-mixing arithmetic coder. Slow on purpose: it spends its time on compression.

	const ac = require("@self/ac")                                -- (image/bob/init.luau registers it as codec id 4, name "ac")
	const stored = ac.compress(body, { bob = { metadata = false } })    -- body = a BOB body (metadata = it has a metadata block)
	const body2 = ac.decompress(stored, buffer.len(body))

	Why: zlib / zstd / brotli find repeats and code them with a weak entropy coder. This one predicts every bit of the body from many contexts,
	mixes the predictions and codes the bit with a binary arithmetic coder. On six test bodies it came out 25-59% smaller than xz -9e (which
	already beats zlib 9 by 20-40% there). The price is speed: it is symmetric (decoding costs as much as encoding) and works bit by bit, so it
	is MUCH slower than the others (about two minutes per megabyte in plain Lua 5.3, less in Zune). It is never picked by bob.encode's default
	codec = "best"; ask for it with codec = "ac" (or "smallest", which also tries the other codecs).

	How (lpaq / paq8 style, integer arithmetic only so encoder and decoder - and the C# one in the Paint.NET plugin - agree on every machine):
	  * The coder knows the BOB body layout (hints.bob) and parses it while it codes: layer headers, palettes and pixel rows are each modelled
	    with their own contexts (header field + the same field of the previous layers, palette entries against the entries before them, pixels
	    against their neighbours). A body that is not valid BOB just stops being parsed; it still round-trips, only compresses less.
	  * Inside the pixel rows the row filters are undone first: the coder sees the real pixel values and the filter byte of each row, and the
	    decoder re-applies the filter to rebuild the stored bytes exactly (any filter byte works: 1..4 are sub / up / average / Paeth,
	    everything else counts as "none").
	  * 9 context models, each a table of adaptive bit probabilities (22 bit probability + a hit count: fast learning first, then slow). Pixel
	    contexts are built from the left / above / above-left / above-right pixel of the same channel, the previous channel of the pixel, the
	    gradient, Paeth and inter-channel predictions, and the previous two bytes.
	  * a match model: finds the last place the previous 5 bytes occurred and predicts the byte that followed it (long repeats are almost free)
	  * a mixer (one weight set per partial byte, channel class and match state) combines everything in the logistic domain
	  * a 32 bit binary arithmetic coder (carry-less, 12 bit probabilities)

	Profiles (the first byte of the stored data):
	  2  the caller gives the row regions in hints.regions (start offset, bytes per row with the filter byte, rows, bytes per pixel); they are
	     stored in the stream. Older files; still readable, and written when hints.regions is given instead of hints.bob.
	  3  BOB body, no metadata block      4  BOB body with a metadata block (the parser has to skip it)
	  Profile 1 (an earlier, filtered-domain version) is refused.

	Stored layout (all of it is the "body" the BOB header's storedSize counts):
	  u8     profile
	  profile 2 only: varint region count, then per region: varint start, varint stride, varint rows, u8 bpp        (LEB128 varints)
	  the arithmetic-coded bytes (the decoder reads past the end as zeros, so the encoder writes one flush byte and no trailing zeros)
	BOB.md has the full description.

	Memory: nine tables of up to 16 MB (sized from the body: 2^(log2(size)+4) entries, 2^16 .. 2^22) - small bodies use small tables - plus the body twice.
	Untested on real systems (checked with a Lua 5.3 port of this very code and against a JS prototype).
]]

const ac = {}

export type Region = { start: number, stride: number, rows: number, bpp: number }
-- regions: profile 2, the caller says where the pixel rows are. bob: profile 3 / 4, the coder reads the BOB body structure itself.
export type Hints = { regions: { Region }?, bob: { metadata: boolean }? }

const NMODEL = 9 -- context models (the match model and a bias input come on top)
const NIN = 11
const CHANS = 36 -- context channels: 0 (plain bytes) .. 8 (pixel channels), 9 .. 35 (header fields)
const WSEL = 14 -- mixer weight sets: 0 .. 8 pixels / plain, 9 header fields, 10 .. 13 palette channels
-- body parser states (profile 3 / 4)
const ST_PLAIN = 0 -- nothing to parse any more (or the body is not a BOB body)
const ST_COUNT = 1
const ST_MCOUNT = 2
const ST_MKLEN = 3
const ST_MKEY = 4
const ST_MVLEN = 5
const ST_MVAL = 6
const ST_NAMELEN = 7
const ST_NAME = 8
const ST_GEOM = 9
const ST_PROPS = 10
const ST_PALCNT = 11
const ST_PAL = 12
const ST_ROWS = 13
const LIMIT = 255 -- counter adaptation limit (rate 1/(n+1.5) until n reaches it)
const MATCH_LIMIT = 255
const MIN_MATCH = 5
const LEARN = 40 -- mixer learning rate (settles here; it starts higher, so that small bodies learn faster: + 200000 / (pos + 5000))
const W0 = 10000 -- initial mixer weight (16.16 fixed point)

const function fail(message: string)
	error("ac: " .. message, 0)
end

-- ---------------------------------------------------------------------------------------------------------------------
-- tables (integers only)
-- ---------------------------------------------------------------------------------------------------------------------

-- squash(d) = 4096 / (1 + e^(-d / 256)), interpolated from this table (lpaq1)
const SQUASH_KNOTS: { number } = {
	1, 2, 3, 6, 10, 16, 27, 45, 73, 120, 194, 310, 488, 747, 1101, 1546, 2047, 2549, 2994, 3348, 3607, 3785, 3901, 3975, 4022, 4050, 4068, 4079,
	4085, 4089, 4092, 4093, 4094,
}

const function squash(d: number): number
	if d > 2047 then
		return 4095
	end
	if d < -2047 then
		return 0
	end
	const w = d % 128
	const i = d // 128 + 16
	return (SQUASH_KNOTS[i + 1] * (128 - w) + SQUASH_KNOTS[i + 2] * w + 64) // 128
end

-- SQUASH[d + 2049] for d in -2048 .. 2048
const SQUASH: { number } = table.create(4097, 0)
for d = -2048, 2048 do
	SQUASH[d + 2049] = squash(d)
end

-- STRETCH[p + 1] = the inverse of squash for a 12 bit probability p
const STRETCH: { number } = table.create(4096, 0)
do
	local pi = 0
	for x = -2047, 2047 do
		const v = squash(x)
		for i = pi, v do
			STRETCH[i + 1] = x
		end
		pi = v + 1
	end
	for i = pi, 4095 do
		STRETCH[i + 1] = 2047
	end
end

-- REC[n + 1] = 65536 / (n + 1.5): how far a counter moves towards the bit it just saw
const REC: { number } = table.create(256, 0)
for n = 0, 255 do
	REC[n + 1] = 131072 // (2 * n + 3)
end

-- ---------------------------------------------------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------------------------------------------------

const function ceilLog2(n: number): number
	local t = 0
	while 2 ^ t < n do
		t += 1
	end
	return t
end

const function pushVarint(list: { number }, value: number)
	local v = value
	while v >= 128 do
		table.insert(list, v % 128 + 128)
		v = v // 128
	end
	table.insert(list, v)
end

const function readVarint(b: buffer, pos: number, len: number): (number, number)
	local value = 0
	local scale = 1
	local p = pos
	while true do
		if p >= len or scale > 2 ^ 42 then
			fail("damaged header")
		end
		const byte = buffer.readu8(b, p)
		p += 1
		value += (byte % 128) * scale
		if byte < 128 then
			return value, p
		end
		scale *= 128
	end
end

-- Keeps the regions that are usable for a body of `size` bytes: in order, not overlapping, stride >= 2, bpp 1..8.
const function cleanRegions(list: { Region }?, size: number): { Region }
	const out: { Region } = {}
	if not list then
		return out
	end
	local minStart = 0
	for _, r in list do
		const ok = r.start == math.floor(r.start) and r.stride == math.floor(r.stride) and r.rows == math.floor(r.rows) and r.bpp == math.floor(r.bpp)
		if ok and r.start >= minStart and r.stride >= 2 and r.rows >= 1 and r.bpp >= 1 and r.bpp <= 8 and r.start + r.rows * r.stride <= size then
			table.insert(out, { start = r.start, stride = r.stride, rows = r.rows, bpp = r.bpp })
			minStart = r.start + r.rows * r.stride
		end
	end
	return out
end

-- ---------------------------------------------------------------------------------------------------------------------
-- the coder (one function for both directions, so the two can not drift apart)
-- ---------------------------------------------------------------------------------------------------------------------

-- encode: src = the body (n bytes); returns the coded bytes (buffer, length >= the real length).
-- decode: src = the stream, coding starts at srcPos; returns the body (n bytes) and n.
-- `pix` holds what is modelled: the body, except that inside pixel rows the row filter is undone (pix = raw pixel values).
-- structured: the pixel rows (and palettes) are found by parsing the body as it is coded (profile 3 / 4, hasMeta = the body has a metadata
-- block); otherwise they are the given regions (profile 2).
const function run(encode: boolean, src: buffer, srcPos: number, n: number, regions: { Region }, structured: boolean, hasMeta: boolean): (buffer, number)
	const srcLen = buffer.len(src)
	local tb = ceilLog2(n) + 4
	if tb < 16 then
		tb = 16
	elseif tb > 22 then
		tb = 22
	end
	local mtb = ceilLog2(n) + 1
	if mtb < 12 then
		mtb = 12
	elseif mtb > 22 then
		mtb = 22
	end
	const slots = 2 ^ (tb - 8)
	const htSize = 2 ^ mtb

	-- model tables: u32 per node = (probability xor 2^21) * 1024 + count, so a zeroed buffer means "p = 1/2, never seen"
	const tabs: { buffer } = { buffer.create(256 * CHANS * 256 * 4) }
	for m = 2, NMODEL do
		tabs[m] = buffer.create(slots * 256 * 4)
	end
	const ht = buffer.create(htSize * 4) -- match model: hash of the last bytes -> position after them
	const mcnt: { number } = table.create(32, 0) -- match model: how often the predicted bit was right, by match length
	const weights: { number } = table.create(3 * WSEL * 256 * NIN, W0)

	local out: buffer = buffer.create(0) -- encode: the coded bytes; decode: the body
	local outPos = 0
	local outCap = 0
	if encode then
		outCap = n + n // 2 + 1024
		out = buffer.create(outCap)
	else
		out = buffer.create(n)
	end
	const buf = buffer.create(n) -- = pix

	local x1, x2, x = 0, 0xFFFFFFFF, 0
	local inPos = srcPos
	if not encode then
		for _ = 1, 4 do
			local byte = 0
			if inPos < srcLen then
				byte = buffer.readu8(src, inPos)
			end
			x = x * 256 + byte
			inPos += 1
		end
	end

	const base: { number } = table.create(NMODEL, 0)
	const idx: { number } = table.create(NMODEL, 0)
	const old: { number } = table.create(NMODEL, 0)
	const st: { number } = table.create(NIN, 0) -- stretched predictions: the models, match, bias
	st[NIN] = 256

	-- rows: inRows = the current byte is inside a pixel row region (or a palette, which is a one-row region without a filter byte, bpp 4,
	-- col starting at 1); S = bytes per row, B = bytes per pixel, col / row = position in the region, rowsEnd = where it ends
	local regionIndex = 1
	local nextStart = math.huge
	if not structured and regions[1] then
		nextStart = regions[1].start
	end
	local inRows = false
	local isPal = false
	local rowsEnd, S, B, col, row = 0, 0, 0, 0, 0
	local pS, pB, pLen, pCol, pPal = 0, 0, 0, 0, false -- the region that starts at nextStart

	-- body parser (structured): the state decides what the next byte is
	local ps = ST_PLAIN
	local psLeft, fstart, layersLeft, entries = 0, 0, 0, 0
	local gw, gh, modeV, depthV = 0, 0, 0, 0
	-- header field values of the layer being read (cur) and of the two layers before it (prev1, prev2); key = field, or 40 + index for name bytes
	const cur: { number } = table.create(80, 0)
	const prev1: { number } = table.create(80, 0)
	const prev2: { number } = table.create(80, 0)
	if structured then
		ps = ST_COUNT
	end

	-- the layer is complete: go on with the next one
	const function layerDone(pos: number)
		for k = 1, 80 do
			prev2[k] = prev1[k]
			prev1[k] = cur[k]
			cur[k] = 0
		end
		layersLeft -= 1
		fstart = pos + 1
		if layersLeft > 0 then
			ps = ST_NAMELEN
		else
			ps = ST_PLAIN
		end
	end

	-- the layer's header (and palette) is complete: the pixel rows come next
	const function beginRows(pos: number)
		const bpp = math.max(1, depthV // 8)
		const stride = 1 + (gw * depthV + 7) // 8
		if bpp <= 8 and gw >= 1 and gh >= 1 and pos + 1 + gh * stride <= n then
			ps = ST_ROWS
			nextStart = pos + 1
			pS, pB, pLen, pCol, pPal = stride, bpp, gh * stride, 0, false
		else
			ps = ST_PLAIN
		end
	end

	local mlen, mptr = 0, 0

	for pos = 0, n - 1 do
		if inRows then
			col += 1
			if col == S then
				col = 0
				row += 1
			end
			if pos >= rowsEnd then
				inRows = false
			end
		end
		if not inRows and pos == nextStart then
			if structured then
				nextStart = math.huge
			else
				const r = regions[regionIndex]
				pS, pB, pLen, pCol, pPal = r.stride, r.bpp, r.rows * r.stride, 0, false
				regionIndex += 1
				if regions[regionIndex] then
					nextStart = regions[regionIndex].start
				else
					nextStart = math.huge
				end
			end
			inRows = true
			isPal = pPal
			S, B = pS, pB
			rowsEnd = pos + pLen
			col, row = pCol, 0
		end

		-- header field of this byte (structured, outside regions)
		local hf, hkey = 0, 0
		if structured and not inRows then
			const fi = pos - fstart
			if ps == ST_COUNT then
				hf = 9 + fi
			elseif ps == ST_NAMELEN then
				hf = 11
			elseif ps == ST_NAME then
				hf = 12
			elseif ps == ST_GEOM then
				hf = 13 + fi
			elseif ps == ST_PROPS then
				hf = 29 + fi
			elseif ps == ST_PALCNT then
				hf = 34 + fi
			end
			hkey = hf
			if hf == 12 then
				hkey = 40 + math.min(fi, 31)
			end
		end

		local c1, c2 = 0, 0
		if pos > 0 then
			c1 = buffer.readu8(buf, pos - 1)
		end
		if pos > 1 then
			c2 = buffer.readu8(buf, pos - 2)
		end
		-- a = left, u = above, ul = above-left, un = above-right (same channel), pc / pcu = the previous channel of the left / above pixel,
		-- chan = 1.. within a pixel, 0 for the filter byte. All of them are pixel values (filters undone).
		local chan, u, a, ul, un, pc, pcu = 0, 0, 0, 0, 0, 0, 0
		local filter = 0
		local wsel = 0 -- which mixer weight set
		if hf > 0 then
			-- header field: u / a = the same field in the previous layer / the one before
			chan = hf
			u = prev1[hkey + 1]
			a = prev2[hkey + 1]
			wsel = 9
		elseif inRows then
			if col > 0 then
				chan = (col - 1) % B + 1
				if not isPal then
					filter = buffer.readu8(buf, pos - col)
				end
			end
			if isPal then
				wsel = 9 + chan -- palette entries: u = two entries back
				if col > 2 * B then
					u = buffer.readu8(buf, pos - 2 * B)
				end
			else
				wsel = chan
			end
			if row >= 1 then
				u = buffer.readu8(buf, pos - S)
				if chan > 1 then
					pcu = buffer.readu8(buf, pos - S - 1)
				end
			end
			if col > B then
				a = buffer.readu8(buf, pos - B)
				if row >= 1 then
					ul = buffer.readu8(buf, pos - S - B)
				end
				if chan > 1 then
					pc = buffer.readu8(buf, pos - B - 1)
				end
			end
			if row >= 1 and col >= 1 and col + B <= S - 1 then
				un = buffer.readu8(buf, pos - S + B)
			end
		end
		-- predictors: gradient, Paeth (also the row filter's predictor), left corrected by the previous channel, above corrected by it
		local grad = a + u - ul
		const pa = math.abs(grad - a)
		const pb = math.abs(grad - u)
		const pcl = math.abs(grad - ul)
		local paeth = ul
		if pa <= pb and pa <= pcl then
			paeth = a
		elseif pb <= pcl then
			paeth = u
		end
		grad = math.clamp(grad, 0, 255)
		const inter = math.clamp(a + c1 - pc, 0, 255)
		const inter2 = math.clamp(u + c1 - pcu, 0, 255)
		-- what the row's filter subtracted from this byte (0 for the filter byte itself, bytes outside rows and unknown filters)
		local pred = 0
		if filter == 1 then
			pred = a
		elseif filter == 2 then
			pred = u
		elseif filter == 3 then
			pred = (a + u) // 2
		elseif filter == 4 then
			pred = paeth
		end
		base[1] = (c1 + chan * 256) * 256
		base[2] = ((c1 + c2 * 256) * 2654435 // 1024 % slots) * 256
		base[3] = ((c1 + u * 256 + chan * 65536) * 2654435 // 1024 % slots) * 256
		base[4] = ((ul + u * 256 + un * 65536) * 2654435 // 1024 % slots) * 256
		base[5] = ((a + u * 256 + ul * 65536) * 2654435 // 1024 % slots) * 256
		base[6] = ((inter2 + chan * 256) * 2654435 // 1024 % slots) * 256
		base[7] = ((grad + chan * 256) * 2654435 // 1024 % slots) * 256
		base[8] = ((inter + chan * 256) * 2654435 // 1024 % slots) * 256
		base[9] = ((paeth + chan * 256) * 2654435 // 1024 % slots) * 256

		local predicted = -1 -- the byte the match model expects, or -1
		if mlen > 0 then
			predicted = buffer.readu8(buf, mptr)
		end
		local bucket = mlen
		if mlen >= 16 then
			bucket = math.min(16 + (mlen - 16) // 16, 31)
		end

		local byte = 0 -- the symbol being coded (encoder)
		if encode then
			byte = (buffer.readu8(src, pos) + pred) % 256
		end
		local c0 = 1
		for k = 7, 0, -1 do
			for m = 1, NMODEL do
				const i = base[m] + c0
				idx[m] = i
				const v = buffer.readu32(tabs[m], i * 4)
				old[m] = v
				st[m] = STRETCH[bit32.bxor(bit32.rshift(v, 10), 0x200000) // 1024 + 1]
			end
			local expected = -1
			local mset = 0
			st[NMODEL + 1] = 0
			if predicted >= 0 and bit32.rshift(bit32.bor(predicted, 256), k + 1) == c0 then
				expected = bit32.band(bit32.rshift(predicted, k), 1)
				const s = STRETCH[bit32.bxor(bit32.rshift(mcnt[bucket + 1], 10), 0x200000) // 1024 + 1]
				if expected == 1 then
					st[NMODEL + 1] = s
				else
					st[NMODEL + 1] = -s
				end
				if mlen < 16 then
					mset = 1
				else
					mset = 2
				end
			end
			const wb = ((mset * WSEL + wsel) * 256 + c0) * NIN
			local dot = 0
			for i = 1, NIN do
				dot += weights[wb + i] * st[i]
			end
			local d = dot // 65536
			if d > 2048 then
				d = 2048
			elseif d < -2048 then
				d = -2048
			end
			local p = SQUASH[d + 2049]
			if p < 1 then
				p = 1
			elseif p > 4095 then
				p = 4095
			end

			-- arithmetic coder: p = P(bit = 1) in 1/4096
			const xmid = x1 + ((x2 - x1) // 4096) * p
			local bit = 0
			if encode then
				bit = bit32.band(bit32.rshift(byte, k), 1)
			elseif x <= xmid then
				bit = 1
			end
			if bit == 1 then
				x2 = xmid
			else
				x1 = xmid + 1
			end
			while bit32.band(bit32.bxor(x1, x2), 0xFF000000) == 0 do
				if encode then
					if outPos >= outCap then
						const bigger = buffer.create(outCap * 2)
						buffer.copy(bigger, 0, out, 0, outPos)
						out = bigger
						outCap *= 2
					end
					buffer.writeu8(out, outPos, bit32.rshift(x2, 24))
					outPos += 1
				else
					local nextByte = 0
					if inPos < srcLen then
						nextByte = buffer.readu8(src, inPos)
					end
					x = bit32.bor(bit32.lshift(x, 8), nextByte)
					inPos += 1
				end
				x1 = bit32.lshift(x1, 8)
				x2 = bit32.bor(bit32.lshift(x2, 8), 255)
			end

			-- learn: mixer weights, then the counters
			const err = (bit * 4096 - p) * (LEARN + 200000 // (pos + 5000))
			for i = 1, NIN do
				weights[wb + i] += (st[i] * err + 0x8000) // 65536
			end
			for m = 1, NMODEL do
				const v = old[m]
				local count = bit32.band(v, 1023)
				local p22 = bit32.bxor(bit32.rshift(v, 10), 0x200000)
				p22 += (bit * 4194304 - p22) * REC[count + 1] // 65536
				if count < LIMIT then
					count += 1
				end
				buffer.writeu32(tabs[m], idx[m] * 4, bit32.lshift(bit32.bxor(p22, 0x200000), 10) + count)
			end
			if expected >= 0 then
				const v = mcnt[bucket + 1]
				local count = bit32.band(v, 1023)
				local p22 = bit32.bxor(bit32.rshift(v, 10), 0x200000)
				local hit = 0
				if bit == expected then
					hit = 1
				end
				p22 += (hit * 4194304 - p22) * REC[count + 1] // 65536
				if count < MATCH_LIMIT then
					count += 1
				end
				mcnt[bucket + 1] = bit32.lshift(bit32.bxor(p22, 0x200000), 10) + count
			end
			c0 = c0 * 2 + bit
		end

		const value = c0 - 256
		buffer.writeu8(buf, pos, value)
		if not encode then
			buffer.writeu8(out, pos, (value - pred) % 256)
		end

		-- match model: follow the current match or look for a new one
		if mlen > 0 and buffer.readu8(buf, mptr) == value then
			if mlen < 65535 then
				mlen += 1
			end
			mptr += 1
		else
			mlen = 0
		end
		if pos >= MIN_MATCH - 1 then
			const c3 = buffer.readu8(buf, pos - 3)
			const c4 = buffer.readu8(buf, pos - 4)
			const h = ((value + c1 * 256 + c2 * 65536) * 2654435 + (c3 + c4 * 256) * 7919) // 256 % htSize
			if mlen == 0 then
				const candidate = buffer.readu32(ht, h * 4)
				if candidate > 0 then
					local l = 0
					while l < 32 and candidate - 1 - l >= 0 and buffer.readu8(buf, candidate - 1 - l) == buffer.readu8(buf, pos - l) do
						l += 1
					end
					if l >= 1 then
						mlen = l
						mptr = candidate
					end
				end
			end
			buffer.writeu32(ht, h * 4, pos + 1)
		end

		-- body parser: what comes after this byte?
		if structured then
			if hf > 0 then
				cur[hkey + 1] = value
			end
			if ps == ST_COUNT then
				if pos - fstart == 1 then
					layersLeft = buffer.readu8(buf, pos - 1) + value * 256
					fstart = pos + 1
					if layersLeft == 0 then
						ps = ST_PLAIN
					elseif hasMeta then
						ps = ST_MCOUNT
					else
						ps = ST_NAMELEN
					end
				end
			elseif ps == ST_MCOUNT then
				if pos - fstart == 1 then
					entries = buffer.readu8(buf, pos - 1) + value * 256
					fstart = pos + 1
					if entries == 0 then
						ps = ST_NAMELEN
					else
						ps = ST_MKLEN
					end
				end
			elseif ps == ST_MKLEN then
				fstart = pos + 1
				if value > 0 then
					ps = ST_MKEY
					psLeft = value
				else
					ps = ST_MVLEN
				end
			elseif ps == ST_MKEY then
				psLeft -= 1
				if psLeft == 0 then
					ps = ST_MVLEN
					fstart = pos + 1
				end
			elseif ps == ST_MVLEN then
				if pos - fstart == 1 then
					const vlen = buffer.readu8(buf, pos - 1) + value * 256
					fstart = pos + 1
					if vlen > 0 then
						ps = ST_MVAL
						psLeft = vlen
					else
						entries -= 1
						if entries > 0 then
							ps = ST_MKLEN
						else
							ps = ST_NAMELEN
						end
					end
				end
			elseif ps == ST_MVAL then
				psLeft -= 1
				if psLeft == 0 then
					fstart = pos + 1
					entries -= 1
					if entries > 0 then
						ps = ST_MKLEN
					else
						ps = ST_NAMELEN
					end
				end
			elseif ps == ST_NAMELEN then
				fstart = pos + 1
				psLeft = value
				if value > 0 then
					ps = ST_NAME
				else
					ps = ST_GEOM
				end
			elseif ps == ST_NAME then
				psLeft -= 1
				if psLeft == 0 then
					ps = ST_GEOM
					fstart = pos + 1
				end
			elseif ps == ST_GEOM then
				if pos - fstart == 15 then
					gw = buffer.readu32(buf, pos - 7)
					gh = buffer.readu32(buf, pos - 3)
					ps = ST_PROPS
					fstart = pos + 1
				end
			elseif ps == ST_PROPS then
				if pos - fstart == 4 then
					modeV = buffer.readu8(buf, pos - 1)
					depthV = value
					fstart = pos + 1
					if depthV == 0 then
						layerDone(pos)
					elseif modeV == 4 then
						ps = ST_PALCNT
					else
						beginRows(pos)
					end
				end
			elseif ps == ST_PALCNT then
				if pos - fstart == 1 then
					const count = buffer.readu8(buf, pos - 1) + value * 256
					if count == 0 then
						beginRows(pos)
					elseif pos + 1 + count * 4 + gh <= n then
						ps = ST_PAL
						nextStart = pos + 1
						pS, pB, pLen, pCol, pPal = count * 4 + 1, 4, count * 4, 1, true
					else
						ps = ST_PLAIN
					end
				end
			elseif ps == ST_PAL then
				if pos + 1 >= rowsEnd then
					beginRows(pos)
				end
			elseif ps == ST_ROWS then
				if pos + 1 >= rowsEnd then
					layerDone(pos)
				end
			end
		end
	end

	if encode then
		-- one byte ends the stream: the decoder reads zeros after it, and (top byte of x1 + 1) followed by zeros lies inside (x1, x2];
		-- nothing is needed when x1 is 0. Zero bytes at the very end are left out too, for the same reason.
		if x1 > 0 then
			if outPos >= outCap then
				const bigger = buffer.create(outCap * 2)
				buffer.copy(bigger, 0, out, 0, outPos)
				out = bigger
				outCap *= 2
			end
			buffer.writeu8(out, outPos, bit32.rshift(x1, 24) + 1)
			outPos += 1
		end
		while outPos > 0 and buffer.readu8(out, outPos - 1) == 0 do
			outPos -= 1
		end
		return out, outPos
	end
	return out, n
end

-- ---------------------------------------------------------------------------------------------------------------------
-- public
-- ---------------------------------------------------------------------------------------------------------------------

function ac.compress(raw: buffer, hints: Hints?): buffer
	const n = buffer.len(raw)
	local profile = 2
	local regions: { Region } = {}
	if hints and hints.bob then
		profile = 3
		if hints.bob.metadata then
			profile = 4
		end
	elseif hints then
		regions = cleanRegions(hints.regions, n)
	end
	const head: { number } = { profile }
	if profile == 2 then
		pushVarint(head, #regions)
		for _, r in regions do
			pushVarint(head, r.start)
			pushVarint(head, r.stride)
			pushVarint(head, r.rows)
			table.insert(head, r.bpp)
		end
	end
	const coded, codedLen = run(true, raw, 0, n, regions, profile >= 3, profile == 4)
	const result = buffer.create(#head + codedLen)
	for i, byte in head do
		buffer.writeu8(result, i - 1, byte)
	end
	buffer.copy(result, #head, coded, 0, codedLen)
	return result
end

function ac.decompress(stored: buffer, rawSize: number): buffer
	const len = buffer.len(stored)
	if len >= 1 and buffer.readu8(stored, 0) == 1 then
		fail("the file was written by an earlier, incompatible version of the ac codec (profile 1); encode it again")
	end
	local profile = 0
	if len >= 1 then
		profile = buffer.readu8(stored, 0)
	end
	if profile < 2 or profile > 4 then
		fail("unknown profile (not data written by ac.compress)")
	end
	local pos = 1
	const regions: { Region } = {}
	if profile == 2 then
		local count = 0
		count, pos = readVarint(stored, pos, len)
		if count > 65536 then
			fail("damaged header")
		end
		local minStart = 0
		for _ = 1, count do
			local start, stride, rows = 0, 0, 0
			start, pos = readVarint(stored, pos, len)
			stride, pos = readVarint(stored, pos, len)
			rows, pos = readVarint(stored, pos, len)
			if pos >= len then
				fail("damaged header")
			end
			const bpp = buffer.readu8(stored, pos)
			pos += 1
			if start < minStart or stride < 2 or rows < 1 or bpp < 1 or bpp > 8 or start + rows * stride > rawSize then
				fail("damaged header (bad row region)")
			end
			table.insert(regions, { start = start, stride = stride, rows = rows, bpp = bpp })
			minStart = start + rows * stride
		end
	end
	const body = run(false, stored, pos, rawSize, regions, profile >= 3, profile == 4)
	return body
end

return ac
