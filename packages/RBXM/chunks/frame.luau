--!strict
-- rbxm/chunks/frame.luau - The 32-byte file header and the 16-byte chunk
-- framing (name, compressed size, uncompressed size, reserved), including
-- (de)compression of chunk bodies: LZ4 blocks or Zstandard frames when
-- reading, LZ4 when writing.

local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Lz4 = require("../binary/lz4")
local Zstd = require("../binary/zstd")

export type FileHeader = {
	classCount: number,
	instanceCount: number,
}

export type Chunk = {
	name: string,
	-- Decompressed body.
	data: buffer,
}

local MAGIC = "<roblox!"
local SIGNATURE = "\137\255\r\n\26\n"

local Frame = {}

function Frame.readHeader(r: Reader.Reader): FileHeader
	local magic = Reader.bytes(r, 8)
	if magic ~= MAGIC then
		error("rbxm: not a binary Roblox file (the '<roblox!' magic number is missing; XML files aren't supported)")
	end
	if Reader.bytes(r, 6) ~= SIGNATURE then
		error("rbxm: corrupt file signature (was the file transferred in text mode?)")
	end
	local version = Reader.u16(r)
	if version ~= 0 then
		error(`rbxm: unsupported binary format version {version} (expected 0)`)
	end
	local classCount = Reader.i32(r)
	local instanceCount = Reader.i32(r)
	Reader.skip(r, 8) -- reserved
	return { classCount = classCount, instanceCount = instanceCount }
end

function Frame.writeHeader(w: Writer.Writer, classCount: number, instanceCount: number)
	Writer.bytes(w, MAGIC)
	Writer.bytes(w, SIGNATURE)
	Writer.u16(w, 0)
	Writer.i32(w, classCount)
	Writer.i32(w, instanceCount)
	Writer.bytes(w, string.rep("\0", 8))
end

function Frame.readChunk(r: Reader.Reader): Chunk
	local rawName = Reader.bytes(r, 4)
	local compressedSize = Reader.u32(r)
	local size = Reader.u32(r)
	Reader.skip(r, 4) -- reserved

	local nul = string.find(rawName, "\0", 1, true)
	local name = if nul then string.sub(rawName, 1, nul - 1) else rawName
	local data: buffer

	if compressedSize == 0 then
		Reader.need(r, size)
		data = buffer.create(size)
		buffer.copy(data, 0, r.buf, r.pos, size)
		r.pos += size
	else
		Reader.need(r, compressedSize)
		-- Zstandard chunks start with the frame magic 28 B5 2F FD; LZ4 chunks have no header at all.
		if compressedSize >= 4 and buffer.readu32(r.buf, r.pos) == Zstd.MAGIC then
			data = Zstd.decompress(r.buf, r.pos, r.pos + compressedSize, size)
		else
			data = Lz4.decompress(r.buf, r.pos, r.pos + compressedSize, size)
		end
		r.pos += compressedSize
	end

	return { name = name, data = data }
end

-- compress: try LZ4 and keep it when it's smaller. END is never compressed.
function Frame.writeChunk(w: Writer.Writer, name: string, body: buffer, compress: boolean)
	local size = buffer.len(body)
	Writer.bytes(w, name .. string.rep("\0", 4 - #name))

	if compress and name ~= "END" and size > 0 then
		local packed = Lz4.compress(body, size)
		local packedSize = buffer.len(packed)
		if packedSize < size then
			Writer.u32(w, packedSize)
			Writer.u32(w, size)
			Writer.u32(w, 0)
			Writer.append(w, packed, 0, packedSize)
			return
		end
	end

	Writer.u32(w, 0) -- stored raw
	Writer.u32(w, size)
	Writer.u32(w, 0)
	Writer.append(w, body, 0, size)
end

return Frame
