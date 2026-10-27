--!strict
-- rbxm/props/vector.luau - Struct types stored as parallel arrays of their
-- components: UDim, UDim2, Vector2, Vector3, Color3, Rect (interleaved
-- floats / ints), plus the raw-per-value Ray and Vector3int16 and the
-- byte-planar Color3uint8.

local Types = require("../types")
local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Interleave = require("../binary/interleave")
local Codec = require("./codec")

local mismatch = Codec.mismatch

type Value = Types.Value
type ReadContext = Codec.ReadContext
type WriteContext = Codec.WriteContext

local UDim: Codec.Codec = {
	id = 0x06,
	name = "UDim",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local scales = Interleave.readFloats(r, count)
		local offsets = Interleave.readI32s(r, count)
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "UDim", scale = scales[i], offset = offsets[i] }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local scales: { number } = table.create(#values)
		local offsets: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "UDim" then
				error(mismatch("UDim", v))
			end
			scales[i], offsets[i] = v.scale, v.offset
		end
		Interleave.writeFloats(w, scales)
		Interleave.writeI32s(w, offsets)
	end,
}

local UDim2: Codec.Codec = {
	id = 0x07,
	name = "UDim2",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local xs = Interleave.readFloats(r, count)
		local ys = Interleave.readFloats(r, count)
		local xo = Interleave.readI32s(r, count)
		local yo = Interleave.readI32s(r, count)
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "UDim2", xScale = xs[i], xOffset = xo[i], yScale = ys[i], yOffset = yo[i] }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local n = #values
		local xs: { number } = table.create(n)
		local ys: { number } = table.create(n)
		local xo: { number } = table.create(n)
		local yo: { number } = table.create(n)
		for i, v in values do
			if v.type ~= "UDim2" then
				error(mismatch("UDim2", v))
			end
			xs[i], ys[i], xo[i], yo[i] = v.xScale, v.yScale, v.xOffset, v.yOffset
		end
		Interleave.writeFloats(w, xs)
		Interleave.writeFloats(w, ys)
		Interleave.writeI32s(w, xo)
		Interleave.writeI32s(w, yo)
	end,
}

local Vector2: Codec.Codec = {
	id = 0x0d,
	name = "Vector2",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local xs = Interleave.readFloats(r, count)
		local ys = Interleave.readFloats(r, count)
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "Vector2", x = xs[i], y = ys[i] }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local xs: { number } = table.create(#values)
		local ys: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "Vector2" then
				error(mismatch("Vector2", v))
			end
			xs[i], ys[i] = v.x, v.y
		end
		Interleave.writeFloats(w, xs)
		Interleave.writeFloats(w, ys)
	end,
}

