--!strict
-- rbxm/props/scalar.luau - Single-number / string / blob types: String,
-- Bool, Int32, Float32, Float64, Enum, BrickColor, Int64, SharedString,
-- Bytecode.

local Types = require("../types")
local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Interleave = require("../binary/interleave")
local Codec = require("./codec")

local mismatch = Codec.mismatch

type Value = Types.Value
type ReadContext = Codec.ReadContext
type WriteContext = Codec.WriteContext

-- String and Bytecode share one encoding: u32 length + bytes, per value.
local function stringCodec(id: number, name: "String" | "Bytecode"): Codec.Codec
	return {
		id = id,
		name = name,
		read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
			local out: { Value } = table.create(count)
			for i = 1, count do
				local s = Reader.string(r)
				out[i] = if name == "String" then { type = "String", value = s } else { type = "Bytecode", value = s }
			end
			return out
		end,
		write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
			for _, v in values do
				if v.type == "String" or v.type == "Bytecode" then
					Writer.string(w, v.value)
				else
					error(mismatch(name, v))
				end
			end
		end,
	}
end

local Bool: Codec.Codec = {
	id = 0x02,
	name = "Bool",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "Bool", value = Reader.u8(r) ~= 0 }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "Bool" then
				error(mismatch("Bool", v))
			end
			Writer.u8(w, if v.value then 1 else 0)
		end
	end,
}

local Int32: Codec.Codec = {
	id = 0x03,
	name = "Int32",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local raw = Interleave.readI32s(r, count)
		local out: { Value } = table.create(count)
		for i, n in raw do
			out[i] = { type = "Int32", value = n }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local raw: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "Int32" then
				error(mismatch("Int32", v))
			end
			raw[i] = v.value
		end
		Interleave.writeI32s(w, raw)
	end,
}

local Float32: Codec.Codec = {
	id = 0x04,
	name = "Float32",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local raw = Interleave.readFloats(r, count)
		local out: { Value } = table.create(count)
		for i, n in raw do
			out[i] = { type = "Float32", value = n }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local raw: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "Float32" then
				error(mismatch("Float32", v))
			end
			raw[i] = v.value
		end
		Interleave.writeFloats(w, raw)
	end,
}

local Float64: Codec.Codec = {
	id = 0x05,
	name = "Float64",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local out: { Value } = table.create(count)
		for i = 1, count do
			out[i] = { type = "Float64", value = Reader.f64(r) }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		for _, v in values do
			if v.type ~= "Float64" then
				error(mismatch("Float64", v))
			end
			Writer.f64(w, v.value)
		end
	end,
}

local BrickColor: Codec.Codec = {
	id = 0x0b,
	name = "BrickColor",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local raw = Interleave.readU32s(r, count)
		local out: { Value } = table.create(count)
		for i, n in raw do
			out[i] = { type = "BrickColor", value = n }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local raw: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "BrickColor" then
				error(mismatch("BrickColor", v))
			end
			raw[i] = v.value
		end
		Interleave.writeU32s(w, raw)
	end,
}

local Enum: Codec.Codec = {
	id = 0x12,
	name = "Enum",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local raw = Interleave.readU32s(r, count)
		local out: { Value } = table.create(count)
		for i, n in raw do
			out[i] = { type = "Enum", value = n }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local raw: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "Enum" then
				error(mismatch("Enum", v))
			end
			raw[i] = v.value
		end
		Interleave.writeU32s(w, raw)
	end,
}

-- Int64 (0x1b) and SecurityCapabilities (0x21) share one layout: per value, 8
-- bytes, zigzag-transformed and byte-interleaved. SecurityCapabilities isn't
-- on the spec page - it's assumed to use Int64's layout. (Every value in the
-- sample file is 0, so only the 8-bytes-per-value size is confirmed.)
local function int64Codec(id: number, name: "Int64" | "SecurityCapabilities"): Codec.Codec
	return {
		id = id,
		name = name,
		read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
			local raw = Interleave.readI64s(r, count)
			local out: { Value } = table.create(count)
			for i, n in raw do
				out[i] = if name == "Int64"
					then { type = "Int64", hi = n.hi, lo = n.lo }
					else { type = "SecurityCapabilities", hi = n.hi, lo = n.lo }
			end
			return out
		end,
		write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
			local raw: { Interleave.Int64Parts } = table.create(#values)
			for i, v in values do
				if v.type ~= name then
					error(mismatch(name, v))
				end
				if v.type == "Int64" or v.type == "SecurityCapabilities" then
					raw[i] = { hi = v.hi, lo = v.lo }
				end
			end
			Interleave.writeI64s(w, raw)
		end,
	}
end

-- SharedString: interleaved u32 indices into the SSTR chunk. (NetAssetRef
-- uses this same encoding and type ID.)
local SharedString: Codec.Codec = {
	id = 0x1c,
	name = "SharedString",
	read = function(r: Reader.Reader, count: number, ctx: ReadContext): { Value }
		local raw = Interleave.readU32s(r, count)
		local out: { Value } = table.create(count)
		for i, index in raw do
			local data = ctx.sharedStrings[index + 1]
			if data == nil then
				error(`rbxm: SharedString index {index} is outside the SSTR table ({#ctx.sharedStrings} entries)`)
			end
			out[i] = { type = "SharedString", value = data }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, ctx: WriteContext)
		local raw: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "SharedString" then
				error(mismatch("SharedString", v))
			end
			raw[i] = ctx.sharedIndex(v.value)
		end
		Interleave.writeU32s(w, raw)
	end,
}

return {
	String = stringCodec(0x01, "String"),
	Bool = Bool,
	Int32 = Int32,
	Float32 = Float32,
	Float64 = Float64,
	BrickColor = BrickColor,
	Enum = Enum,
	Int64 = int64Codec(0x1b, "Int64"),
	SecurityCapabilities = int64Codec(0x21, "SecurityCapabilities"),
	SharedString = SharedString,
	Bytecode = stringCodec(0x1d, "Bytecode"),
}
