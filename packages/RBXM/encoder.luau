--!strict
-- rbxm/encoder.luau - Document -> binary .rbxm / .rbxl bytes.
--
-- Instances are numbered depth-first, grouped by class (one INST chunk per
-- class), and every class gets one PROP chunk per property name found on any
-- of its instances. Every instance of a class must carry every property of
-- that class, so a property one instance lacks is filled with the type's zero
-- value (turn that off with fillMissing = false to get an error instead).

local Types = require("./types")
local Value = require("./value")
local Tree = require("./tree")
local Writer = require("./binary/writer")
local Frame = require("./chunks/frame")
local Meta = require("./chunks/meta")
local Sstr = require("./chunks/sstr")
local Inst = require("./chunks/inst")
local Prop = require("./chunks/prop")
local Prnt = require("./chunks/prnt")
local Hash = require("./hash")
local Registry = require("./props/registry")
local Codec = require("./props/codec")

type Instance = Types.Instance

export type EncodeOptions = {
	-- LZ4-compress chunk bodies (default true).
	compress: boolean?,
	-- Fill a property that some instances of a class lack with the type's zero
	-- value (default true). false = throw.
	fillMissing: boolean?,
	-- Replaces document.metadata when given.
	metadata: { [string]: string }?,
	-- Write a HASH chunk (BLAKE2b-128 of every ModuleScript's bytecode, like Roblox's own files have;
	-- see hash.luau for what is and isn't known about it). Default false. Slow for lots of bytecode.
	hash: boolean?,
}

type ClassGroup = {
	id: number,
	name: string,
	isService: boolean,
	instances: { Instance },
}

local Encoder = {}

local function body(write: (w: Writer.Writer) -> ()): buffer
	local w = Writer.new(256)
	write(w)
	return Writer.finish(w)
end

function Encoder.encode(doc: Types.Document, options: EncodeOptions?): string
	local compress = not (options and options.compress == false)
	local fillMissing = not (options and options.fillMissing == false)
	local metadata = (options and options.metadata) or doc.metadata

	-- 1. Number the instances and group them by class.
	local order: { Instance } = {}
	local referentOf: { [Instance]: number } = {}
	Tree.walk(doc.roots, function(inst: Instance)
		if referentOf[inst] ~= nil then
			error(`rbxm: an instance of class {inst.className} appears twice in the tree`)
		end
		referentOf[inst] = #order
		table.insert(order, inst)
	end)

	local classes: { ClassGroup } = {}
	local classByName: { [string]: ClassGroup } = {}
	for _, inst in order do
		local group = classByName[inst.className]
		if group == nil then
			group = { id = #classes, name = inst.className, isService = inst.isService, instances = {} }
			classByName[inst.className] = group
			table.insert(classes, group)
		end
		table.insert(group.instances, inst)
	end

	-- 2. Shared strings (SSTR has to come before everything that uses it).
	local sharedList: { string } = {}
	local sharedIndex: { [string]: number } = {}
	for _, inst in order do
		for _, value in inst.properties do
			if value.type == "SharedString" and sharedIndex[value.value] == nil then
				sharedIndex[value.value] = #sharedList
				table.insert(sharedList, value.value)
			end
		end
	end

	local ctx: Codec.WriteContext = {
		referent = function(instance: Instance?): number
			if instance == nil then
				return -1
			end
			return referentOf[instance] or -1
		end,
		sharedIndex = function(data: string): number
			local index = sharedIndex[data]
			if index == nil then
				error("rbxm: internal error - shared string was not registered")
			end
			return index
		end,
	}

	-- 3. Write the chunks.
	local out = Writer.new(1024)
	Frame.writeHeader(out, #classes, #order)

	if next(metadata) ~= nil then
		Frame.writeChunk(out, "META", body(function(w)
			Meta.write(w, metadata)
		end), compress)
	end

	if #sharedList > 0 then
		Frame.writeChunk(out, "SSTR", body(function(w)
			Sstr.write(w, sharedList)
		end), compress)
	end

	for _, group in classes do
		local referents: { number } = table.create(#group.instances)
		for i, inst in group.instances do
			referents[i] = referentOf[inst]
		end
		Frame.writeChunk(out, "INST", body(function(w)
			Inst.write(w, {
				classId = group.id,
				className = group.name,
				isService = group.isService,
				referents = referents,
			})
		end), compress)
	end

	if options and options.hash == true then
		local digests = Hash.collect(doc.roots)
		if #digests > 0 then
			Frame.writeChunk(out, "HASH", body(function(w)
				Hash.write(w, digests)
			end), compress)
		end
	end

	for _, group in classes do
		-- Property names of the class, and the type each one has.
		local typeOf: { [string]: string } = {}
		local names: { string } = {}
		for _, inst in group.instances do
			for name, value in inst.properties do
				if typeOf[name] == nil then
					typeOf[name] = value.type
					table.insert(names, name)
				end
			end
		end
		table.sort(names)

		for _, name in names do
			local typeName = typeOf[name]
			local codec = Registry.byName[typeName]
			if codec == nil then
				error(`rbxm: property {group.name}.{name} has unknown value type '{typeName}'`)
			end

			local values: { Types.Value } = table.create(#group.instances)
			for i, inst in group.instances do
				local stored = inst.properties[name]
				local value: Types.Value
				if stored == nil then
					if not fillMissing then
						error(`rbxm: {group.name}.{name} is missing on an instance but present on others`)
					end
					local default = Value.default(typeName)
					if default == nil then
						error(`rbxm: no default value for type '{typeName}'`)
					end
					value = default
				elseif stored.type ~= typeName then
					error(`rbxm: {group.name}.{name} is a '{stored.type}' on one instance and a '{typeName}' on another`)
				else
					value = stored
				end
				values[i] = value
			end

			Frame.writeChunk(out, "PROP", body(function(w)
				Prop.writeHeader(w, { classId = group.id, name = name, typeId = codec.id })
				codec.write(w, values, ctx)
			end), compress)
		end
	end

	-- Post-order: descendants before ancestors, siblings in order.
	local children: { number } = {}
	local parents: { number } = {}
	local function visit(inst: Instance, parent: Instance?)
		for _, child in inst.children do
			visit(child, inst)
		end
		table.insert(children, referentOf[inst])
		table.insert(parents, if parent then referentOf[parent] else -1)
	end
	for _, root in doc.roots do
		visit(root, nil)
	end
	Frame.writeChunk(out, "PRNT", body(function(w)
		Prnt.write(w, { children = children, parents = parents })
	end), compress)

	Frame.writeChunk(out, "END", buffer.fromstring("</roblox>"), false)

	return buffer.tostring(Writer.finish(out))
end

return Encoder
