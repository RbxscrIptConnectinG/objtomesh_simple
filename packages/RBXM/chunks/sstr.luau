--!strict
-- rbxm/chunks/sstr.luau - SSTR: the shared string table. u32 version (0),
-- u32 count, then (16-byte MD5, String) per entry. Studio ignores the hashes
-- when loading, but real files carry real ones, so they're written for real.

local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local md5 = require("../binary/md5")

local Sstr = {}

function Sstr.read(r: Reader.Reader): { string }
	local version = Reader.u32(r)
	if version ~= 0 then
		error(`rbxm: unsupported SSTR version {version} (expected 0)`)
	end
	local count = Reader.u32(r)
	local out: { string } = table.create(count)
	for i = 1, count do
		Reader.skip(r, 16) -- MD5 hash
		out[i] = Reader.string(r)
	end
	return out
end

function Sstr.write(w: Writer.Writer, strings: { string })
	Writer.u32(w, 0)
	Writer.u32(w, #strings)
	for _, s in strings do
		Writer.bytes(w, md5(s))
		Writer.string(w, s)
	end
end

return Sstr
