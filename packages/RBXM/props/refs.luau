--!strict
-- rbxm/props/refs.luau - Types that point at other instances: Ref and Content.

local Types = require("../types")
local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Interleave = require("../binary/interleave")
local Codec = require("./codec")

local mismatch = Codec.mismatch

type Value = Types.Value
type ReadContext = Codec.ReadContext
type WriteContext = Codec.WriteContext

-- Ref: delta-coded, zigzag, interleaved referents. -1 is nil.
local Ref: Codec.Codec = {
	id = 0x13,
	name = "Ref",
	read = function(r: Reader.Reader, count: number, ctx: ReadContext): { Value }
		local refs = Interleave.readRefs(r, count)
		local out: { Value } = table.create(count)
		for i, ref in refs do
			out[i] = { type = "Ref", value = ctx.resolve(ref) }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, ctx: WriteContext)
		local refs: { number } = table.create(#values)
		for i, v in values do
			if v.type ~= "Ref" then
				error(mismatch("Ref", v))
			end
			refs[i] = ctx.referent(v.value)
		end
		Interleave.writeRefs(w, refs)
	end,
}

local SOURCE_NONE, SOURCE_URI, SOURCE_OBJECT = 0, 1, 2

-- Content: SourceTypes (Enum array), URI count + URI strings, Object count +
-- Ref array, External-object count + Ref array.
local Content: Codec.Codec = {
	id = 0x22,
	name = "Content",
	read = function(r: Reader.Reader, count: number, ctx: ReadContext): { Value }
		local sources = Interleave.readU32s(r, count)

		local uriCount = Reader.u32(r)
		local uris: { string } = table.create(uriCount)
		for i = 1, uriCount do
			uris[i] = Reader.string(r)
		end

		local objectCount = Reader.u32(r)
		local objects = Interleave.readRefs(r, objectCount)

		local externalCount = Reader.u32(r)
		Interleave.readRefs(r, externalCount) -- external references aren't meaningful outside Studio

		local out: { Value } = table.create(count)
		local nextUri, nextObject = 1, 1
		for i, source in sources do
			if source == SOURCE_URI then
				out[i] = { type = "Content", kind = "Uri", uri = uris[nextUri], object = nil }
				nextUri += 1
			elseif source == SOURCE_OBJECT then
				out[i] = { type = "Content", kind = "Object", uri = nil, object = ctx.resolve(objects[nextObject]) }
				nextObject += 1
			else
				out[i] = { type = "Content", kind = "None", uri = nil, object = nil }
			end
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, ctx: WriteContext)
		local sources: { number } = table.create(#values)
		local uris: { string } = {}
		local objects: { number } = {}
		for i, v in values do
			if v.type ~= "Content" then
				error(mismatch("Content", v))
			end
			if v.kind == "Uri" then
				sources[i] = SOURCE_URI
				table.insert(uris, v.uri or "")
			elseif v.kind == "Object" then
				sources[i] = SOURCE_OBJECT
				table.insert(objects, ctx.referent(v.object))
			else
				sources[i] = SOURCE_NONE
			end
		end

		Interleave.writeU32s(w, sources)
		Writer.u32(w, #uris)
		for _, uri in uris do
			Writer.string(w, uri)
		end
		Writer.u32(w, #objects)
		Interleave.writeRefs(w, objects)
		Writer.u32(w, 0) -- no external object references
		Interleave.writeRefs(w, {})
	end,
}

return {
	Ref = Ref,
	Content = Content,
}
