--!strict
-- rbxm/binary/writer.luau - Growable little-endian buffer writer.
-- Always call Writer.ensure() BEFORE caching w.buf: growing replaces it.

export type Writer = {
	buf: buffer,
	pos: number,
}

local Writer = {}

function Writer.new(capacity: number?): Writer
	return { buf = buffer.create(capacity or 256), pos = 0 }
end

function Writer.ensure(w: Writer, n: number)
	local need = w.pos + n
	local cap = buffer.len(w.buf)
	if need > cap then
		local grown = buffer.create(math.max(cap * 2, need))
		buffer.copy(grown, 0, w.buf, 0, w.pos)
		w.buf = grown
	end
end

function Writer.u8(w: Writer, v: number)
	Writer.ensure(w, 1)
	buffer.writeu8(w.buf, w.pos, v)
	w.pos += 1
end

function Writer.i16(w: Writer, v: number)
	Writer.ensure(w, 2)
	buffer.writei16(w.buf, w.pos, v)
	w.pos += 2
end

function Writer.u16(w: Writer, v: number)
	Writer.ensure(w, 2)
	buffer.writeu16(w.buf, w.pos, v)
	w.pos += 2
end

function Writer.u32(w: Writer, v: number)
	Writer.ensure(w, 4)
	buffer.writeu32(w.buf, w.pos, v)
	w.pos += 4
end

function Writer.i32(w: Writer, v: number)
	Writer.ensure(w, 4)
	buffer.writei32(w.buf, w.pos, v)
	w.pos += 4
end

function Writer.f32(w: Writer, v: number)
	Writer.ensure(w, 4)
	buffer.writef32(w.buf, w.pos, v)
	w.pos += 4
end

function Writer.f64(w: Writer, v: number)
	Writer.ensure(w, 8)
	buffer.writef64(w.buf, w.pos, v)
	w.pos += 8
end

function Writer.bytes(w: Writer, s: string)
	Writer.ensure(w, #s)
	buffer.writestring(w.buf, w.pos, s)
	w.pos += #s
end

-- u32 length + bytes (Roblox's "String").
function Writer.string(w: Writer, s: string)
	Writer.u32(w, #s)
	Writer.bytes(w, s)
end

-- Copies n bytes of another buffer in.
function Writer.append(w: Writer, src: buffer, srcOffset: number, n: number)
	Writer.ensure(w, n)
	buffer.copy(w.buf, w.pos, src, srcOffset, n)
	w.pos += n
end

-- Exactly the bytes written so far, as a fresh buffer.
function Writer.finish(w: Writer): buffer
	local out = buffer.create(w.pos)
	buffer.copy(out, 0, w.buf, 0, w.pos)
	return out
end

return Writer
