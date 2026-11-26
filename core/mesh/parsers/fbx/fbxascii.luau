--!strict
-- importers/fbxascii.luau - ASCII FBX (7.x) -> node tree.
--
--   ; comment
--   Geometry: 2146041530, "Geometry::Cube", "Mesh" {
--       Vertices: *24 {
--           a: -1,-1,1, ...
--       }
--       PolygonVertexIndex: *6 { a: 0,1,2,-4 }
--       LayerElementNormal: 0 {
--           MappingInformationType: "ByPolygonVertex"
--       }
--   }
--
-- A node is `Name:` followed by comma-separated values on the same line, and
-- optionally a `{ ... }` block of child nodes. A `*N { a: ... }` value is a
-- number array. Bare words (Y, N, T, C ...) come back as strings.

local Tree = require("./fbxtree")

type Node = Tree.Node
type Prop = Tree.Prop

local FbxAscii = {}

function FbxAscii.isAscii(text: string): boolean
	-- every FBX text file has this header node near the top
	return string.find(string.sub(text, 1, 4096), "FBXHeaderExtension", 1, true) ~= nil
end

type State = {
	text: string,
	pos: number,
	len: number,
}

local function fail(s: State, message: string): never
	local line = 1
	for _ in string.gmatch(string.sub(s.text, 1, s.pos), "\n") do
		line += 1
	end
	error(`fbx: {message} (ASCII line {line})`, 0)
end

-- Skips whitespace, newlines and `;` comments.
local function skipSpace(s: State)
	local text = s.text
	while true do
		local _, e = string.find(text, "^[ \t\r\n]+", s.pos)
		if e then
			s.pos = e + 1
		end
		if string.byte(text, s.pos) == 59 then -- ';'
			local nl = string.find(text, "\n", s.pos, true)
			s.pos = if nl then nl + 1 else s.len + 1
		elseif e == nil then
			return
		end
	end
end

-- Skips spaces and tabs only, staying on the current line.
local function skipBlanks(s: State)
	local _, e = string.find(s.text, "^[ \t\r]+", s.pos)
	if e then
		s.pos = e + 1
	end
end

local function readArrayBody(s: State, expected: number): { number }
	local text = s.text
	skipSpace(s)
	if string.byte(text, s.pos) ~= 123 then -- '{'
		fail(s, "expected '{' after an array length")
	end
	s.pos += 1
	skipSpace(s)

	local out: { number } = table.create(expected)
	local close = string.find(text, "}", s.pos, true)
	if close == nil then
		fail(s, "unterminated array")
	end
	local body = string.sub(text, s.pos, (close :: number) - 1)
	local data = string.match(body, "^%s*a%s*:(.*)$")
	if data then
		local n = 0
		for token in string.gmatch(data, "[^,%s]+") do
			n += 1
			out[n] = tonumber(token) or 0
		end
	end
	s.pos = (close :: number) + 1
	return out
end

local function readValue(s: State): Prop
	local text = s.text
	local first = string.byte(text, s.pos)
	if first == 34 then -- '"'
		local close = string.find(text, '"', s.pos + 1, true)
		if close == nil then
			fail(s, "unterminated string")
		end
		local value = string.sub(text, s.pos + 1, (close :: number) - 1)
		s.pos = (close :: number) + 1
		return value
	elseif first == 42 then -- '*'
		local digits = string.match(text, "^%*(%d+)", s.pos)
		if digits == nil then
			fail(s, "expected an array length after '*'")
		end
		s.pos += 1 + #(digits :: string)
		return readArrayBody(s, tonumber(digits :: string) :: number)
	end

	local token = string.match(text, '^[^,%s{}"]+', s.pos)
	if token == nil then
		fail(s, "unexpected character")
	end
	s.pos += #(token :: string)
	local number = tonumber(token :: string)
	if number ~= nil then
		return number
	end
	return token :: string
end

local function readNodes(s: State, parent: Node, nested: boolean)
	local text = s.text
	while true do
		skipSpace(s)
		if s.pos > s.len then
			if nested then
				fail(s, "missing '}'")
			end
			return
		end
		if string.byte(text, s.pos) == 125 then -- '}'
			if not nested then
				fail(s, "unexpected '}'")
			end
			s.pos += 1
			return
		end

		local name = string.match(text, "^[%w_%.%-]+", s.pos)
		if name == nil then
			fail(s, "expected a node name")
		end
		s.pos += #(name :: string)
		skipBlanks(s)
		if string.byte(text, s.pos) ~= 58 then -- ':'
			fail(s, `expected ':' after '{name}'`)
		end
		s.pos += 1

		local node = Tree.new(name :: string)
		skipBlanks(s)
		while true do
			local c = string.byte(text, s.pos)
			if c == nil or c == 10 or c == 123 or c == 125 or c == 59 then
				break
			end
			table.insert(node.props, readValue(s))
			skipBlanks(s)
			if string.byte(text, s.pos) == 44 then -- ','
				s.pos += 1
				skipBlanks(s)
			else
				break
			end
		end

		skipBlanks(s)
		if string.byte(text, s.pos) == 123 then -- '{' opens the children
			s.pos += 1
			readNodes(s, node, true)
		end
		table.insert(parent.children, node)
	end
end

export type Result = { root: Node, version: number }

function FbxAscii.parse(text: string): Result
	local s: State = { text = text, pos = 1, len = #text }
	local root = Tree.new("")
	readNodes(s, root, false)

	local version = 0
	local header = Tree.child(root, "FBXHeaderExtension")
	if header then
		local v = Tree.child(header, "FBXVersion")
		if v then
			version = Tree.number(v, 1, 0)
		end
	end
	return { root = root, version = version }
end

return FbxAscii
