--!strict
-- mesh/codec.luau - Whole-file encode / decode: picks the format codec for
-- the Model's (or the file's) version.

local Model = require("./model")
local validate = require("./validate")
local Text = require("./formats/text")
local Flat = require("./formats/flat")
local Chunked = require("./formats/chunked")

type Model = Model.Model
type MeshImpl = Model.MeshImpl

local TEXT, FLAT, VALID = Model.TEXT, Model.FLAT, Model.VALID
local ensureCore = Model.ensureCore
local newModel = Model.newModel
local encodeText, encodeFlat, encodeChunked = Text.encode, Flat.encode, Chunked.encode
local decodeText, decodeFlat, decodeChunked = Text.decode, Flat.decode, Chunked.decode
type Version = Model.Version

local function encodeModel(m: Model): string
	ensureCore(m)
	validate(m)
	local v = m.version
	if TEXT[v] then
		return encodeText(m)
	elseif FLAT[v] then
		return encodeFlat(m)
	end
	return encodeChunked(m)
end

type VersionLine = {
	version: Version,
	headerOffset: number, -- 0-based byte offset right after the version line's newline
}

local function readVersion(str: string): VersionLine
	local nl = string.find(str, "\n", 1, true)
	if not nl then
		error("Mesh.decompile: couldn't find the version header's newline")
	end
	local line = string.sub(str, 1, nl - 1)
	local v = string.match(line, "^version (%d%.%d%d)$")
	if not v or not VALID[v] then
		error(`Mesh.decompile: unrecognized header '{line}'`)
	end
	-- nl (1-based index of "\n") == 0-based byte offset right after it
	return { version = v :: Version, headerOffset = nl }
end

local function decodeModel(str: string): Model
	local parsed = readVersion(str)
	local version: Version = parsed.version
	local headerOffset: number = parsed.headerOffset
	local m = newModel(version)

	if TEXT[version] then
		decodeText(m, str, headerOffset)
	elseif FLAT[version] then
		decodeFlat(m, str, headerOffset)
	else
		decodeChunked(m, str, headerOffset)
	end
	return m
end

-- Serializes a mesh object and remembers the bytes on it (mesh.buffer).
local function build(mesh: MeshImpl): string
	local out = encodeModel(mesh._m)
	mesh.buffer = buffer.fromstring(out)
	return out
end

return {
	encode = encodeModel,
	decode = decodeModel,
	build = build,
}
