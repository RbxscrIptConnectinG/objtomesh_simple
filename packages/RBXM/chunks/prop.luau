--!strict
-- rbxm/chunks/prop.luau - PROP: one property of one class. u32 class ID,
-- String property name, u8 type ID, then the values (see props/).

local Reader = require("../binary/reader")
local Writer = require("../binary/writer")

export type PropHeader = {
	classId: number,
	name: string,
	typeId: number,
}

local Prop = {}

function Prop.readHeader(r: Reader.Reader): PropHeader
	local classId = Reader.u32(r)
	local name = Reader.string(r)
	local typeId = Reader.u8(r)
	return { classId = classId, name = name, typeId = typeId }
end

function Prop.writeHeader(w: Writer.Writer, header: PropHeader)
	Writer.u32(w, header.classId)
	Writer.string(w, header.name)
	Writer.u8(w, header.typeId)
end

return Prop
