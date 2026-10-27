--!strict
-- rbxm/props/compound.luau - Types whose values are written one after the
-- other (no component arrays): Faces, Axes, NumberSequence, ColorSequence,
-- NumberRange, PhysicalProperties, Font, UniqueId.

local Types = require("../types")
local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Interleave = require("../binary/interleave")
local Codec = require("./codec")

local mismatch = Codec.mismatch

type Value = Types.Value
type ReadContext = Codec.ReadContext
type WriteContext = Codec.WriteContext

-- Faces: one byte, low 6 bits = Front, Bottom, Left, Back, Top, Right.
local Faces: Codec.Codec = {
	id = 0x09,
	name = "Faces",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local b = Reader.u8(r)
			out[i] = {
				type = "Faces",
				front = bit32.btest(b, 1),
				bottom = bit32.btest(b, 2),
				left = bit32.btest(b, 4),
				back = bit32.btest(b, 8),
				top = bit32.btest(b, 16),
				right = bit32.btest(b, 32),
			}
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "Faces" then
				error(mismatch("Faces", v))
			end
			local b = 0
			b += if v.front then 1 else 0
			b += if v.bottom then 2 else 0
			b += if v.left then 4 else 0
			b += if v.back then 8 else 0
			b += if v.top then 16 else 0
			b += if v.right then 32 else 0
			Writer.u8(w, b)
		end
	end,
}

-- Axes: one byte, low 3 bits = X, Y, Z.
local Axes: Codec.Codec = {
	id = 0x0a,
	name = "Axes",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local b = Reader.u8(r)
			out[i] = { type = "Axes", x = bit32.btest(b, 1), y = bit32.btest(b, 2), z = bit32.btest(b, 4) }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "Axes" then
				error(mismatch("Axes", v))
			end
			Writer.u8(w, (if v.x then 1 else 0) + (if v.y then 2 else 0) + (if v.z then 4 else 0))
		end
	end,
}

