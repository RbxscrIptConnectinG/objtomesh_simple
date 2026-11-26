--!strict
-- rbxm/dump.luau - Looking inside a decoded Document.
--
--   local Rbxm = require("@core/rbxm")
--   local Dump = require("@core/rbxm/dump")
--
--   local doc = Rbxm.decode(fs.readFile("AssetImporter.rbxm", true))
--   print(Dump.summary(doc, { maxDepth = 2 }))           -- counts, signature chunks, an indented tree
--   for _, file in Dump.files(doc) do                      -- every script (and localization table)
--       fs.writeFile("out/" .. file.path, file.data)       -- as path/data pairs, ready to save
--   end
--
-- Scripts in built-in plugins and shipped models carry compiled Luau bytecode
-- (a "Bytecode" property value), not source text: Dump.files saves those as
-- .luauc and plain-text sources as .luau. Dump.bytecodeInfo reads the one part
-- of the bytecode that is easy to read - its version and string table.

local Types = require("./types")
local Tree = require("./tree")

type Instance = Types.Instance

export type SummaryOptions = {
	-- How deep the printed tree goes (roots are depth 0). Default 3.
	maxDepth: number?,
	-- Children printed per instance before "... N more". Default 40.
	maxChildren: number?,
	-- Also list each printed instance's properties.
	properties: boolean?,
}

export type FilesOptions = {
	-- Next to every .luauc, also write a .strings.txt with the strings from its bytecode.
	strings: boolean?,
}

export type File = { path: string, data: string }

export type BytecodeInfo = {
	version: number,
	typesVersion: number?,
	-- The constant strings (identifiers, string literals) in file order.
	strings: { string },
}

local Dump = {}

-- ── small helpers ─────────────────────────────────────────────────────────

local function commas(n: number): string
	local s = string.format("%d", n)
	while true do
		local replaced, count = string.gsub(s, "^(-?%d+)(%d%d%d)", "%1,%2")
		s = replaced
		if count == 0 then
			break
		end
	end
	return s
end

local function escape(s: string): string
	local escaped = string.gsub(s, "%c", function(c: string): string
		return string.format("\\x%02x", string.byte(c))
	end)
	return escaped
end

-- File-system safe version of an instance name.
local function sanitize(name: string): string
	local clean = string.gsub(name, '[%c\\/:*?"<>|]', "_")
	clean = string.gsub(clean, "[%. ]+$", "")
	if clean == "" then
		return "_"
	end
	return clean
end

local function countDescendants(inst: Instance): number
	local n = 0
	for _, child in inst.children do
		n += 1 + countDescendants(child)
	end
	return n
end

-- Compact one-line text for any property value.
local function formatValue(v: any, depth: number): string
	local kind = typeof(v)
	if kind == "string" then
		local text = escape(v :: string)
		if #text > 80 then
			return `"{string.sub(text, 1, 80)}..." ({#(v :: string)} bytes)`
		end
		return `"{text}"`
	elseif kind == "number" then
		return string.format("%.6g", v)
	elseif kind == "boolean" or kind == "nil" then
		return tostring(v)
	elseif kind ~= "table" then
		return `<{kind}>`
	end

	local t = v :: { [any]: any }
	if t.className ~= nil and t.children ~= nil then
		return `<{t.className} {Tree.getName(t :: any)}>` -- a referenced instance
	end
	local typeName = t.type
	if typeName == "Bytecode" then
		return `Bytecode <{#(t.value :: string)} bytes>`
	elseif typeName == "SharedString" then
		return `SharedString <{#(t.value :: string)} bytes>`
	elseif typeName == "String" then
		return formatValue(t.value, depth)
	end
	if depth >= 3 then
		return "{...}"
	end

	local parts: { string } = {}
	if #t > 0 then
		for _, item in t do
			table.insert(parts, formatValue(item, depth + 1))
		end
		return `\{{table.concat(parts, ", ")}}`
	end
	local keys: { string } = {}
	for key in t do
		if key ~= "type" then
			table.insert(keys, tostring(key))
		end
	end
	table.sort(keys)
	for _, key in keys do
		table.insert(parts, `{key}={formatValue(t[key], depth + 1)}`)
	end
	return `{if typeName ~= nil then tostring(typeName) else ""}({table.concat(parts, ", ")})`
end

-- ── bytecode peek ─────────────────────────────────────────────────────────

-- Luau bytecode starts with a version byte, a types-version byte (version 4+),
-- then a table of every string constant (varint count, varint length + bytes).
-- Returns nil if `data` doesn't look like that (e.g. it's source text).
function Dump.bytecodeInfo(data: string): BytecodeInfo?
	local len = #data
	if len < 3 then
		return nil
	end
	local pos = 1
	local version = string.byte(data, pos)
	pos += 1
	if version == 0 then
		return nil -- Luau stores a compile error message after a zero byte
	end
	local typesVersion: number? = nil
	if version >= 4 then
		typesVersion = string.byte(data, pos)
		pos += 1
	end

	local function varint(): number?
		local result = 0
		local shift = 0
		while true do
			if pos > len or shift > 28 then
				return nil
			end
			local b = string.byte(data, pos)
			pos += 1
			result += (b % 128) * 2 ^ shift
			if b < 128 then
				return result
			end
			shift += 7
		end
	end

	local count = varint()
	if count == nil or count > len then
		return nil
	end
	local strings: { string } = table.create(count)
	for i = 1, count do
		local size = varint()
		if size == nil or pos + size - 1 > len then
			return nil
		end
		strings[i] = string.sub(data, pos, pos + size - 1)
		pos += size
	end
	return { version = version, typesVersion = typesVersion, strings = strings }
end

