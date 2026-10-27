--!strict
-- rbxm/hash.luau - Roblox's HASH chunk.
--
-- The layout isn't documented; this was worked out from one Roblox-made file
-- (the built-in Asset Importer plugin), where rebuilding the chunk this way
-- gave back the original bytes exactly:
--
--   u32 count | u16 digest size (16) | count x 16-byte BLAKE2b digests | u8 0
--
-- with one digest per ModuleScript, in tree order (depth-first), each over the
-- script's Source value as stored - for compiled scripts, the raw bytecode.
-- (The file's lone plain Script had no entry.) What the trailing zero byte
-- means, and whether other script classes are ever hashed, is unknown, and so
-- is whether Studio checks the chunk at all. The SIGN chunk next to it is a
-- signature made with Roblox's private key and can't be reproduced.
--
--   Rbxm.encode(doc, { hash = true })    -- write a HASH chunk
--   Rbxm.Hash.verify(doc)                -- true / false / nil (no HASH chunk in the file)

local Types = require("./types")
local Tree = require("./tree")
local Reader = require("./binary/reader")
local Writer = require("./binary/writer")
local Blake2b = require("./binary/blake2b")

type Instance = Types.Instance

local DIGEST_SIZE = 16

local Hash = {}

-- One digest per ModuleScript with compiled Source, in tree order.
function Hash.collect(roots: { Instance }): { string }
	local digests: { string } = {}
	Tree.walk(roots, function(inst: Instance, _: number)
		if inst.className == "ModuleScript" then
			local source = inst.properties.Source
			if source and source.type == "Bytecode" then
				table.insert(digests, Blake2b.digest128(source.value))
			end
		end
	end)
	return digests
end

-- Writes a HASH chunk body.
function Hash.write(w: Writer.Writer, digests: { string })
	Writer.u32(w, #digests)
	Writer.u16(w, DIGEST_SIZE)
	for _, digest in digests do
		Writer.bytes(w, digest)
	end
	Writer.u8(w, 0)
end

-- Reads a HASH chunk body back into its digests.
function Hash.read(r: Reader.Reader): { string }
	local count = Reader.u32(r)
	local size = Reader.u16(r)
	if size ~= DIGEST_SIZE then
		error(`rbxm: HASH chunk uses {size}-byte digests, expected {DIGEST_SIZE}`)
	end
	local digests: { string } = table.create(count)
	for i = 1, count do
		digests[i] = Reader.bytes(r, size)
	end
	return digests
end

-- Does the HASH chunk the file came with match what Hash.collect computes for
-- its (possibly edited) scripts? nil when the document has no HASH chunk.
function Hash.verify(doc: Types.Document): boolean?
	local raw: string? = nil
	for _, chunk in doc.extraChunks do
		if chunk.name == "HASH" then
			raw = chunk.data
		end
	end
	if raw == nil then
		return nil
	end

	local ok, stored = pcall(function(): { string }
		return Hash.read(Reader.new(buffer.fromstring(raw)))
	end)
	if not ok then
		return false
	end
	local computed = Hash.collect(doc.roots)
	if #stored ~= #computed then
		return false
	end
	for i, digest in computed do
		if stored[i] ~= digest then
			return false
		end
	end
	return true
end

return Hash
