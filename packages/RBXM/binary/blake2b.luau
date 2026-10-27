--!strict
-- rbxm/binary/blake2b.luau - BLAKE2b with a 16-byte digest (RFC 7693, no key,
-- no salt), the hash Roblox uses in the HASH chunk.
--
-- Luau numbers are doubles, so every 64-bit word is kept as two 32-bit halves
-- (hi, lo) in parallel arrays. That makes it slow compared to a native hash -
-- fine for a few scripts, noticeable for tens of megabytes of bytecode.

local TWO32 = 4294967296

local bxor = bit32.bxor
local bor = bit32.bor
local lshift = bit32.lshift
local rshift = bit32.rshift

local IV_HI: { number } = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
local IV_LO: { number } = { 0xf3bcc908, 0x84caa73b, 0xfe94f82b, 0x5f1d36f1, 0xade682d1, 0x2b3e6c1f, 0xfb41bd6b, 0x137e2179 }

-- Message word order per round (1-based); rounds 11 and 12 reuse rows 1 and 2.
local SIGMA: { { number } } = {
	{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 },
	{ 15, 11, 5, 9, 10, 16, 14, 7, 2, 13, 1, 3, 12, 8, 6, 4 },
	{ 12, 9, 13, 1, 6, 3, 16, 14, 11, 15, 4, 7, 8, 2, 10, 5 },
	{ 8, 10, 4, 2, 14, 13, 12, 15, 3, 7, 6, 11, 5, 1, 16, 9 },
	{ 10, 1, 6, 8, 3, 5, 11, 16, 15, 2, 12, 13, 7, 9, 4, 14 },
	{ 3, 13, 7, 11, 1, 12, 9, 4, 5, 14, 8, 6, 16, 15, 2, 10 },
	{ 13, 6, 2, 16, 15, 14, 5, 11, 1, 8, 7, 4, 10, 3, 9, 12 },
	{ 14, 12, 8, 15, 13, 2, 4, 10, 6, 1, 16, 5, 9, 7, 3, 11 },
	{ 7, 16, 15, 10, 12, 4, 1, 9, 13, 3, 14, 8, 2, 5, 11, 6 },
	{ 11, 3, 9, 5, 8, 7, 2, 6, 16, 12, 10, 15, 4, 13, 14, 1 },
}

-- Scratch state, reused between calls (the module is not re-entrant, which Luau never needs).
local hh: { number } = table.create(8, 0)
local hl: { number } = table.create(8, 0)
local vh: { number } = table.create(16, 0)
local vl: { number } = table.create(16, 0)
local mh: { number } = table.create(16, 0)
local ml: { number } = table.create(16, 0)
local tail = buffer.create(128)