-- ── summary ───────────────────────────────────────────────────────────────

function Dump.summary(doc: Types.Document, options: SummaryOptions?): string
	local opts: SummaryOptions = options or {}
	local maxDepth = opts.maxDepth or 3
	local maxChildren = opts.maxChildren or 40
	local lines: { string } = {}

	local total = 0
	local classCounts: { [string]: number } = {}
	local bytecodeScripts, sourceScripts, scriptBytes = 0, 0, 0
	Tree.walk(doc.roots, function(inst: Instance, _: number)
		total += 1
		classCounts[inst.className] = (classCounts[inst.className] or 0) + 1
		local source = inst.properties.Source
		if source and source.type == "Bytecode" then
			bytecodeScripts += 1
			scriptBytes += #source.value
		elseif source and source.type == "String" then
			sourceScripts += 1
			scriptBytes += #source.value
		end
	end)

	local classNames: { string } = {}
	for name in classCounts do
		table.insert(classNames, name)
	end
	table.sort(classNames, function(a: string, b: string): boolean
		if classCounts[a] ~= classCounts[b] then
			return classCounts[a] > classCounts[b]
		end
		return a < b
	end)

	table.insert(lines, `{commas(total)} instances in {#classNames} classes, {#doc.roots} root(s)`)
	for _, name in classNames do
		table.insert(lines, `  {name}: {commas(classCounts[name])}`)
	end
	if bytecodeScripts + sourceScripts > 0 then
		table.insert(
			lines,
			`scripts: {commas(bytecodeScripts)} compiled bytecode, {commas(sourceScripts)} source text ({commas(
				scriptBytes
			)} bytes)`
		)
	end

	local metaKeys: { string } = {}
	for key in doc.metadata do
		table.insert(metaKeys, key)
	end
	table.sort(metaKeys)
	for _, key in metaKeys do
		table.insert(lines, `meta: {key} = {doc.metadata[key]}`)
	end
	for _, chunk in doc.extraChunks do
		table.insert(lines, `extra chunk: {chunk.name} ({commas(#chunk.data)} bytes)`)
	end
	for _, warning in doc.warnings do
		table.insert(lines, `warning: {warning}`)
	end

	table.insert(lines, "")
	local function printTree(inst: Instance, depth: number)
		local indent = string.rep("  ", depth)
		local label = `{indent}{Tree.getName(inst)} [{inst.className}]`
		if inst.isService then
			label ..= " (service)"
		end
		local source = inst.properties.Source
		if source and source.type == "Bytecode" then
			label ..= ` bytecode, {commas(#source.value)} B`
		elseif source and source.type == "String" then
			label ..= ` source, {commas(#source.value)} B`
		end
		table.insert(lines, label)

		if opts.properties then
			local keys: { string } = {}
			for key in inst.properties do
				if key ~= "Name" then
					table.insert(keys, key)
				end
			end
			table.sort(keys)
			for _, key in keys do
				table.insert(lines, `{indent}  . {key} = {formatValue(inst.properties[key], 0)}`)
			end
		end

		if depth >= maxDepth then
			if #inst.children > 0 then
				table.insert(lines, `{indent}  ... {commas(countDescendants(inst))} more below`)
			end
			return
		end
		for i, child in inst.children do
			if i > maxChildren then
				table.insert(lines, `{indent}  ... {#inst.children - maxChildren} more children`)
				break
			end
			printTree(child, depth + 1)
		end
	end
	for _, root in doc.roots do
		printTree(root, 0)
	end

	return table.concat(lines, "\n")
end

-- ── extraction ────────────────────────────────────────────────────────────

-- One entry per script (compiled -> .luauc, source text -> .luau) and per
-- LocalizationTable (.json), laid out like the instance tree:
-- "AssetImporter/Src/Actions/AddQueueItem.luauc". Same-named siblings get a "~2", "~3" suffix.
function Dump.files(doc: Types.Document, options: FilesOptions?): { File }
	local opts: FilesOptions = options or {}
	local out: { File } = {}
	local taken: { [string]: { [string]: boolean } } = {} -- directory -> lowercase names in use

	local function uniqueSegment(dir: string, name: string): string
		local used = taken[dir]
		if used == nil then
			used = {}
			taken[dir] = used
		end
		local base = sanitize(name)
		local candidate = base
		local n = 1
		while used[string.lower(candidate)] do
			n += 1
			candidate = `{base}~{n}`
		end
		used[string.lower(candidate)] = true
		return candidate
	end

	local function visit(inst: Instance, dir: string)
		local segment = uniqueSegment(dir, Tree.getName(inst))
		local base = if dir == "" then segment else `{dir}/{segment}`

		local source = inst.properties.Source
		if source and source.type == "Bytecode" then
			table.insert(out, { path = `{base}.luauc`, data = source.value })
			if opts.strings then
				local info = Dump.bytecodeInfo(source.value)
				if info then
					local escaped: { string } = table.create(#info.strings)
					for i, s in info.strings do
						escaped[i] = escape(s)
					end
					table.insert(out, {
						path = `{base}.strings.txt`,
						data = `-- Luau bytecode version {info.version}, {#info.strings} strings\n{table.concat(
							escaped,
							"\n"
						)}\n`,
					})
				end
			end
		elseif source and source.type == "String" then
			table.insert(out, { path = `{base}.luau`, data = source.value })
		end

		local contents = inst.properties.Contents
		if inst.className == "LocalizationTable" and contents and contents.type == "String" then
			table.insert(out, { path = `{base}.json`, data = contents.value })
		end

		for _, child in inst.children do
			visit(child, base)
		end
	end

	for _, root in doc.roots do
		visit(root, "")
	end
	return out
end

return Dump
