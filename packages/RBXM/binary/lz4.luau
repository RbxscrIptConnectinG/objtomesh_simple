--!strict
-- rbxm/binary/lz4.luau - LZ4 *block* format (no frame), as used by .rbxm /
-- .rbxl chunks. Greedy single-probe compressor; fully compatible decompressor.

local MIN_MATCH = 4
local LAST_LITERALS = 5 -- the last 5 bytes of a block are always literals
local MF_LIMIT = 12 -- the last match must start at least 12 bytes before the end
local MAX_OFFSET = 65535

local Lz4 = {}

-- Decompresses src[srcStart, srcEnd) into a new buffer of exactly dstSize bytes.
function Lz4.decompress(src: buffer, srcStart: number, srcEnd: number, dstSize: number): buffer
	local dst = buffer.create(dstSize)
	local sp, dp = srcStart, 0

	while sp < srcEnd do
		local token = buffer.readu8(src, sp)
		sp += 1

		local litLen = token // 16
		if litLen == 15 then
			local b = 255
			while b == 255 do
				if sp >= srcEnd then
					error("rbxm: LZ4 literal length runs past the end of the chunk")
				end
				b = buffer.readu8(src, sp)
				sp += 1
				litLen += b
			end
		end

		if sp + litLen > srcEnd or dp + litLen > dstSize then
			error("rbxm: LZ4 literals overflow the chunk")
		end
		buffer.copy(dst, dp, src, sp, litLen)
		sp += litLen
		dp += litLen

		if sp >= srcEnd then
			break -- the last sequence has no match part
		end

		if sp + 2 > srcEnd then
			error("rbxm: LZ4 match offset runs past the end of the chunk")
		end
		local offset = buffer.readu8(src, sp) + buffer.readu8(src, sp + 1) * 256
		sp += 2
		if offset == 0 or offset > dp then
			error("rbxm: LZ4 match offset is out of range")
		end

		local matchLen = token % 16
		if matchLen == 15 then
			local b = 255
			while b == 255 do
				if sp >= srcEnd then
					error("rbxm: LZ4 match length runs past the end of the chunk")
				end
				b = buffer.readu8(src, sp)
				sp += 1
				matchLen += b
			end
		end
		matchLen += MIN_MATCH

		if dp + matchLen > dstSize then
			error("rbxm: LZ4 match overflows the chunk")
		end
		local from = dp - offset
		if offset >= matchLen then
			buffer.copy(dst, dp, dst, from, matchLen)
		else
			-- overlapping copy: must run byte by byte so it can re-read its own output
			for k = 0, matchLen - 1 do
				buffer.writeu8(dst, dp + k, buffer.readu8(dst, from + k))
			end
		end
		dp += matchLen
	end

	if dp ~= dstSize then
		error(`rbxm: LZ4 produced {dp} bytes, the chunk header promised {dstSize}`)
	end
	return dst
end

-- Writes the "extra length" bytes for a 15+ length field.
local function writeLength(dst: buffer, dp: number, rest: number): number
	while rest >= 255 do
		buffer.writeu8(dst, dp, 255)
		dp += 1
		rest -= 255
	end
	buffer.writeu8(dst, dp, rest)
	return dp + 1
end

-- One sequence: literals src[litStart, litStart+litLen) then (optionally) a match.
-- matchLen == 0 means "last sequence, literals only".
local function emit(
	dst: buffer,
	dp: number,
	src: buffer,
	litStart: number,
	litLen: number,
	offset: number,
	matchLen: number
): number
	local ml = if matchLen > 0 then matchLen - MIN_MATCH else 0
	local token = math.min(litLen, 15) * 16 + (if matchLen > 0 then math.min(ml, 15) else 0)
	buffer.writeu8(dst, dp, token)
	dp += 1

	if litLen >= 15 then
		dp = writeLength(dst, dp, litLen - 15)
	end
	buffer.copy(dst, dp, src, litStart, litLen)
	dp += litLen

	if matchLen > 0 then
		buffer.writeu8(dst, dp, offset % 256)
		buffer.writeu8(dst, dp + 1, offset // 256)
		dp += 2
		if ml >= 15 then
			dp = writeLength(dst, dp, ml - 15)
		end
	end
	return dp
end

-- Compresses src[0, n) into a new buffer (trimmed to the compressed size).
function Lz4.compress(src: buffer, n: number): buffer
	local dst = buffer.create(n + n // 255 + 32)
	local dp = 0
	local anchor = 0
	local ip = 0

	if n > MF_LIMIT then
		local lastStart = n - MF_LIMIT
		local matchEnd = n - LAST_LITERALS
		local hashTable: { [number]: number } = {}

		while ip <= lastStart do
			local seq = buffer.readu32(src, ip)
			local h = ((seq * 40503) % 4294967296) // 1048576 -- top 12 bits
			local ref = hashTable[h]
			hashTable[h] = ip

			if ref ~= nil and ip - ref <= MAX_OFFSET and buffer.readu32(src, ref) == seq then
				local maxLen = matchEnd - ip
				local len = MIN_MATCH
				while len < maxLen and buffer.readu8(src, ref + len) == buffer.readu8(src, ip + len) do
					len += 1
				end
				dp = emit(dst, dp, src, anchor, ip - anchor, ip - ref, len)
				ip += len
				anchor = ip
			else
				ip += 1
			end
		end
	end

	dp = emit(dst, dp, src, anchor, n - anchor, 0, 0)

	local out = buffer.create(dp)
	buffer.copy(out, 0, dst, 0, dp)
	return out
end

return Lz4
