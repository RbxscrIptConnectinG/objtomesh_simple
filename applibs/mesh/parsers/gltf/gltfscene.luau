--!strict
-- importers/gltfscene.luau - glTF 2.0 (.gltf with embedded or external buffers,
-- and binary .glb) -> Scene. Internal: gltf.luau is the parser to use.
--
-- External buffers (a .gltf that points at "model.bin") are loaded through
-- options.resolve, since this module does no file IO.
--
-- JSON and base64 come from zune.serde.
--
-- Handled: nodes (matrix or TRS), scenes, meshes with triangle / strip / fan
-- primitives, POSITION / NORMAL / TANGENT / TEXCOORD_0 / COLOR_0 / any number
-- of JOINTS_n + WEIGHTS_n sets (the four strongest influences are kept),
-- accessors of every component type incl. normalized, strided and sparse ones
-- (so KHR_mesh_quantization data reads fine), skins with inverse bind matrices,
-- base colors of materials.
-- Ignored: morph targets, animations, cameras, lights, textures, point and line
-- primitives, EXT_mesh_gpu_instancing. KHR_draco_mesh_compression is decoded
-- through @applibs/draco (it needs the native draco library, see options.draco).
-- Rejected with an error: EXT_meshopt_compression.

local Mat4 = require("@applibs/mesh/tools/mat4")
local Scene = require("@applibs/mesh/tools/scene")

-- What of @applibs/draco is used: decode a Draco stream, return the attributes
-- with the given ids per point (see Draco.decodeAttributes).
export type DracoDecoder = {
	decodeAttributes: (
		data: buffer,
		attributeIds: { number }
	) -> {
		pointCount: number,
		indices: { number },
		attributes: { [number]: { components: number, values: { number } } },
	},
}

export type Options = {
	-- Returns the bytes of an external file the glTF refers to (uri is already
	-- percent-decoded). Needed only for .gltf files with external buffers.
	resolve: ((uri: string) -> (string | buffer)?)?,
	-- Which scene to import (0-based, as in the file). Default: the file's default scene.
	scene: number?,
	-- Decoder for KHR_draco_mesh_compression primitives. Default: require("@applibs/draco"),
	-- loaded only when a primitive needs it.
	draco: DracoDecoder?,
}

type Json = any

type Accessor = {
	data: { number },
	width: number, -- numbers per element
	count: number,
}

type Context = {
	json: Json,
	bin: buffer?,
	resolve: ((uri: string) -> (string | buffer)?)?,
	buffers: { [number]: buffer },
	accessors: { [number]: Accessor },
	scene: Scene.Scene,
	draco: DracoDecoder?,
	-- attributes of the Draco primitive being read, by glTF name
	decoded: { [string]: { components: number, values: { number } } }?,
	pointCount: number,
}

local Gltf = {}

local READERS: { [number]: (buffer, number) -> number } = {
	[5120] = buffer.readi8,
	[5121] = buffer.readu8,
	[5122] = buffer.readi16,
	[5123] = buffer.readu16,
	[5125] = buffer.readu32,
	[5126] = buffer.readf32,
}
local COMPONENT_BYTES: { [number]: number } = { [5120] = 1, [5121] = 1, [5122] = 2, [5123] = 2, [5125] = 4, [5126] = 4 }
local NORMALIZE_DIVISOR: { [number]: number } =
	{ [5120] = 127, [5121] = 255, [5122] = 32767, [5123] = 65535, [5125] = 4294967295 }
local SIGNED: { [number]: boolean } = { [5120] = true, [5122] = true }
local SHAPES: { [string]: { number } } = { -- columns, rows
	SCALAR = { 1, 1 },
	VEC2 = { 1, 2 },
	VEC3 = { 1, 3 },
	VEC4 = { 1, 4 },
	MAT2 = { 2, 2 },
	MAT3 = { 3, 3 },
	MAT4 = { 4, 4 },
}

local GLB_MAGIC = 0x46546C67 -- "glTF"
local CHUNK_JSON = 0x4E4F534A
local CHUNK_BIN = 0x004E4942

