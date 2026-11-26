--!strict
-- importers/fbxbinary.luau - Binary FBX (7.x) -> node tree.
--
-- Layout: 23-byte magic, u32 version, then node records until a null record.
-- A record is { endOffset, numProperties, propertyListLength, nameLength, name,
-- properties, nested records + null terminator }; the three leading fields are
-- u32 before version 7500 and u64 from 7500 on. Array properties may be
-- zlib-compressed (decompressed through zune.serde.zlib). Int64 values are
-- read as Luau numbers, exact up to 2^53, which covers every object id seen
-- in practice.

local Tree = require("./fbxtree")

type Node = Tree.Node
type Prop = Tree.Prop

type Context = {
	buf: buffer,
	pos: number,
	len: number,
	wide: boolean,
}

local MAGIC = "Kaydara FBX Binary  "
local TWO32 = 4294967296

local FbxBinary = {}

function FbxBinary.isBinary(buf: buffer): boolean
	return buffer.len(buf) >= 27 and buffer.readstring(buf, 0, #MAGIC) == MAGIC
end

local function readI64(buf: buffer, pos: number): number
	return buffer.readi32(buf, pos + 4) * TWO32 + buffer.readu32(buf, pos)
end

local function readU64(buf: buffer, pos: number): number
	return buffer.readu32(buf, pos + 4) * TWO32 + buffer.readu32(buf, pos)
end

-- Byte size of one element per array type code.
local ARRAY_ELEMENT: { [string]: number } = { f = 4, d = 8, l = 8, i = 4, b = 1 }

local function readArray(c: Context, code: string, at: number): { number }
	local buf = c.buf
	local count = buffer.readu32(buf, at)
	local encoding = buffer.readu32(buf, at + 4)
	local storedSize = buffer.readu32(buf, at + 8)
	local dataPos = at + 12
	local elementSize = ARRAY_ELEMENT[code]
	local rawSize = count * elementSize

	local source = buf
	local base = dataPos
	if encoding == 1 then
		if dataPos + storedSize > c.len then
			error("a compressed array reaches past the end of the file")
		end
		local packed = buffer.create(storedSize)
		buffer.copy(packed, 0, buf, dataPos, storedSize)
		source = zune.serde.zlib.decompress(packed)
		base = 0
		if buffer.len(source) < rawSize then
			error("a compressed array is shorter than its declared length")
		end
		c.pos = dataPos + storedSize
	elseif encoding == 0 then
		if dataPos + rawSize > c.len then
			error("an array reaches past the end of the file")
		end
		c.pos = dataPos + rawSize
	else
		error(`unknown array encoding {encoding}`)
	end

	local out: { number } = table.create(count)
	if code == "d" then
		for i = 0, count - 1 do
			out[i + 1] = buffer.readf64(source, base + i * 8)
		end
	elseif code == "f" then
		for i = 0, count - 1 do
			out[i + 1] = buffer.readf32(source, base + i * 4)
		end
	elseif code == "i" then
		for i = 0, count - 1 do
			out[i + 1] = buffer.readi32(source, base + i * 4)
		end
	elseif code == "l" then
		for i = 0, count - 1 do
			out[i + 1] = readI64(source, base + i * 8)
		end
	else
		for i = 0, count - 1 do
			out[i + 1] = buffer.readu8(source, base + i)
		end
	end
	return out
end

local function readProp(c: Context): Prop
	local buf = c.buf
	local code = string.char(buffer.readu8(buf, c.pos))
	local at = c.pos + 1

	if code == "I" then
		c.pos = at + 4
		return buffer.readi32(buf, at)
	elseif code == "D" then
		c.pos = at + 8
		return buffer.readf64(buf, at)
	elseif code == "F" then
		c.pos = at + 4
		return buffer.readf32(buf, at)
	elseif code == "L" then
		c.pos = at + 8
		return readI64(buf, at)
	elseif code == "Y" then
		c.pos = at + 2
		return buffer.readi16(buf, at)
	elseif code == "C" then
		c.pos = at + 1
		return buffer.readu8(buf, at) ~= 0
	elseif code == "S" or code == "R" then
		local size = buffer.readu32(buf, at)
		if at + 4 + size > c.len then
			error("a string reaches past the end of the file")
		end
		c.pos = at + 4 + size
		return buffer.readstring(buf, at + 4, size)
	elseif ARRAY_ELEMENT[code] ~= nil then
		return readArray(c, code, at)
	end
	error(`unknown property type '{code}' at offset {c.pos}`)
end

-- nil = the null record that ends a list of nodes.
local function readNode(c: Context): Node?
	local buf = c.buf
	local endOffset, numProps, propsSize, nameLength
	if c.wide then
		if c.pos + 25 > c.len then
			return nil
		end
		endOffset, numProps, propsSize = readU64(buf, c.pos), readU64(buf, c.pos + 8), readU64(buf, c.pos + 16)
		nameLength = buffer.readu8(buf, c.pos + 24)
		c.pos += 25
	else
		if c.pos + 13 > c.len then
			return nil
		end
		endOffset, numProps, propsSize = buffer.readu32(buf, c.pos), buffer.readu32(buf, c.pos + 4), buffer.readu32(buf, c.pos + 8)
		nameLength = buffer.readu8(buf, c.pos + 12)
		c.pos += 13
	end
	if endOffset == 0 then
		return nil
	end
	if endOffset > c.len then
		error(`a node ends at offset {endOffset}, beyond the file ({c.len} bytes)`)
	end

	local node = Tree.new(buffer.readstring(buf, c.pos, nameLength))
	c.pos += nameLength

	local propsStart = c.pos
	for i = 1, numProps do
		node.props[i] = readProp(c)
	end
	c.pos = propsStart + propsSize

	while c.pos < endOffset do
		local child = readNode(c)
		if child == nil then
			break
		end
		table.insert(node.children, child)
	end
	c.pos = endOffset
	return node
end

export type Result = { root: Node, version: number }

-- Parses a binary FBX; `root` is a nameless node holding the top-level nodes.
function FbxBinary.parse(buf: buffer): Result
	if not FbxBinary.isBinary(buf) then
		error("fbx: not a binary FBX file", 0)
	end
	local version = buffer.readu32(buf, 23)
	local c: Context = { buf = buf, pos = 27, len = buffer.len(buf), wide = version >= 7500 }

	local root = Tree.new("")
	local ok, err = pcall(function()
		while true do
			local node = readNode(c)
			if node == nil then
				break
			end
			table.insert(root.children, node)
		end
	end)
	if not ok then
		error(`fbx: the binary data is damaged ({tostring(err)})`, 0)
	end
	return { root = root, version = version }
end

return FbxBinary