-- NumberSequence: u32 keypoint count, then (time, value, envelope) f32 each.
local NumberSequence: Codec.Codec = {
	id = 0x15,
	name = "NumberSequence",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local n = Reader.u32(r)
			local keypoints: { Types.NumberSequenceKeypoint } = table.create(n)
			for k = 1, n do
				local time, value, envelope = Reader.f32(r), Reader.f32(r), Reader.f32(r)
				keypoints[k] = { time = time, value = value, envelope = envelope }
			end
			out[i] = { type = "NumberSequence", keypoints = keypoints }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "NumberSequence" then
				error(mismatch("NumberSequence", v))
			end
			Writer.u32(w, #v.keypoints)
			for _, k in v.keypoints do
				Writer.f32(w, k.time)
				Writer.f32(w, k.value)
				Writer.f32(w, k.envelope)
			end
		end
	end,
}

-- ColorSequence: u32 keypoint count, then (time, r, g, b, unused envelope) f32 each.
local ColorSequence: Codec.Codec = {
	id = 0x16,
	name = "ColorSequence",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local n = Reader.u32(r)
			local keypoints: { Types.ColorSequenceKeypoint } = table.create(n)
			for k = 1, n do
				local time, red, green, blue = Reader.f32(r), Reader.f32(r), Reader.f32(r), Reader.f32(r)
				Reader.f32(r) -- envelope, unused
				keypoints[k] = { time = time, r = red, g = green, b = blue }
			end
			out[i] = { type = "ColorSequence", keypoints = keypoints }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "ColorSequence" then
				error(mismatch("ColorSequence", v))
			end
			Writer.u32(w, #v.keypoints)
			for _, k in v.keypoints do
				Writer.f32(w, k.time)
				Writer.f32(w, k.r)
				Writer.f32(w, k.g)
				Writer.f32(w, k.b)
				Writer.f32(w, 0)
			end
		end
	end,
}

local NumberRange: Codec.Codec = {
	id = 0x17,
	name = "NumberRange",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local min, max = Reader.f32(r), Reader.f32(r)
			out[i] = { type = "NumberRange", min = min, max = max }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "NumberRange" then
				error(mismatch("NumberRange", v))
			end
			Writer.f32(w, v.min)
			Writer.f32(w, v.max)
		end
	end,
}

-- PhysicalProperties: flag byte (bit 0 = custom values follow, bit 1 =
-- AcousticAbsorption is among them), then Density, Friction, Elasticity,
-- FrictionWeight, ElasticityWeight [, AcousticAbsorption] as f32.
local PhysicalProperties: Codec.Codec = {
	id = 0x19,
	name = "PhysicalProperties",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local flags = Reader.u8(r)
			local custom = bit32.btest(flags, 1)
			local density, friction, elasticity, frictionWeight, elasticityWeight, absorption = 1, 0.5, 0.5, 1, 1, 1
			if custom then
				density, friction, elasticity = Reader.f32(r), Reader.f32(r), Reader.f32(r)
				frictionWeight, elasticityWeight = Reader.f32(r), Reader.f32(r)
				if bit32.btest(flags, 2) then
					absorption = Reader.f32(r)
				end
			end
			out[i] = {
				type = "PhysicalProperties",
				custom = custom,
				density = density, friction = friction, elasticity = elasticity,
				frictionWeight = frictionWeight, elasticityWeight = elasticityWeight,
				acousticAbsorption = absorption,
			}
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "PhysicalProperties" then
				error(mismatch("PhysicalProperties", v))
			end
			if not v.custom then
				Writer.u8(w, 0)
			else
				local hasAbsorption = v.acousticAbsorption ~= 1
				Writer.u8(w, if hasAbsorption then 3 else 1)
				Writer.f32(w, v.density)
				Writer.f32(w, v.friction)
				Writer.f32(w, v.elasticity)
				Writer.f32(w, v.frictionWeight)
				Writer.f32(w, v.elasticityWeight)
				if hasAbsorption then
					Writer.f32(w, v.acousticAbsorption)
				end
			end
		end
	end,
}

-- Font: Family (String), Weight (u16), Style (u8), CachedFaceId (String).
local Font: Codec.Codec = {
	id = 0x20,
	name = "Font",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			local family = Reader.string(r)
			local weight = Reader.u16(r)
			local style = Reader.u8(r)
			local cached = Reader.string(r)
			out[i] = { type = "Font", family = family, weight = weight, style = style, cachedFaceId = cached }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "Font" then
				error(mismatch("Font", v))
			end
			Writer.string(w, v.family)
			Writer.u16(w, v.weight)
			Writer.u8(w, v.style)
			Writer.string(w, v.cachedFaceId)
		end
	end,
}

-- UniqueId: Index (u32), Time (u32), Random (i64), all little-endian and
-- untransformed; the 16-byte records are byte-interleaved across the array.
local UniqueId: Codec.Codec = {
	id = 0x1f,
	name = "UniqueId",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local records = Interleave.readRecords(r, count, 16)
		local out: { Value } = table.create(count)
		for i, b in records do
			out[i] = {
				type = "UniqueId",
				index = b[1] + b[2] * 256 + b[3] * 65536 + b[4] * 16777216,
				time = b[5] + b[6] * 256 + b[7] * 65536 + b[8] * 16777216,
				randomLo = b[9] + b[10] * 256 + b[11] * 65536 + b[12] * 16777216,
				randomHi = b[13] + b[14] * 256 + b[15] * 65536 + b[16] * 16777216,
			}
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local records: { { number } } = table.create(#values)
		for i, v in values do
			if v.type ~= "UniqueId" then
				error(mismatch("UniqueId", v))
			end
			local rec: { number } = table.create(16)
			local fields = { v.index, v.time, v.randomLo, v.randomHi }
			for f = 1, 4 do
				local x = fields[f] % 4294967296
				for k = 0, 3 do
					rec[(f - 1) * 4 + k + 1] = x // 256 ^ k % 256
				end
			end
			records[i] = rec
		end
		Interleave.writeRecords(w, records, 16)
	end,
}

return {
	Faces = Faces,
	Axes = Axes,
	NumberSequence = NumberSequence,
	ColorSequence = ColorSequence,
	NumberRange = NumberRange,
	PhysicalProperties = PhysicalProperties,
	Font = Font,
	UniqueId = UniqueId,
}