-- ── small helpers ─────────────────────────────────────────────────────────

local function list(value: Json): { Json }
	if type(value) == "table" then
		return value :: { Json }
	end
	return {}
end

local function num(value: Json, fallback: number): number
	if type(value) == "number" then
		return value
	end
	return fallback
end

local function fail(message: string): never
	error("gltf: " .. message, 0)
end

local function percentDecode(uri: string): string
	local decoded = string.gsub(uri, "%%(%x%x)", function(hex: string): string
		return string.char(tonumber(hex, 16) :: number)
	end)
	return decoded
end

local function toBuffer(data: string | buffer): buffer
	if typeof(data) == "buffer" then
		return data
	end
	return buffer.fromstring(data :: string)
end

-- ── buffers and accessors ─────────────────────────────────────────────────

local function loadBuffer(ctx: Context, index: number): buffer
	local cached = ctx.buffers[index]
	if cached then
		return cached
	end

	local def: Json = list(ctx.json.buffers)[index + 1]
	if def == nil then
		fail(`buffer {index} doesn't exist`)
	end

	local result: buffer
	local uri = def.uri
	if type(uri) ~= "string" then
		if index == 0 and ctx.bin then
			result = ctx.bin
		else
			fail(`buffer {index} has no uri and isn't the GLB's binary chunk`)
		end
	elseif string.sub(uri, 1, 5) == "data:" then
		local payload = string.match(uri, "^data:[^,]*;base64,(.*)$")
		if payload == nil then
			fail(`buffer {index} uses a data: uri that isn't base64`)
		end
		result = buffer.fromstring(zune.serde.base64.decode(payload :: string))
	else
		local resolve = ctx.resolve
		if resolve == nil then
			fail(`buffer {index} refers to the external file '{uri}'; pass options.resolve to load it`)
		end
		local bytes = (resolve :: (string) -> (string | buffer)?)(percentDecode(uri))
		if bytes == nil then
			fail(`options.resolve returned nothing for '{uri}'`)
		end
		result = toBuffer(bytes :: string | buffer)
	end

	ctx.buffers[index] = result
	return result
end

type View = { buf: buffer, offset: number, length: number, stride: number? }

local function loadView(ctx: Context, index: number): View
	local def: Json = list(ctx.json.bufferViews)[index + 1]
	if def == nil then
		fail(`bufferView {index} doesn't exist`)
	end
	if def.extensions ~= nil and def.extensions.EXT_meshopt_compression ~= nil then
		fail("EXT_meshopt_compression isn't supported")
	end
	local buf = loadBuffer(ctx, num(def.buffer, 0))
	local offset = num(def.byteOffset, 0)
	local length = num(def.byteLength, 0)
	if offset + length > buffer.len(buf) then
		fail(`bufferView {index} reaches past the end of its buffer`)
	end
	local stride = def.byteStride
	return {
		buf = buf,
		offset = offset,
		length = length,
		stride = if type(stride) == "number" and stride > 0 then stride else nil,
	}
end

-- Reads `count` elements of the given shape into `out` (appending numbers).
local function readElements(
	buf: buffer,
	start: number,
	stride: number,
	count: number,
	cols: number,
	rows: number,
	colStride: number,
	ctype: number,
	normalized: boolean,
	out: { number }
)
	local read = READERS[ctype]
	local compBytes = COMPONENT_BYTES[ctype]
	local divisor = if normalized then NORMALIZE_DIVISOR[ctype] else nil
	local signed = SIGNED[ctype] == true
	local n = #out
	for i = 0, count - 1 do
		local base = start + i * stride
		for c = 0, cols - 1 do
			local cbase = base + c * colStride
			for r = 0, rows - 1 do
				local v = read(buf, cbase + r * compBytes)
				if divisor then
					v /= divisor
					if signed and v < -1 then
						v = -1
					end
				end
				n += 1
				out[n] = v
			end
		end
	end
end