-- The mixing function G on words a, b, c, d of the work vector, with message words x and y.
local function mix(a: number, b: number, c: number, d: number, xh: number, xl: number, yh: number, yl: number)
	local ah, al, bh, bl = vh[a], vl[a], vh[b], vl[b]
	local ch, cl, dh, dl = vh[c], vl[c], vh[d], vl[d]

	-- a = a + b + x
	local l = al + bl + xl
	ah = (ah + bh + xh + l // TWO32) % TWO32
	al = l % TWO32
	-- d = rotr32(d ^ a): swapping the halves
	local th, tl = bxor(dh, ah), bxor(dl, al)
	dh, dl = tl, th
	-- c = c + d
	l = cl + dl
	ch = (ch + dh + l // TWO32) % TWO32
	cl = l % TWO32
	-- b = rotr24(b ^ c)
	th, tl = bxor(bh, ch), bxor(bl, cl)
	bh = bor(rshift(th, 24), lshift(tl, 8))
	bl = bor(rshift(tl, 24), lshift(th, 8))
	-- a = a + b + y
	l = al + bl + yl
	ah = (ah + bh + yh + l // TWO32) % TWO32
	al = l % TWO32
	-- d = rotr16(d ^ a)
	th, tl = bxor(dh, ah), bxor(dl, al)
	dh = bor(rshift(th, 16), lshift(tl, 16))
	dl = bor(rshift(tl, 16), lshift(th, 16))
	-- c = c + d
	l = cl + dl
	ch = (ch + dh + l // TWO32) % TWO32
	cl = l % TWO32
	-- b = rotr63(b ^ c), i.e. rotate left by one
	th, tl = bxor(bh, ch), bxor(bl, cl)
	bh = bor(lshift(th, 1), rshift(tl, 31))
	bl = bor(lshift(tl, 1), rshift(th, 31))

	vh[a], vl[a], vh[b], vl[b] = ah, al, bh, bl
	vh[c], vl[c], vh[d], vl[d] = ch, cl, dh, dl
end

local Blake2b = {}

-- 16-byte digest of `data`, as a raw 16-character string.
function Blake2b.digest128(data: string): string
	local src = buffer.fromstring(data)
	local total = buffer.len(src)

	for i = 1, 8 do
		hh[i] = IV_HI[i]
		hl[i] = IV_LO[i]
	end
	hl[1] = bxor(hl[1], 0x01010010) -- parameter block: digest length 16, fanout 1, depth 1

	local pos = 0
	while true do
		local remaining = total - pos
		local last = remaining <= 128
		local size = if last then remaining else 128

		-- the final block is zero-padded
		local block = src
		local base = pos
		if size < 128 then
			buffer.fill(tail, 0, 0, 128)
			if size > 0 then
				buffer.copy(tail, 0, src, pos, size)
			end
			block = tail
			base = 0
		end
		for i = 1, 16 do
			local at = base + (i - 1) * 8
			ml[i] = buffer.readu32(block, at)
			mh[i] = buffer.readu32(block, at + 4)
		end

		local counter = pos + size -- bytes hashed so far, including this block
		for i = 1, 8 do
			vh[i], vl[i] = hh[i], hl[i]
			vh[i + 8], vl[i + 8] = IV_HI[i], IV_LO[i]
		end
		vl[13] = bxor(vl[13], counter % TWO32)
		vh[13] = bxor(vh[13], counter // TWO32 % TWO32)
		if last then
			vh[15] = bxor(vh[15], 0xFFFFFFFF)
			vl[15] = bxor(vl[15], 0xFFFFFFFF)
		end

		for round = 1, 12 do
			local s = SIGMA[(round - 1) % 10 + 1]
			mix(1, 5, 9, 13, mh[s[1]], ml[s[1]], mh[s[2]], ml[s[2]])
			mix(2, 6, 10, 14, mh[s[3]], ml[s[3]], mh[s[4]], ml[s[4]])
			mix(3, 7, 11, 15, mh[s[5]], ml[s[5]], mh[s[6]], ml[s[6]])
			mix(4, 8, 12, 16, mh[s[7]], ml[s[7]], mh[s[8]], ml[s[8]])
			mix(1, 6, 11, 16, mh[s[9]], ml[s[9]], mh[s[10]], ml[s[10]])
			mix(2, 7, 12, 13, mh[s[11]], ml[s[11]], mh[s[12]], ml[s[12]])
			mix(3, 8, 9, 14, mh[s[13]], ml[s[13]], mh[s[14]], ml[s[14]])
			mix(4, 5, 10, 15, mh[s[15]], ml[s[15]], mh[s[16]], ml[s[16]])
		end

		for i = 1, 8 do
			hh[i] = bxor(bxor(hh[i], vh[i]), vh[i + 8])
			hl[i] = bxor(bxor(hl[i], vl[i]), vl[i + 8])
		end

		pos += size
		if last then
			break
		end
	end

	-- first two words, little-endian
	local out = buffer.create(16)
	buffer.writeu32(out, 0, hl[1])
	buffer.writeu32(out, 4, hh[1])
	buffer.writeu32(out, 8, hl[2])
	buffer.writeu32(out, 12, hh[2])
	return buffer.tostring(out)
end

return Blake2b
