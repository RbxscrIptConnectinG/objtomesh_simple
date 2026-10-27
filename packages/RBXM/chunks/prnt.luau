--!strict
-- rbxm/chunks/prnt.luau - PRNT: child/parent referent pairs. u8 version (0),
-- u32 count, a Ref array of children, a Ref array of parents (-1 = root).

local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Interleave = require("../binary/interleave")

export type PrntChunk = {
	children: { number },
	parents: { number },
}

local Prnt = {}

function Prnt.read(r: Reader.Reader): PrntChunk
	local version = Reader.u8(r)
	if version ~= 0 then
		error(`rbxm: unsupported PRNT version {version} (expected 0)`)
	end
	local count = Reader.u32(r)
	local children = Interleave.readRefs(r, count)
	local parents = Interleave.readRefs(r, count)
	return { children = children, parents = parents }
end

function Prnt.write(w: Writer.Writer, chunk: PrntChunk)
	Writer.u8(w, 0)
	Writer.u32(w, #chunk.children)
	Interleave.writeRefs(w, chunk.children)
	Interleave.writeRefs(w, chunk.parents)
end

return Prnt