local function readAccessor(ctx: Context, index: number): Accessor
	local cached = ctx.accessors[index]
	if cached then
		return cached
	end

	local def: Json = list(ctx.json.accessors)[index + 1]
	if def == nil then
		fail(`accessor {index} doesn't exist`)
	end

	local ctype = num(def.componentType, 0)
	local compBytes = COMPONENT_BYTES[ctype]
	local shape = SHAPES[def.type]
	if compBytes == nil or shape == nil then
		fail(`accessor {index} has an unknown componentType / type`)
	end
	local cols, rows = shape[1], shape[2]
	local width = cols * rows
	local count = num(def.count, 0)
	local normalized = def.normalized == true

	-- matrix columns are padded to 4-byte boundaries
	local colStride = math.ceil(rows * compBytes / 4) * 4
	if cols == 1 then
		colStride = rows * compBytes
	end
	local elementSize = cols * colStride

	local out: { number } = {}
	if def.bufferView ~= nil then
		local view = loadView(ctx, num(def.bufferView, 0))
		local stride = view.stride or elementSize
		local start = view.offset + num(def.byteOffset, 0)
		if count > 0 and start + (count - 1) * stride + elementSize > view.offset + view.length then
			fail(`accessor {index} reaches past the end of its bufferView`)
		end
		readElements(view.buf, start, stride, count, cols, rows, colStride, ctype, normalized, out)
	else
		out = table.create(count * width, 0)
	end

	local sparse: Json = def.sparse
	if sparse ~= nil then
		local sparseCount = num(sparse.count, 0)
		local idxDef: Json = sparse.indices
		local valDef: Json = sparse.values
		local idxType = num(idxDef.componentType, 0)
		if COMPONENT_BYTES[idxType] == nil then
			fail(`accessor {index} has sparse indices of an unknown type`)
		end
		local idxView = loadView(ctx, num(idxDef.bufferView, 0))
		local valView = loadView(ctx, num(valDef.bufferView, 0))

		local indices: { number } = {}
		readElements(
			idxView.buf,
			idxView.offset + num(idxDef.byteOffset, 0),
			COMPONENT_BYTES[idxType],
			sparseCount,
			1,
			1,
			COMPONENT_BYTES[idxType],
			idxType,
			false,
			indices
		)
		local values: { number } = {}
		readElements(
			valView.buf,
			valView.offset + num(valDef.byteOffset, 0),
			elementSize,
			sparseCount,
			cols,
			rows,
			colStride,
			ctype,
			normalized,
			values
		)

		for k = 1, sparseCount do
			local target = indices[k]
			if target >= count then
				fail(`accessor {index} has a sparse index outside its range`)
			end
			for j = 1, width do
				out[target * width + j] = values[(k - 1) * width + j]
			end
		end
	end

	local accessor: Accessor = { data = out, width = width, count = count }
	ctx.accessors[index] = accessor
	return accessor
end

-- ── meshes ────────────────────────────────────────────────────────────────

