--!strict
-- rbxm/binary/reader.luau - Bounds-checked little-endian cursor over a buffer.

export type Reader = {
	buf: buffer,
	pos: number,
	limit: number,
}

local Reader = {}

function Reader.new(buf: buffer, pos: number?, limit: number?): Reader
	return { buf = buf, pos = pos or 0, limit = limit or buffer.len(buf) }
end

function Reader.need(r: Reader, n: number)
	if r.pos + n > r.limit then
		error(`rbxm: unexpected end of data (needed {n} bytes at offset {r.pos}, limit is {r.limit})`)
	end
end

function Reader.remaining(r: Reader): number
	return r.limit - r.pos
end

function Reader.skip(r: Reader, n: number)
	Reader.need(r, n)
	r.pos += n
end

function Reader.u8(r: Reader): number
	Reader.need(r, 1)
	local v = buffer.readu8(r.buf, r.pos)
	r.pos += 1
	return v
end

function Reader.i16(r: Reader): number
	Reader.need(r, 2)
	local v = buffer.readi16(r.buf, r.pos)
	r.pos += 2
	return v
end

function Reader.u16(r: Reader): number
	Reader.need(r, 2)
	local v = buffer.readu16(r.buf, r.pos)
	r.pos += 2
	return v
end

function Reader.u32(r: Reader): number
	Reader.need(r, 4)
	local v = buffer.readu32(r.buf, r.pos)
	r.pos += 4
	return v
end

function Reader.i32(r: Reader): number
	Reader.need(r, 4)
	local v = buffer.readi32(r.buf, r.pos)
	r.pos += 4
	return v
end

function Reader.f32(r: Reader): number
	Reader.need(r, 4)
	local v = buffer.readf32(r.buf, r.pos)
	r.pos += 4
	return v
end

function Reader.f64(r: Reader): number
	Reader.need(r, 8)
	local v = buffer.readf64(r.buf, r.pos)
	r.pos += 8
	return v
end

-- n raw bytes as a Luau string.
function Reader.bytes(r: Reader, n: number): string
	Reader.need(r, n)
	local s = buffer.readstring(r.buf, r.pos, n)
	r.pos += n
	return s
end

-- u32 length followed by that many bytes (Roblox's "String").
function Reader.string(r: Reader): string
	return Reader.bytes(r, Reader.u32(r))
end

return Reader
