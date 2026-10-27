--!strict
-- rbxm/chunks/meta.luau - META: u32 count, then (key, value) strings.

local Reader = require("../binary/reader")
local Writer = require("../binary/writer")

local Meta = {}

function Meta.read(r: Reader.Reader): { [string]: string }
	local out: { [string]: string } = {}
	local count = Reader.u32(r)
	for _ = 1, count do
		local key = Reader.string(r)
		out[key] = Reader.string(r)
	end
	return out
end

function Meta.write(w: Writer.Writer, metadata: { [string]: string })
	local keys: { string } = {}
	for key in metadata do
		table.insert(keys, key)
	end
	table.sort(keys)

	Writer.u32(w, #keys)
	for _, key in keys do
		Writer.string(w, key)
		Writer.string(w, metadata[key])
	end
end

return Meta
