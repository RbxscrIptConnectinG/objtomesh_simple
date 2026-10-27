--!strict
-- rbxm/chunks/inst.luau - INST: one class and the referents of its
-- instances. u32 class ID, String class name, u8 format (1 = service),
-- u32 count, Ref array, and for services a 1 byte per instance.

local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Interleave = require("../binary/interleave")

export type InstChunk = {
	classId: number,
	className: string,
	isService: boolean,
	referents: { number },
}

local Inst = {}

function Inst.read(r: Reader.Reader): InstChunk
	local classId = Reader.u32(r)
	local className = Reader.string(r)
	local format = Reader.u8(r)
	local count = Reader.u32(r)
	local referents = Interleave.readRefs(r, count)
	local isService = format == 1
	if isService then
		Reader.skip(r, count) -- service markers
	end
	return { classId = classId, className = className, isService = isService, referents = referents }
end

function Inst.write(w: Writer.Writer, chunk: InstChunk)
	Writer.u32(w, chunk.classId)
	Writer.string(w, chunk.className)
	Writer.u8(w, if chunk.isService then 1 else 0)
	Writer.u32(w, #chunk.referents)
	Interleave.writeRefs(w, chunk.referents)
	if chunk.isService then
		for _ = 1, #chunk.referents do
			Writer.u8(w, 1)
		end
	end
end

return Inst