-- The accessor behind a primitive attribute. For a Draco primitive the values
-- come from the decoded stream; the accessor entry only says whether they are
-- "normalized" integers and of which type.
local function accessorOf(ctx: Context, name: string, index: number): Accessor
	local decoded = ctx.decoded
	if decoded == nil then
		return readAccessor(ctx, index)
	end
	local attr = decoded[name]
	if attr == nil then
		fail(`attribute {name} of a Draco primitive isn't listed in KHR_draco_mesh_compression.attributes`)
	end

	local def: Json = list(ctx.json.accessors)[index + 1]
	local values = attr.values
	if def ~= nil and def.normalized == true then
		local ctype = num(def.componentType, 5126)
		local divisor = NORMALIZE_DIVISOR[ctype]
		if divisor then
			local signed = SIGNED[ctype] == true
			values = table.create(#attr.values)
			for i, v in attr.values do
				v /= divisor
				if signed and v < -1 then
					v = -1
				end
				values[i] = v
			end
		end
	end
	return { data = values, width = attr.components, count = ctx.pointCount }
end

-- The attribute as a flat array, or nil if the primitive doesn't have it.
-- Pass the vertex count to have the accessor's length checked against it.
local function attribute(ctx: Context, attributes: Json, name: string, width: number, vertexCount: number?): { number }?
	local index = attributes[name]
	if type(index) ~= "number" then
		return nil
	end
	local accessor = accessorOf(ctx, name, index)
	if accessor.width ~= width then
		fail(`attribute {name} has {accessor.width} components per element, expected {width}`)
	end
	if vertexCount ~= nil and accessor.count ~= vertexCount then
		fail(`attribute {name} has {accessor.count} elements but POSITION has {vertexCount}`)
	end
	return accessor.data
end

-- Keeps the four strongest influences per vertex out of any number of JOINTS_n / WEIGHTS_n sets.
local function mergeInfluences(
	jointSets: { { number } },
	weightSets: { { number } },
	vertexCount: number
): ({ number }, { number })
	local joints: { number } = table.create(vertexCount * 4, 1)
	local weights: { number } = table.create(vertexCount * 4, 0)

	if #jointSets == 1 then
		local js, ws = jointSets[1], weightSets[1]
		for i = 1, vertexCount * 4 do
			joints[i] = js[i] + 1
			weights[i] = ws[i]
		end
		return joints, weights
	end

	for v = 0, vertexCount - 1 do
		local candJoint: { number } = {}
		local candWeight: { number } = {}
		for s = 1, #jointSets do
			for k = 1, 4 do
				local w = weightSets[s][v * 4 + k]
				if w > 0 then
					-- insertion keeps the candidates sorted by weight, strongest first
					local at = #candWeight + 1
					while at > 1 and candWeight[at - 1] < w do
						candWeight[at] = candWeight[at - 1]
						candJoint[at] = candJoint[at - 1]
						at -= 1
					end
					candWeight[at] = w
					candJoint[at] = jointSets[s][v * 4 + k] + 1
				end
			end
		end
		for k = 1, math.min(4, #candWeight) do
			joints[v * 4 + k] = candJoint[k]
			weights[v * 4 + k] = candWeight[k]
		end
	end
	return joints, weights
end

-- Triangle list (1-based vertex indices) for any triangle-based primitive mode.
local function triangulate(mode: number, source: { number }): { number }
	local out: { number } = {}
	local n = 0
	local count = #source
	if mode == 4 then
		for i = 1, count - count % 3 do
			out[i] = source[i]
		end
		return out
	elseif mode == 5 then
		for i = 1, count - 2 do
			local a, b, c = source[i], source[i + 1], source[i + 2]
			if i % 2 == 0 then
				a, b = b, a
			end
			if a ~= b and b ~= c and a ~= c then
				out[n + 1], out[n + 2], out[n + 3] = a, b, c
				n += 3
			end
		end
	else -- fan
		for i = 2, count - 1 do
			local a, b, c = source[1], source[i], source[i + 1]
			if a ~= b and b ~= c and a ~= c then
				out[n + 1], out[n + 2], out[n + 3] = a, b, c
				n += 3
			end
		end
	end
	return out
end

-- Decodes the Draco stream of a KHR_draco_mesh_compression primitive, leaves its
-- attributes in ctx.decoded (by glTF name) and returns the point indices (0-based).
local function decodeDraco(ctx: Context, ext: Json, meshName: string): { number }
	local ids: Json = ext.attributes
	if type(ext.bufferView) ~= "number" or type(ids) ~= "table" then
		fail(`mesh '{meshName}': KHR_draco_mesh_compression needs a bufferView and attributes`)
	end

	local view = loadView(ctx, ext.bufferView :: number)
	local stream = buffer.create(view.length)
	buffer.copy(stream, 0, view.buf, view.offset, view.length)

	local decoder = ctx.draco
	if decoder == nil then
		decoder = require("@applibs/draco") :: DracoDecoder
		ctx.draco = decoder
	end

	local wanted: { number } = {}
	local nameOfId: { [number]: { string } } = {}
	for name, id in ids :: { [string]: number } do
		if type(id) == "number" then
			table.insert(wanted, id)
			local names = nameOfId[id]
			if names == nil then
				names = {}
				nameOfId[id] = names
			end
			table.insert(names, name)
		end
	end

	local ok, result = pcall((decoder :: DracoDecoder).decodeAttributes, stream, wanted)
	if not ok then
		fail(`mesh '{meshName}': the Draco data couldn't be decoded: {result}`)
	end

	local decoded: { [string]: { components: number, values: { number } } } = {}
	for id, attr in result.attributes do
		local names = nameOfId[id]
		if names then
			for _, name in names do
				decoded[name] = attr
			end
		end
	end
	ctx.decoded = decoded
	ctx.pointCount = result.pointCount
	return result.indices
end

local function readPrimitive(ctx: Context, def: Json, meshName: string): Scene.Primitive?
	local scene = ctx.scene
	local mode = num(def.mode, 4)
	if mode < 4 or mode > 6 then
		Scene.warn(scene, `mesh '{meshName}': skipped a primitive of mode {mode} (only triangles are imported)`)
		return nil
	end
	local draco: Json = if def.extensions ~= nil then def.extensions.KHR_draco_mesh_compression else nil
	local dracoIndices: { number }? = nil
	if draco ~= nil then
		dracoIndices = decodeDraco(ctx, draco, meshName)
	end
	if def.targets ~= nil and #list(def.targets) > 0 then
		Scene.warn(scene, `mesh '{meshName}': morph targets are ignored`)
	end

	local attributes: Json = def.attributes
	if type(attributes) ~= "table" then
		fail(`mesh '{meshName}' has a primitive without attributes`)
	end
	local positions = attribute(ctx, attributes, "POSITION", 3)
	if positions == nil then
		Scene.warn(scene, `mesh '{meshName}': skipped a primitive without POSITION`)
		ctx.decoded = nil
		return nil
	end
	local vertexCount = #positions // 3

	local prim: Scene.Primitive = {
		positions = positions,
		normals = attribute(ctx, attributes, "NORMAL", 3, vertexCount),
		tangents = attribute(ctx, attributes, "TANGENT", 4, vertexCount),
		uvs = attribute(ctx, attributes, "TEXCOORD_0", 2, vertexCount),
		indices = {},
		material = if type(def.material) == "number" then (def.material :: number) + 1 else nil,
	}

	local colorIndex = attributes.COLOR_0
	if type(colorIndex) == "number" then
		local accessor = accessorOf(ctx, "COLOR_0", colorIndex)
		if accessor.count ~= vertexCount or (accessor.width ~= 3 and accessor.width ~= 4) then
			fail(`attribute COLOR_0 must be a VEC3 / VEC4 with one element per vertex`)
		end
		local colors = accessor.data
		if accessor.width == 3 then
			local rgba: { number } = table.create(vertexCount * 4, 1)
			for i = 0, vertexCount - 1 do
				rgba[i * 4 + 1], rgba[i * 4 + 2], rgba[i * 4 + 3] =
					colors[i * 3 + 1], colors[i * 3 + 2], colors[i * 3 + 3]
			end
			colors = rgba
		end
		prim.colors = colors
	end

	local jointSets: { { number } } = {}
	local weightSets: { { number } } = {}
	local set = 0
	while attributes["JOINTS_" .. set] ~= nil do
		local js = attribute(ctx, attributes, "JOINTS_" .. set, 4, vertexCount)
		local ws = attribute(ctx, attributes, "WEIGHTS_" .. set, 4, vertexCount)
		if js == nil or ws == nil then
			Scene.warn(scene, `mesh '{meshName}': JOINTS_{set} without WEIGHTS_{set}; skinning data dropped`)
			jointSets, weightSets = {}, {}
			break
		end
		table.insert(jointSets, js)
		table.insert(weightSets, ws)
		set += 1
	end
	if #jointSets > 0 then
		prim.joints, prim.weights = mergeInfluences(jointSets, weightSets, vertexCount)
	end

	local source: { number }
	if dracoIndices ~= nil then
		source = table.create(#dracoIndices)
		for i, v in dracoIndices do
			if v >= vertexCount then
				fail(`mesh '{meshName}' has a Draco index ({v}) beyond its {vertexCount} points`)
			end
			source[i] = v + 1
		end
	elseif type(def.indices) == "number" then
		local raw = readAccessor(ctx, def.indices).data
		source = table.create(#raw)
		for i, v in raw do
			if v >= vertexCount then
				fail(`mesh '{meshName}' has an index ({v}) beyond its {vertexCount} vertices`)
			end
			source[i] = v + 1
		end
	else
		source = table.create(vertexCount)
		for i = 1, vertexCount do
			source[i] = i
		end
	end
	prim.indices = triangulate(mode, source)
	ctx.decoded = nil
	return prim
end

-- ── scene ─────────────────────────────────────────────────────────────────

local function nodeMatrix(def: Json): Mat4.Mat4
	local matrix = def.matrix
	if type(matrix) == "table" and #matrix == 16 then
		return Mat4.fromArray(matrix :: { number })
	end
	return Mat4.compose(
		if type(def.translation) == "table" then def.translation :: { number } else nil,
		if type(def.rotation) == "table" then def.rotation :: { number } else nil,
		if type(def.scale) == "table" then def.scale :: { number } else nil
	)
end

local function parseJson(text: string): Json
	if string.sub(text, 1, 3) == "\239\187\191" then
		text = string.sub(text, 4)
	end
	local last = #text
	while last > 0 do
		local b = string.byte(text, last)
		if b == 0 or b == 32 or b == 9 or b == 10 or b == 13 then
			last -= 1
		else
			break
		end
	end
	text = string.sub(text, 1, last)
	local ok, result = pcall(zune.serde.json.decode, text)
	if not ok then
		fail("the JSON part isn't valid: " .. tostring(result))
	end
	if type(result) ~= "table" then
		fail("the JSON part isn't an object")
	end
	return result
end

-- Splits a .glb into its JSON text and optional binary chunk.
local function readGlb(data: buffer): (string?, buffer?)
	local total = buffer.len(data)
	if total < 20 then
		fail("the GLB is truncated")
	end
	local version = buffer.readu32(data, 4)
	if version ~= 2 then
		fail(`GLB version {version} isn't supported (expected 2)`)
	end
	local length = math.min(buffer.readu32(data, 8), total)

	local jsonText: string? = nil
	local bin: buffer? = nil
	local pos = 12
	while pos + 8 <= length do
		local chunkLength = buffer.readu32(data, pos)
		local chunkType = buffer.readu32(data, pos + 4)
		local body = pos + 8
		if body + chunkLength > length then
			fail("a GLB chunk reaches past the end of the file")
		end
		if chunkType == CHUNK_JSON and jsonText == nil then
			jsonText = buffer.readstring(data, body, chunkLength)
		elseif chunkType == CHUNK_BIN and bin == nil then
			local copy = buffer.create(chunkLength)
			buffer.copy(copy, 0, data, body, chunkLength)
			bin = copy
		end
		pos = body + chunkLength + (4 - chunkLength % 4) % 4
	end
	return jsonText, bin
end

-- True when the bytes start like a .glb container.
function Gltf.isGlb(data: string | buffer): boolean
	local buf = toBuffer(data)
	return buffer.len(buf) >= 4 and buffer.readu32(buf, 0) == GLB_MAGIC
end

function Gltf.parse(data: string | buffer, options: Options?): Scene.Scene
	local opts: Options = options or {}
	local buf = toBuffer(data)

	local jsonText: string?
	local bin: buffer? = nil
	if Gltf.isGlb(buf) then
		jsonText, bin = readGlb(buf)
		if jsonText == nil then
			fail("the GLB has no JSON chunk")
		end
	else
		jsonText = buffer.tostring(buf)
	end
	local json = parseJson(jsonText :: string)

	local asset: Json = json.asset
	if type(asset) == "table" and type(asset.version) == "string" and string.sub(asset.version, 1, 1) ~= "2" then
		fail(`glTF version '{asset.version}' isn't supported (expected 2.x)`)
	end
	for _, name in list(json.extensionsRequired) do
		if name == "EXT_meshopt_compression" then
			fail(`{name} isn't supported`)
		end
	end

	local scene = Scene.new("gltf")
	scene.unitMeters = 1
	local ctx: Context = {
		json = json,
		bin = bin,
		resolve = opts.resolve,
		buffers = {},
		accessors = {},
		scene = scene,
		draco = opts.draco,
		decoded = nil,
		pointCount = 0,
	}

	-- materials
	for i, def in list(json.materials) do
		local pbr: Json = def.pbrMetallicRoughness
		local factor: { number }? = nil
		if type(pbr) == "table" and type(pbr.baseColorFactor) == "table" then
			factor = pbr.baseColorFactor :: { number }
		end
		scene.materials[i] =
			{ name = if type(def.name) == "string" then def.name else `Material{i - 1}`, baseColor = factor }
	end

	-- meshes
	for i, def in list(json.meshes) do
		local name = if type(def.name) == "string" then def.name else `Mesh{i - 1}`
		local primitives: { Scene.Primitive } = {}
		for _, primDef in list(def.primitives) do
			local prim = readPrimitive(ctx, primDef, name)
			if prim then
				table.insert(primitives, prim)
			end
		end
		scene.meshes[i] = { name = name, primitives = primitives }
	end

	-- nodes
	local nodeDefs = list(json.nodes)
	for i, def in nodeDefs do
		local children: { number } = {}
		for _, child in list(def.children) do
			table.insert(children, num(child, 0) + 1)
		end
		local matrix = nodeMatrix(def)
		scene.nodes[i] = {
			name = if type(def.name) == "string" then def.name else `Node{i - 1}`,
			parent = nil,
			children = children,
			matrix = matrix,
			world = matrix,
			mesh = if type(def.mesh) == "number" then (def.mesh :: number) + 1 else nil,
			skin = if type(def.skin) == "number" then (def.skin :: number) + 1 else nil,
		}
		if def.extensions ~= nil and def.extensions.EXT_mesh_gpu_instancing ~= nil then
			Scene.warn(scene, `node '{scene.nodes[i].name}': GPU instancing is ignored (the mesh is imported once)`)
		end
	end
	for i, node in scene.nodes do
		for _, childIndex in node.children do
			local child = scene.nodes[childIndex]
			if child == nil then
				fail(`node {i - 1} has a child ({childIndex - 1}) that doesn't exist`)
			end
			child.parent = i
		end
	end

	-- roots
	local sceneDefs = list(json.scenes)
	local sceneIndex = opts.scene or num(json.scene, 0)
	local sceneDef: Json = sceneDefs[sceneIndex + 1]
	if sceneDef ~= nil then
		for _, nodeIndex in list(sceneDef.nodes) do
			table.insert(scene.roots, num(nodeIndex, 0) + 1)
		end
	else
		for i, node in scene.nodes do
			if node.parent == nil then
				table.insert(scene.roots, i)
			end
		end
	end

	-- skins
	for i, def in list(json.skins) do
		local joints: { number } = {}
		for _, nodeIndex in list(def.joints) do
			table.insert(joints, num(nodeIndex, 0) + 1)
		end

		local inverseBind: { Mat4.Mat4 } = {}
		if type(def.inverseBindMatrices) == "number" then
			local accessor = readAccessor(ctx, def.inverseBindMatrices)
			if accessor.width ~= 16 or accessor.count < #joints then
				fail(`skin {i - 1}: inverseBindMatrices doesn't hold {#joints} matrices`)
			end
			for j = 1, #joints do
				inverseBind[j] = Mat4.fromArray(accessor.data, (j - 1) * 16 + 1)
			end
		else
			for j = 1, #joints do
				inverseBind[j] = Mat4.identity()
			end
		end
		scene.skins[i] = {
			name = if type(def.name) == "string" then def.name else `Skin{i - 1}`,
			joints = joints,
			inverseBindMatrices = inverseBind,
		}
	end

	Scene.updateWorld(scene)
	return scene
end

return Gltf