local Vector3: Codec.Codec = {
	id = 0x0e,
	name = "Vector3",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local xs = Interleave.readFloats(r, count)
		local ys = Interleave.readFloats(r, count)
		local zs = Interleave.readFloats(r, count)
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "Vector3", x = xs[i], y = ys[i], z = zs[i] }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local xs: { number } = table.create(#values)
		local ys: { number } = table.create(#values)
		local zs: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "Vector3" then
				error(mismatch("Vector3", v))
			end
			xs[i], ys[i], zs[i] = v.x, v.y, v.z
		end
		Interleave.writeFloats(w, xs)
		Interleave.writeFloats(w, ys)
		Interleave.writeFloats(w, zs)
	end,
}

local Color3: Codec.Codec = {
	id = 0x0c,
	name = "Color3",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local rs = Interleave.readFloats(r, count)
		local gs = Interleave.readFloats(r, count)
		local bs = Interleave.readFloats(r, count)
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "Color3", r = rs[i], g = gs[i], b = bs[i] }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local rs: { number } = table.create(#values)
		local gs: { number } = table.create(#values)
		local bs: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "Color3" then
				error(mismatch("Color3", v))
			end
			rs[i], gs[i], bs[i] = v.r, v.g, v.b
		end
		Interleave.writeFloats(w, rs)
		Interleave.writeFloats(w, gs)
		Interleave.writeFloats(w, bs)
	end,
}

local Rect: Codec.Codec = {
	id = 0x18,
	name = "Rect",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local x0 = Interleave.readFloats(r, count)
		local y0 = Interleave.readFloats(r, count)
		local x1 = Interleave.readFloats(r, count)
		local y1 = Interleave.readFloats(r, count)
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "Rect", minX = x0[i], minY = y0[i], maxX = x1[i], maxY = y1[i] }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local n = #values
		local x0: { number } = table.create(n)
		local y0: { number } = table.create(n)
		local x1: { number } = table.create(n)
		local y1: { number } = table.create(n)
		for i, v in values do
			if v.type ~= "Rect" then
				error(mismatch("Rect", v))
			end
			x0[i], y0[i], x1[i], y1[i] = v.minX, v.minY, v.maxX, v.maxY
		end
		Interleave.writeFloats(w, x0)
		Interleave.writeFloats(w, y0)
		Interleave.writeFloats(w, x1)
		Interleave.writeFloats(w, y1)
	end,
}

-- Ray: six plain little-endian floats per value (origin XYZ, direction XYZ).
local Ray: Codec.Codec = {
	id = 0x08,
	name = "Ray",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local ox, oy, oz = Reader.f32(r), Reader.f32(r), Reader.f32(r)
			local dx, dy, dz = Reader.f32(r), Reader.f32(r), Reader.f32(r)
			out[i] = {
				type = "Ray",
				origin = { x = ox, y = oy, z = oz },
				direction = { x = dx, y = dy, z = dz },
			}
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "Ray" then
				error(mismatch("Ray", v))
			end
			Writer.f32(w, v.origin.x)
			Writer.f32(w, v.origin.y)
			Writer.f32(w, v.origin.z)
			Writer.f32(w, v.direction.x)
			Writer.f32(w, v.direction.y)
			Writer.f32(w, v.direction.z)
		end
	end,
}

-- Vector3int16: three plain little-endian i16 per value.
local Vector3int16: Codec.Codec = {
	id = 0x14,
	name = "Vector3int16",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local x, y, z = Reader.i16(r), Reader.i16(r), Reader.i16(r)
			out[i] = { type = "Vector3int16", x = x, y = y, z = z }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "Vector3int16" then
				error(mismatch("Vector3int16", v))
			end
			Writer.i16(w, v.x)
			Writer.i16(w, v.y)
			Writer.i16(w, v.z)
		end
	end,
}

-- Color3uint8: all R bytes, then all G bytes, then all B bytes (no interleave).
local Color3uint8: Codec.Codec = {
	id = 0x1a,
	name = "Color3uint8",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local rs: { number } = table.create(count)
		local gs: { number } = table.create(count)
		local bs: { number } = table.create(count)
		for i = 1, count do
			rs[i] = Reader.u8(r)
		end
		for i = 1, count do
			gs[i] = Reader.u8(r)
		end
		for i = 1, count do
			bs[i] = Reader.u8(r)
		end
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "Color3uint8", r = rs[i], g = gs[i], b = bs[i] }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local items: { Types.Color3uint8Value } = table.create(#values)
		for i, v in values do
			if v.type ~= "Color3uint8" then
				error(mismatch("Color3uint8", v))
			end
			items[i] = v
		end
		for _, v in items do
			Writer.u8(w, math.clamp(math.round(v.r), 0, 255))
		end
		for _, v in items do
			Writer.u8(w, math.clamp(math.round(v.g), 0, 255))
		end
		for _, v in items do
			Writer.u8(w, math.clamp(math.round(v.b), 0, 255))
		end
	end,
}

return {
	UDim = UDim,
	UDim2 = UDim2,
	Vector2 = Vector2,
	Vector3 = Vector3,
	Color3 = Color3,
	Rect = Rect,
	Ray = Ray,
	Vector3int16 = Vector3int16,
	Color3uint8 = Color3uint8,
}
