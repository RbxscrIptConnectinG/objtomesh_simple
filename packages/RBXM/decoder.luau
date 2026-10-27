--!strict
-- rbxm/decoder.luau - Binary .rbxm / .rbxl bytes -> Document.

local Types = require("./types")
local Reader = require("./binary/reader")
local Frame = require("./chunks/frame")
local Meta = require("./chunks/meta")
local Sstr = require("./chunks/sstr")
local Inst = require("./chunks/inst")
local Prop = require("./chunks/prop")
local Prnt = require("./chunks/prnt")
local Registry = require("./props/registry")
local Codec = require("./props/codec")

type Instance = Types.Instance

export type DecodeOptions = {
	-- true: unknown property types, dangling referents and a missing END chunk
	-- throw instead of becoming warnings. Default false.
	strict: boolean?,
}

type ClassInfo = {
	name: string,
	instances: { Instance },
}

local Decoder = {}

function Decoder.decode(data: string | buffer, options: DecodeOptions?): Types.Document
	local strict = options ~= nil and options.strict == true
	local buf = if typeof(data) == "buffer" then data else buffer.fromstring(data :: string)
	local r = Reader.new(buf)
	Frame.readHeader(r)

	local doc: Types.Document = { roots = {}, metadata = {}, warnings = {}, extraChunks = {} }
	local byReferent: { [number]: Instance } = {}
	local classes: { [number]: ClassInfo } = {}

	local ctx: Codec.ReadContext = {
		sharedStrings = {},
		resolve = function(referent: number): Instance?
			return byReferent[referent]
		end,
	}

	local function problem(message: string)
		if strict then
			error(`rbxm: {message}`)
		end
		table.insert(doc.warnings, message)
	end

	local sawEnd = false
	while Reader.remaining(r) >= 16 do
		local chunk = Frame.readChunk(r)
		local body = Reader.new(chunk.data)

		if chunk.name == "META" then
			doc.metadata = Meta.read(body)
		elseif chunk.name == "SSTR" then
			ctx.sharedStrings = Sstr.read(body)
		elseif chunk.name == "INST" then
			local inst = Inst.read(body)
			local info: ClassInfo = { name = inst.className, instances = table.create(#inst.referents) }
			for i, referent in inst.referents do
				local instance: Instance = {
					className = inst.className,
					isService = inst.isService,
					properties = {},
					children = {},
					parent = nil,
				}
				info.instances[i] = instance
				byReferent[referent] = instance
			end
			classes[inst.classId] = info
		elseif chunk.name == "PROP" then
			local header = Prop.readHeader(body)
			local info = classes[header.classId]
			if info == nil then
				error(`rbxm: PROP chunk '{header.name}' refers to class ID {header.classId}, which has no INST chunk`)
			end
			local codec = Registry.byId[header.typeId]
			if codec == nil then
				problem(
					`property {info.name}.{header.name} has unsupported type ID 0x{string.format("%02x", header.typeId)} and was skipped`
				)
			else
				local values = codec.read(body, #info.instances, ctx)
				for i, instance in info.instances do
					instance.properties[header.name] = values[i]
				end
			end
		elseif chunk.name == "PRNT" then
			local prnt = Prnt.read(body)
			for i, childRef in prnt.children do
				local child = byReferent[childRef]
				local parentRef = prnt.parents[i]
				if child == nil then
					problem(`PRNT refers to unknown child referent {childRef}`)
				elseif parentRef == -1 then
					table.insert(doc.roots, child)
				else
					local parent = byReferent[parentRef]
					if parent == nil then
						problem(`PRNT refers to unknown parent referent {parentRef}`)
					else
						child.parent = parent
						table.insert(parent.children, child)
					end
				end
			end
		elseif chunk.name == "END" then
			sawEnd = true
			break
		else
			-- HASH / SIGN (Roblox's signature chunks, undocumented) and anything newer: nothing to model,
			-- so they're kept as raw bytes. Only the unexpected ones are worth a warning.
			table.insert(doc.extraChunks, { name = chunk.name, data = buffer.tostring(chunk.data) })
			if chunk.name ~= "HASH" and chunk.name ~= "SIGN" then
				table.insert(doc.warnings, `chunk '{chunk.name}' was skipped`)
			end
		end
	end

	if not sawEnd then
		problem("the file ended without an END chunk")
	end
	return doc
end

return Decoder
