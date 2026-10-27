--!strict
-- rbxm/binary/md5.luau - MD5, used for the 16-byte hashes in the SSTR chunk.
-- (Studio ignores them when loading, but real files carry real hashes.)

local SHIFTS = {
	7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
	5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
	4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
	6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
}

local K: { number } = table.create(64)
for i = 0, 63 do
	K[i + 1] = math.floor(math.abs(math.sin(i + 1)) * 4294967296)
end

local TWO32 = 4294967296

-- Returns the 16 raw digest bytes as a string.
local function md5(message: string): string
	local len = #message
	local total = ((len + 8) // 64 + 1) * 64
	local data = buffer.create(total)
	buffer.writestring(data, 0, message)
	buffer.writeu8(data, len, 0x80)
	local bits = len * 8
	buffer.writeu32(data, total - 8, bits % TWO32)
	buffer.writeu32(data, total - 4, bits // TWO32)

	local a0, b0, c0, d0 = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476
	local M: { number } = table.create(16)

	for block = 0, total // 64 - 1 do
		for j = 0, 15 do
			M[j + 1] = buffer.readu32(data, block * 64 + j * 4)
		end

		local A, B, C, D = a0, b0, c0, d0
		for i = 0, 63 do
			local F: number
			local g: number
			if i < 16 then
				F = bit32.bor(bit32.band(B, C), bit32.band(bit32.bnot(B), D))
				g = i
			elseif i < 32 then
				F = bit32.bor(bit32.band(D, B), bit32.band(bit32.bnot(D), C))
				g = (5 * i + 1) % 16
			elseif i < 48 then
				F = bit32.bxor(B, bit32.bxor(C, D))
				g = (3 * i + 5) % 16
			else
				F = bit32.bxor(C, bit32.bor(B, bit32.bnot(D)))
				g = (7 * i) % 16
			end
			F = (F + A + K[i + 1] + M[g + 1]) % TWO32
			A = D
			D = C
			C = B
			B = (B + bit32.lrotate(F, SHIFTS[i + 1])) % TWO32
		end

		a0 = (a0 + A) % TWO32
		b0 = (b0 + B) % TWO32
		c0 = (c0 + C) % TWO32
		d0 = (d0 + D) % TWO32
	end

	local out = buffer.create(16)
	buffer.writeu32(out, 0, a0)
	buffer.writeu32(out, 4, b0)
	buffer.writeu32(out, 8, c0)
	buffer.writeu32(out, 12, d0)
	return buffer.tostring(out)
end

return md5
