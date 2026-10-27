--!strict
-- rbxm - Binary Roblox model / place files (.rbxm, .rbxl) -> a typed instance
-- tree and back. Spec: https://dom.rojo.space/binary.html
--
--   local Rbxm = require("@applibs/rbxm")
--
-- ── READ ─────────────────────────────────────────────────────────────────
--
--   local doc = Rbxm.decode(fs.readFile("model.rbxm"))        -- string or buffer
--   for _, root in doc.roots do
--       Rbxm.Tree.walk({ root }, function(inst, depth)
--           print(string.rep("  ", depth) .. inst.className, Rbxm.Tree.getName(inst))
--       end)
--   end
--   local size = part.properties.Size                          -- Value, switch on .type
--   if size and size.type == "Vector3" then print(size.x, size.y, size.z) end
--   print(doc.warnings)                                        -- anything that was skipped
--
-- ── WRITE ────────────────────────────────────────────────────────────────
--
--   local model = Rbxm.Tree.new("Model", "Hello")
--   local part = Rbxm.Tree.add(model, Rbxm.Tree.new("Part", "Brick"))
--   part.properties.Size = Rbxm.Value.Vector3(4, 1, 2)
--   part.properties.CFrame = Rbxm.Value.CFrame(0, 5, 0)
--   part.properties.Anchored = Rbxm.Value.Bool(true)
--   part.properties.Color3uint8 = Rbxm.Value.Color3uint8(255, 128, 0)
--   local bytes = Rbxm.encode(Rbxm.newDocument({ model }))     -- string
--
-- Values keep their binary type (Int32 vs Enum vs Float32 ...), so
-- encode(decode(x)) round-trips; when you build values yourself, use the type
-- the property really has (Roblox files store Size as Vector3, Transparency as
-- Float32, Material as Enum, Anchored as Bool, ...).
--
-- Chunks may be uncompressed, LZ4 or Zstandard (newer Studio builds); the
-- encoder writes LZ4. Roblox's HASH / SIGN chunks are kept in doc.extraChunks.
-- encode() can write a HASH chunk ({ hash = true }, see hash.luau); SIGN is a
-- signature made with Roblox's private key, so it is never written.
-- Compiled scripts come out as Bytecode values (Script.Source in built-in
-- plugins and the like) - the raw Luau bytecode, not source text.
--
-- Not supported: XML files, Zstandard dictionaries, and property types newer
-- than the spec page (they're skipped with a warning). `Capabilities`
-- (SecurityCapabilities, 0x21) is handled but assumed to share Int64's layout.
--
-- Rbxm.Dump (also require("@applibs/rbxm/dump")) turns a Document into a text
-- summary or a list of { path, data } script files; it does no file IO itself.

local Types = require("@self/types")
local Value = require("@self/value")
local Tree = require("@self/tree")
local Dump = require("@self/dump")
local Hash = require("@self/hash")
local Decoder = require("@self/decoder")
local Encoder = require("@self/encoder")

export type Instance = Types.Instance
export type Document = Types.Document
export type PropertyValue = Types.Value
export type DecodeOptions = Decoder.DecodeOptions
export type EncodeOptions = Encoder.EncodeOptions

local Rbxm = {}

Rbxm.Value = Value
Rbxm.Tree = Tree
Rbxm.Dump = Dump
Rbxm.Hash = Hash

-- Parses a binary .rbxm / .rbxl. Throws on corrupt files.
function Rbxm.decode(data: string | buffer, options: Decoder.DecodeOptions?): Types.Document
	return Decoder.decode(data, options)
end

-- Serializes a document to bytes.
function Rbxm.encode(doc: Types.Document, options: Encoder.EncodeOptions?): string
	return Encoder.encode(doc, options)
end

-- A document holding the given root instances.
function Rbxm.newDocument(roots: { Types.Instance }?, metadata: { [string]: string }?): Types.Document
	return { roots = roots or {}, metadata = metadata or {}, warnings = {}, extraChunks = {} }
end

return Rbxm
