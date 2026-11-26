--!strict
-- mesh/binary/io.luau - Low-level helpers shared by every binary codec:
-- bounds checks, 64-bit values, C strings and the bone-name table.

local function clamp(x: number, lo: number, hi: number): number
	if x < lo then
		return lo
	elseif x > hi then
		return hi
	end
	return x
end

local function toI8(x: number): number
	return clamp(math.round(x), -128, 127)
end

local function toU8(x: number): number
	return clamp(math.round(x), 0, 255)
end

local function need(size: number, offset: number, count: number, what: string)
	if offset + count > size then
		error(`Mesh.decompile: truncated file - {what} needs {count} bytes at offset {offset}, file is {size}`)
	end
end

local function readU64(buf: buffer, o: number): number
	return buffer.readu32(buf, o) + buffer.readu32(buf, o + 4) * 4294967296
end

local function writeU64(buf: buffer, o: number, value: number)
	local lo = value % 4294967296
	buffer.writeu32(buf, o, lo)
	buffer.writeu32(buf, o + 4, (value - lo) / 4294967296)
end

local function readCString(buf: buffer, start: number, limit: number): string
	if start >= limit then
		return ""
	end
	local stop = start
	while stop < limit and buffer.readu8(buf, stop) ~= 0 do
		stop += 1
	end
	return buffer.readstring(buf, start, stop - start)
end

local function splitCStrings(buf: buffer, start: number, len: number): { string }
	local out: { string } = {}
	local s = start
	local limit = start + len
	while s < limit do
		local e = s
		while e < limit and buffer.readu8(buf, e) ~= 0 do
			e += 1
		end
		table.insert(out, buffer.readstring(buf, s, e - s))
		s = e + 1
	end
	return out
end

local function joinCStrings(list: { string }): string
	local parts: { string } = {}
	for _, s in list do
		table.insert(parts, s)
		table.insert(parts, "\0")
	end
	return table.concat(parts)
end

export type NameTable = {
	text: string, -- deduplicated, NUL-terminated names
	offsets: { number }, -- per input name: byte offset into `text` (= FileMeshBone.boneNameIndex)
}

local function buildNameTable(names: { string }): NameTable
	local parts: { string } = {}
	local seen: { [string]: number } = {}
	local offsets: { number } = table.create(#names)
	local size = 0
	for i, name in names do
		local off = seen[name]
		if off == nil then
			off = size
			seen[name] = size
			table.insert(parts, name)
			table.insert(parts, "\0")
			size += #name + 1
		end
		offsets[i] = off :: number
	end
	return { text = table.concat(parts), offsets = offsets }
end

return {
	clamp = clamp,
	toI8 = toI8,
	toU8 = toU8,
	need = need,
	readU64 = readU64,
	writeU64 = writeU64,
	readCString = readCString,
	splitCStrings = splitCStrings,
	joinCStrings = joinCStrings,
	buildNameTable = buildNameTable,
}
