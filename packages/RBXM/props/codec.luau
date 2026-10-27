--!strict
-- rbxm/props/codec.luau - The shape every property codec has, plus the
-- context passed in while reading / writing a PROP chunk's value array.

local Types = require("../types")
local Reader = require("../binary/reader")
local Writer = require("../binary/writer")

-- Everything a value decoder may need from the rest of the file.
export type ReadContext = {
	-- SSTR table, 1-based.
	sharedStrings: { string },
	-- Referent -> instance (nil for -1 or unknown referents).
	resolve: (referent: number) -> Types.Instance?,
}

-- Everything a value encoder may need from the rest of the document.
export type WriteContext = {
	-- Instance -> referent (-1 for nil / instances outside the document).
	referent: (instance: Types.Instance?) -> number,
	-- Shared string data -> 0-based SSTR index.
	sharedIndex: (data: string) -> number,
}

export type Codec = {
	id: number,
	name: string,
	-- Decodes `count` values (one per instance of the class) in file order.
	read: (r: Reader.Reader, count: number, ctx: ReadContext) -> { Types.Value },
	-- Encodes every value of the array. Throws when a value has the wrong `type`.
	write: (w: Writer.Writer, values: { Types.Value }, ctx: WriteContext) -> (),
}

local function mismatch(expected: string, got: Types.Value): string
	return `rbxm: expected a '{expected}' value but found '{got.type}'`
end

return {
	mismatch = mismatch,
}
