--!strict
-- importers/fbxscene.luau - FBX 7.x (binary or ASCII) -> Scene. Internal:
-- fbx.luau is the parser to use.
--
-- Reads the model hierarchy (with FBX's full transform stack: translation,
-- rotation offset / pivot, pre / post rotation, Euler order, scaling pivot ...),
-- mesh geometry with every per-corner layer (normals, the first UV set, vertex
-- colors, tangents + binormals, materials) split into indexed vertices,
-- and skins (Deformer Skin -> Cluster -> bone Model) as top-four joint
-- influences per vertex plus inverse bind matrices.
--
-- The scene comes out right-handed and Y-up whatever axes the file declares
-- (GlobalSettings UpAxis / FrontAxis), with bottom-left UVs flipped to the
-- top-left origin the rest of the library uses. Units are not touched;
-- scene.unitMeters says what one unit is (UnitScaleFactor / 100).
--
-- Not read: animation, blend shapes, NURBS / lines, FBX older than 7.0,
-- UV sets beyond the first. Polygons with more than 3 corners are triangulated
-- as fans, which is exact for convex faces (quads included).

local Mat4 = require("@applibs/mesh/tools/mat4")
local Scene = require("@applibs/mesh/tools/scene")
local Tree = require("./fbxtree")
local FbxBinary = require("./fbxbinary")
local FbxAscii = require("./fbxascii")

type Node = Tree.Node
type Prop = Tree.Prop
type Mat4 = Mat4.Mat4

local Fbx = {}

-- ── small helpers ─────────────────────────────────────────────────────────

local function toBuffer(data: string | buffer): buffer
	if typeof(data) == "buffer" then
		return data
	end
	return buffer.fromstring(data :: string)
end

-- "Cube\0\1Model" (binary) or "Model::Cube" (ASCII) -> "Cube"
local function cleanName(raw: string): string
	local sep = string.find(raw, "\0\1", 1, true)
	if sep then
		return string.sub(raw, 1, sep - 1)
	end
	local _, e = string.find(raw, "::", 1, true)
	if e then
		return string.sub(raw, e + 1)
	end
	return raw
end

type Props = { [string]: { Prop } }

-- Properties70 as name -> the values after the four descriptor fields.
local function properties(node: Node): Props
	local out: Props = {}
	local block = Tree.child(node, "Properties70")
	if block then
		for _, p in block.children do
			local key = p.props[1]
			if p.name == "P" and type(key) == "string" then
				local values: { Prop } = {}
				for i = 5, #p.props do
					table.insert(values, p.props[i])
				end
				out[key] = values
			end
		end
	end
	return out
end

local function propNumber(props: Props, name: string, index: number, fallback: number): number
	local values = props[name]
	if values then
		local v = values[index]
		if type(v) == "number" then
			return v
		end
	end
	return fallback
end

local function vec3(props: Props, name: string, dx: number, dy: number, dz: number): { number }
	return { propNumber(props, name, 1, dx), propNumber(props, name, 2, dy), propNumber(props, name, 3, dz) }
end

local function isIdentity(m: Mat4): boolean
	local id = Mat4.identity()
	for i = 1, 16 do
		if math.abs(m[i] - id[i]) > 1e-12 then
			return false
		end
	end
	return true
end

local function chain(list: { Mat4 }): Mat4
	local m = list[1]
	for i = 2, #list do
		m = Mat4.multiply(m, list[i])
	end
	return m
end

local function translate(v: { number }): Mat4
	return Mat4.translation(v[1], v[2], v[3])
end

-- FBX's local transform:
-- T * Roff * Rp * Rpre * R * Rpost^-1 * Rp^-1 * Soff * Sp * S * Sp^-1
local function localMatrix(p: Props): Mat4
	local t = vec3(p, "Lcl Translation", 0, 0, 0)
	local r = vec3(p, "Lcl Rotation", 0, 0, 0)
	local s = vec3(p, "Lcl Scaling", 1, 1, 1)
	local roff = vec3(p, "RotationOffset", 0, 0, 0)
	local rp = vec3(p, "RotationPivot", 0, 0, 0)
	local pre = vec3(p, "PreRotation", 0, 0, 0)
	local post = vec3(p, "PostRotation", 0, 0, 0)
	local soff = vec3(p, "ScalingOffset", 0, 0, 0)
	local sp = vec3(p, "ScalingPivot", 0, 0, 0)
	local order = propNumber(p, "RotationOrder", 1, 0)

	local rotation = Mat4.fromEuler(r[1], r[2], r[3], order)
	local postInverse = Mat4.transpose(Mat4.fromEuler(post[1], post[2], post[3], 0))
	return chain({
		translate(t),
		translate(roff),
		translate(rp),
		Mat4.fromEuler(pre[1], pre[2], pre[3], 0),
		rotation,
		postInverse,
		translate({ -rp[1], -rp[2], -rp[3] }),
		translate(soff),
		translate(sp),
		Mat4.scaling(s[1], s[2], s[3]),
		translate({ -sp[1], -sp[2], -sp[3] }),
	})
end

-- The transform FBX applies to a mesh's vertices before its node transform.
local function geometricMatrix(p: Props): Mat4
	local t = vec3(p, "GeometricTranslation", 0, 0, 0)
	local r = vec3(p, "GeometricRotation", 0, 0, 0)
	local s = vec3(p, "GeometricScaling", 1, 1, 1)
	return chain({ translate(t), Mat4.fromEuler(r[1], r[2], r[3], 0), Mat4.scaling(s[1], s[2], s[3]) })
end

-- ── axes ──────────────────────────────────────────────────────────────────

local function axisVector(axis: number, sign: number): { number }
	local v = { 0, 0, 0 }
	v[math.clamp(axis, 0, 2) + 1] = if sign < 0 then -1 else 1
	return v
end

-- Rotation taking the file's axes to right-handed Y-up. Like Blender's
-- importer it trusts UpAxis and FrontAxis; the right axis is up x front.
local function axisMatrix(props: Props): Mat4
	local up = axisVector(propNumber(props, "UpAxis", 1, 1), propNumber(props, "UpAxisSign", 1, 1))
	local front = axisVector(propNumber(props, "FrontAxis", 1, 2), propNumber(props, "FrontAxisSign", 1, 1))
	local right = {
		up[2] * front[3] - up[3] * front[2],
		up[3] * front[1] - up[1] * front[3],
		up[1] * front[2] - up[2] * front[1],
	}
	if right[1] == 0 and right[2] == 0 and right[3] == 0 then
		return Mat4.identity() -- up and front are the same axis: nonsense, keep the data as it is
	end
	return {
		right[1],
		up[1],
		front[1],
		0,
		right[2],
		up[2],
		front[2],
		0,
		right[3],
		up[3],
		front[3],
		0,
		0,
		0,
		0,
		1,
	}
end

-- ── connections ───────────────────────────────────────────────────────────

type Link = { id: number, kind: string, prop: string }

type Object = { kind: string, sub: string, node: Node }

type Index = {
	objects: { [number]: Object },
	childrenOf: { [number]: { Link } }, -- parent id -> objects connected to it, in file order
	parentsOf: { [number]: { Link } },
}

local function buildIndex(root: Node): Index
	local index: Index = { objects = {}, childrenOf = {}, parentsOf = {} }

	local objects = Tree.child(root, "Objects")
	if objects then
		for _, node in objects.children do
			local id = node.props[1]
			if type(id) == "number" then
				index.objects[id] = { kind = node.name, sub = Tree.string(node, 3, ""), node = node }
			end
		end
	end

	local connections = Tree.child(root, "Connections")
	if connections then
		for _, c in connections.children do
			if c.name == "C" then
				local kind = Tree.string(c, 1, "")
				local child = Tree.number(c, 2, -1)
				local parent = Tree.number(c, 3, -1)
				local prop = Tree.string(c, 4, "")
				local down = index.childrenOf[parent]
				if down == nil then
					down = {}
					index.childrenOf[parent] = down
				end
				table.insert(down, { id = child, kind = kind, prop = prop })
				local up = index.parentsOf[child]
				if up == nil then
					up = {}
					index.parentsOf[child] = up
				end
				table.insert(up, { id = parent, kind = kind, prop = prop })
			end
		end
	end
	return index
end

local NO_LINKS: { Link } = {}

local function linksDown(index: Index, id: number): { Link }
	local list = index.childrenOf[id]
	if list == nil then
		return NO_LINKS
	end
	return list
end

local function linksUp(index: Index, id: number): { Link }
	local list = index.parentsOf[id]
	if list == nil then
		return NO_LINKS
	end
	return list
end

-- Objects of the given kind connected under `parentId`.
local function connected(index: Index, parentId: number, kind: string): { number }
	local out: { number } = {}
	for _, link in linksDown(index, parentId) do
		local object = index.objects[link.id]
		if object and object.kind == kind and link.kind == "OO" then
			table.insert(out, link.id)
		end
	end
	return out
end

-- ── geometry ──────────────────────────────────────────────────────────────

type Layer = {
	mapping: string,
	reference: string,
	values: { number },
	indices: { number }?,
	width: number,
	seen: { [string]: number },
	canon: { [number]: number },
}

local function readLayer(geometry: Node, nodeName: string, valuesName: string, indexName: string, width: number): Layer?
	local node = Tree.child(geometry, nodeName)
	if node == nil then
		return nil
	end
	local values = Tree.childArray(node, valuesName)
	if values == nil or #values == 0 then
		return nil
	end
	local mappingNode = Tree.child(node, "MappingInformationType")
	local referenceNode = Tree.child(node, "ReferenceInformationType")
	local reference = if referenceNode then Tree.string(referenceNode, 1, "Direct") else "Direct"
	local indices = Tree.childArray(node, indexName)
	if reference == "Direct" then
		indices = nil
	end
	return {
		mapping = if mappingNode then Tree.string(mappingNode, 1, "") else "",
		reference = reference,
		values = values,
		indices = indices,
		width = width,
		seen = {},
		canon = {},
	}
end

-- Which element (0-based) of the layer applies to this polygon corner; nil when it has none.
local function elementAt(layer: Layer, corner: number, controlPoint: number, polygon: number): number?
	local e: number
	local mapping = layer.mapping
	if mapping == "ByPolygonVertex" then
		e = corner
	elseif mapping == "ByVertice" or mapping == "ByVertex" then
		e = controlPoint
	elseif mapping == "ByPolygon" then
		e = polygon
	elseif mapping == "AllSame" then
		e = 0
	else
		return nil
	end
	local indices = layer.indices
	if indices then
		local mapped = indices[e + 1]
		if mapped == nil or mapped < 0 then
			return nil
		end
		e = mapped
	end
	if (e + 1) * layer.width > #layer.values then
		return nil
	end
	return e
end

-- Elements with identical values share one id, so exporters that write every
-- corner's normal separately still end up with welded vertices.
local function canonical(layer: Layer, e: number): number
	local known = layer.canon[e]
	if known then
		return known
	end
	local base = e * layer.width
	local values = layer.values
	local key: string
	if layer.width == 2 then
		key = string.format("%.9g,%.9g", values[base + 1], values[base + 2])
	elseif layer.width == 3 then
		key = string.format("%.9g,%.9g,%.9g", values[base + 1], values[base + 2], values[base + 3])
	else
		key =
			string.format("%.9g,%.9g,%.9g,%.9g", values[base + 1], values[base + 2], values[base + 3], values[base + 4])
	end
	local first = layer.seen[key]
	if first == nil then
		layer.seen[key] = e
		first = e
	end
	layer.canon[e] = first :: number
	return first :: number
end

-- Keeps only the vertices a group of triangles uses.
local function compact(prim: Scene.Primitive, triangles: { number }): Scene.Primitive
	local remap: { [number]: number } = {}
	local order: { number } = {}
	local indices: { number } = table.create(#triangles)
	for i, v in triangles do
		local mapped = remap[v]
		if mapped == nil then
			table.insert(order, v)
			mapped = #order
			remap[v] = mapped
		end
		indices[i] = mapped :: number
	end

	local function gather(source: { number }?, width: number): { number }?
		if source == nil then
			return nil
		end
		local out: { number } = table.create(#order * width)
		for k, v in order do
			for j = 1, width do
				out[(k - 1) * width + j] = source[(v - 1) * width + j]
			end
		end
		return out
	end

	return {
		positions = gather(prim.positions, 3) :: { number },
		normals = gather(prim.normals, 3),
		tangents = gather(prim.tangents, 4),
		uvs = gather(prim.uvs, 2),
		colors = gather(prim.colors, 4),
		joints = gather(prim.joints, 4),
		weights = gather(prim.weights, 4),
		indices = indices,
		material = prim.material,
	}
end

-- Joint influences per control point: the four strongest, kept sorted.
type Influences = { joints: { number }, weights: { number } }

local function addInfluence(inf: Influences, controlPoint: number, joint: number, weight: number)
	if weight <= 0 then
		return
	end
	local base = controlPoint * 4
	local ws, js = inf.weights, inf.joints
	-- find the slot: first one that is weaker, shifting the rest down
	for k = 1, 4 do
		if weight > ws[base + k] then
			for j = 4, k + 1, -1 do
				ws[base + j], js[base + j] = ws[base + j - 1], js[base + j - 1]
			end
			ws[base + k], js[base + k] = weight, joint
			return
		end
	end
end

type GeometryResult = {
	primitives: { Scene.Primitive },
	slots: { number }, -- material slot (0-based) of each primitive
}

-- Splits a Geometry node into indexed primitives, one per material slot.
local function buildGeometry(geometry: Node, influences: Influences?): GeometryResult?
	local points = Tree.childArray(geometry, "Vertices")
	local pvi = Tree.childArray(geometry, "PolygonVertexIndex")
	if points == nil or pvi == nil or #pvi == 0 then
		return nil
	end

	local normalLayer = readLayer(geometry, "LayerElementNormal", "Normals", "NormalsIndex", 3)
	local uvLayer = readLayer(geometry, "LayerElementUV", "UV", "UVIndex", 2)
	local colorLayer = readLayer(geometry, "LayerElementColor", "Colors", "ColorIndex", 4)
	local tangentLayer = readLayer(geometry, "LayerElementTangent", "Tangents", "TangentsIndex", 3)
	local binormalLayer = readLayer(geometry, "LayerElementBinormal", "Binormals", "BinormalsIndex", 3)

	local materialNode = Tree.child(geometry, "LayerElementMaterial")
	local materials: { number }? = nil
	local materialMapping = ""
	if materialNode then
		materials = Tree.childArray(materialNode, "Materials")
		local m = Tree.child(materialNode, "MappingInformationType")
		materialMapping = if m then Tree.string(m, 1, "") else ""
	end

	local positions: { number } = {}
	local normals: { number }? = if normalLayer then {} else nil
	local uvs: { number }? = if uvLayer then {} else nil
	local colors: { number }? = if colorLayer then {} else nil
	local tangents: { number }? = if tangentLayer then {} else nil
	local joints: { number }? = if influences then {} else nil
	local weights: { number }? = if influences then {} else nil
	local pool: { [string]: number } = {}
	local vertexCount = 0

	local function vertexAt(corner: number, polygon: number): number
		-- corner: 1-based position in PolygonVertexIndex
		local raw = pvi[corner]
		local cp = if raw < 0 then -raw - 1 else raw
		local c0 = corner - 1

		local ne = if normalLayer then elementAt(normalLayer, c0, cp, polygon) else nil
		local ue = if uvLayer then elementAt(uvLayer, c0, cp, polygon) else nil
		local ce = if colorLayer then elementAt(colorLayer, c0, cp, polygon) else nil
		local te = if tangentLayer then elementAt(tangentLayer, c0, cp, polygon) else nil
		local be = if binormalLayer then elementAt(binormalLayer, c0, cp, polygon) else nil

		local nk = if normalLayer and ne then canonical(normalLayer, ne) else -1
		local uk = if uvLayer and ue then canonical(uvLayer, ue) else -1
		local ck = if colorLayer and ce then canonical(colorLayer, ce) else -1
		local tk = if tangentLayer and te then canonical(tangentLayer, te) else -1
		local bk = if binormalLayer and be then canonical(binormalLayer, be) else -1

		local key = `{cp}:{nk}:{uk}:{ck}:{tk}:{bk}`
		local existing = pool[key]
		if existing then
			return existing
		end

		vertexCount += 1
		local at = vertexCount - 1
		if cp * 3 + 3 > #points then
			error("fbx: a polygon refers to a vertex that doesn't exist", 0)
		end
		positions[at * 3 + 1], positions[at * 3 + 2], positions[at * 3 + 3] =
			points[cp * 3 + 1], points[cp * 3 + 2], points[cp * 3 + 3]

		local nx, ny, nz = 0, 0, 0
		if normals and normalLayer then
			if ne then
				local b = ne * 3
				nx, ny, nz = normalLayer.values[b + 1], normalLayer.values[b + 2], normalLayer.values[b + 3]
			end
			normals[at * 3 + 1], normals[at * 3 + 2], normals[at * 3 + 3] = nx, ny, nz
		end
		if uvs and uvLayer then
			local u, v = 0, 0
			if ue then
				u, v = uvLayer.values[ue * 2 + 1], 1 - uvLayer.values[ue * 2 + 2]
			end
			uvs[at * 2 + 1], uvs[at * 2 + 2] = u, v
		end
		if colors and colorLayer then
			local r, g, b, a = 1, 1, 1, 1
			if ce then
				local base = ce * 4
				r, g, b, a =
					colorLayer.values[base + 1],
					colorLayer.values[base + 2],
					colorLayer.values[base + 3],
					colorLayer.values[base + 4]
			end
			colors[at * 4 + 1], colors[at * 4 + 2], colors[at * 4 + 3], colors[at * 4 + 4] = r, g, b, a
		end
		if tangents and tangentLayer then
			local tx, ty, tz, w = 1, 0, 0, 1
			if te then
				local base = te * 3
				tx, ty, tz = tangentLayer.values[base + 1], tangentLayer.values[base + 2], tangentLayer.values[base + 3]
				if binormalLayer and be and normals then
					-- handedness: does cross(normal, tangent) point along the binormal?
					local bb = be * 3
					local cx = ny * tz - nz * ty
					local cy = nz * tx - nx * tz
					local cz = nx * ty - ny * tx
					local dot = cx * binormalLayer.values[bb + 1]
						+ cy * binormalLayer.values[bb + 2]
						+ cz * binormalLayer.values[bb + 3]
					if dot < 0 then
						w = -1
					end
				end
			end
			tangents[at * 4 + 1], tangents[at * 4 + 2], tangents[at * 4 + 3], tangents[at * 4 + 4] = tx, ty, tz, w
		end
		if influences and joints and weights then
			for k = 1, 4 do
				joints[at * 4 + k] = influences.joints[cp * 4 + k]
				weights[at * 4 + k] = influences.weights[cp * 4 + k]
			end
		end

		pool[key] = vertexCount
		return vertexCount
	end

	local groups: { [number]: { number } } = {}
	local slotList: { number } = {}
	local polygon = 0
	local first = 1
	local corners: { number } = {}
	for i = 1, #pvi do
		if pvi[i] < 0 then
			local count = i - first + 1
			if count >= 3 then
				-- material slot of this polygon
				local slot = 0
				if materials then
					if materialMapping == "ByPolygon" then
						slot = materials[polygon + 1] or 0
					elseif materialMapping == "AllSame" then
						slot = materials[1] or 0
					end
				end
				local group = groups[slot]
				if group == nil then
					group = {}
					groups[slot] = group
					table.insert(slotList, slot)
				end

				table.clear(corners)
				for c = first, i do
					corners[c - first + 1] = vertexAt(c, polygon)
				end
				for j = 2, count - 1 do
					local a, b, c = corners[1], corners[j], corners[j + 1]
					if a ~= b and b ~= c and a ~= c then
						table.insert(group, a)
						table.insert(group, b)
						table.insert(group, c)
					end
				end
			end
			polygon += 1
			first = i + 1
		end
	end

	if vertexCount == 0 then
		return nil
	end

	table.sort(slotList)
	local whole: Scene.Primitive = {
		positions = positions,
		normals = normals,
		tangents = tangents,
		uvs = uvs,
		colors = colors,
		joints = joints,
		weights = weights,
		indices = {},
	}
	local result: GeometryResult = { primitives = {}, slots = {} }
	for _, slot in slotList do
		local triangles = groups[slot]
		if #triangles > 0 then
			if #slotList == 1 then
				whole.indices = triangles
				table.insert(result.primitives, whole)
			else
				table.insert(result.primitives, compact(whole, triangles))
			end
			table.insert(result.slots, slot)
		end
	end
	return result
end

-- ── the scene ─────────────────────────────────────────────────────────────

local function build(root: Node): Scene.Scene
	local scene = Scene.new("fbx")
	local index = buildIndex(root)

	local settings = Tree.child(root, "GlobalSettings")
	local globals: Props = if settings then properties(settings) else {}
	local axes = axisMatrix(globals)
	scene.unitMeters = propNumber(globals, "UnitScaleFactor", 1, 1) / 100

	-- materials, in file order
	local materialIndex: { [number]: number } = {}
	local objects = Tree.child(root, "Objects")
	if objects then
		for _, node in objects.children do
			local id = node.props[1]
			if node.name == "Material" and type(id) == "number" then
				local p = properties(node)
				local diffuse = p.DiffuseColor
				local color: { number }? = nil
				if diffuse and type(diffuse[1]) == "number" then
					color = {
						propNumber(p, "DiffuseColor", 1, 1),
						propNumber(p, "DiffuseColor", 2, 1),
						propNumber(p, "DiffuseColor", 3, 1),
						propNumber(p, "Opacity", 1, 1),
					}
				end
				table.insert(scene.materials, { name = cleanName(Tree.string(node, 2, "Material")), baseColor = color })
				materialIndex[id] = #scene.materials
			end
		end
	end

	-- one scene node per Model, in file order
	local nodeOf: { [number]: number } = {}
	local modelIds: { number } = {}
	local modelProps: { [number]: Props } = {}
	local subOfNode: { [number]: string } = {}
	if objects then
		for _, node in objects.children do
			local id = node.props[1]
			if node.name == "Model" and type(id) == "number" then
				local p = properties(node)
				local matrix = localMatrix(p)
				table.insert(scene.nodes, {
					name = cleanName(Tree.string(node, 2, "Model")),
					parent = nil,
					children = {},
					matrix = matrix,
					world = matrix,
					mesh = nil,
					skin = nil,
				})
				nodeOf[id] = #scene.nodes
				table.insert(modelIds, id)
				modelProps[id] = p
				subOfNode[#scene.nodes] = Tree.string(node, 3, "")
			end
		end
	end

	for _, id in modelIds do
		local nodeIndex = nodeOf[id]
		local parentIndex: number? = nil
		for _, link in linksUp(index, id) do
			if link.kind == "OO" and nodeOf[link.id] ~= nil then
				parentIndex = nodeOf[link.id]
				break
			end
		end
		if parentIndex then
			scene.nodes[nodeIndex].parent = parentIndex
			table.insert(scene.nodes[parentIndex].children, nodeIndex)
		else
			table.insert(scene.roots, nodeIndex)
			-- the axis conversion is applied once, at the top of every hierarchy
			scene.nodes[nodeIndex].matrix = Mat4.multiply(axes, scene.nodes[nodeIndex].matrix)
		end
	end
	Scene.updateWorld(scene)

	-- geometry and skins
	local meshOfGeometry: { [number]: number } = {}
	local skinOfGeometry: { [number]: number } = {}

	for _, modelId in modelIds do
		local nodeIndex = nodeOf[modelId]
		local node = scene.nodes[nodeIndex]

		local geometryId = connected(index, modelId, "Geometry")[1]
		local geometryObject = if geometryId then index.objects[geometryId] else nil
		if geometryId and geometryObject and geometryObject.sub == "Mesh" then
			if meshOfGeometry[geometryId] == nil then
				local geometryNode = geometryObject.node

				-- skin: Deformer(Skin) -> Cluster(s) -> bone Model(s)
				local skinId = nil
				for _, id in connected(index, geometryId, "Deformer") do
					if index.objects[id].sub == "Skin" then
						skinId = id
						break
					end
				end

				local joints: { number } = {}
				local clusters: { Node } = {}
				local boneNodes: { number } = {}
				if skinId then
					for _, clusterId in connected(index, skinId, "Deformer") do
						local clusterObject = index.objects[clusterId]
						if clusterObject.sub == "Cluster" then
							local boneModel: number? = nil
							for _, link in linksDown(index, clusterId) do
								if link.kind == "OO" and nodeOf[link.id] ~= nil then
									boneModel = nodeOf[link.id]
									break
								end
							end
							if boneModel then
								table.insert(clusters, clusterObject.node)
								table.insert(boneNodes, boneModel :: number)
							else
								Scene.warn(scene, `skin of '{node.name}': a cluster has no bone attached; ignored`)
							end
						end
					end
				end

				local influences: Influences? = nil
				local control = Tree.childArray(geometryNode, "Vertices")
				if #clusters > 0 and control then
					local count = #control // 3
					influences = { joints = table.create(count * 4, 1), weights = table.create(count * 4, 0) }
					for j, cluster in clusters do
						local indexes = Tree.childArray(cluster, "Indexes")
						local weights = Tree.childArray(cluster, "Weights")
						if indexes and weights then
							for k = 1, math.min(#indexes, #weights) do
								local cp = indexes[k]
								if cp >= 0 and cp < count then
									addInfluence(influences :: Influences, cp, j, weights[k])
								end
							end
						end
					end
				end

				local geometric = geometricMatrix(modelProps[modelId])
				local bake = geometric
				local skinIndex: number? = nil
				if influences and #clusters > 0 then
					-- The mesh at bind time, in the converted space: the mesh node's own world
					-- transform. (The cluster's "Transform" is not used: it is meant to be exactly this,
					-- but Blender writes inverse(TransformLink) * mesh there instead, which drops the
					-- armature's scale and moves the vertices away from the bones.)
					bake = Mat4.multiply(node.world, geometric)

					local inverseBind: { Mat4 } = {}
					for j, cluster in clusters do
						joints[j] = boneNodes[j]
						local linkArray = Tree.childArray(cluster, "TransformLink")
						local link = if linkArray and #linkArray >= 16 then Mat4.fromArray(linkArray) else nil
						local bindWorld: Mat4 = if link
							then Mat4.multiply(axes, link)
							else scene.nodes[boneNodes[j]].world
						local ibm = Mat4.invert(bindWorld)
						if ibm == nil then
							Scene.warn(
								scene,
								`bone '{scene.nodes[boneNodes[j]].name}' has a singular bind matrix; using the identity`
							)
							ibm = Mat4.identity()
						end
						inverseBind[j] = ibm :: Mat4
					end

					-- parents of the bones that carry no weights still belong to the rig
					local present: { [number]: boolean } = {}
					for _, nodeId in joints do
						present[nodeId] = true
					end
					for j = 1, #clusters do
						local ancestor = scene.nodes[boneNodes[j]].parent
						while ancestor ~= nil and not present[ancestor] do
							local sub = subOfNode[ancestor]
							if sub ~= "LimbNode" then
								break
							end
							present[ancestor] = true
							table.insert(joints, ancestor)
							local world = Mat4.invert(scene.nodes[ancestor].world)
							table.insert(inverseBind, world or Mat4.identity())
							ancestor = scene.nodes[ancestor].parent
						end
					end

					table.insert(
						scene.skins,
						{
							name = cleanName(Tree.string(index.objects[skinId :: number].node, 2, "Skin")),
							joints = joints,
							inverseBindMatrices = inverseBind,
						}
					)
					skinIndex = #scene.skins
				end

				local built = buildGeometry(geometryNode, if skinIndex then influences else nil)
				if built then
					local slotMaterials: { number } = {}
					for _, link in linksDown(index, modelId) do
						if link.kind == "OO" and materialIndex[link.id] ~= nil then
							table.insert(slotMaterials, materialIndex[link.id])
						end
					end

					local primitives: { Scene.Primitive } = {}
					for k, prim in built.primitives do
						local transformed = if isIdentity(bake) then prim else Scene.transformPrimitive(prim, bake)
						transformed.material = slotMaterials[built.slots[k] + 1]
						table.insert(primitives, transformed)
					end
					table.insert(
						scene.meshes,
						{ name = cleanName(Tree.string(geometryNode, 2, "Geometry")), primitives = primitives }
					)
					meshOfGeometry[geometryId] = #scene.meshes
					if skinIndex then
						skinOfGeometry[geometryId] = skinIndex
					end
				else
					Scene.warn(scene, `geometry of '{node.name}' has no polygons`)
				end
			end

			local meshIndex = meshOfGeometry[geometryId]
			if meshIndex then
				node.mesh = meshIndex
				node.skin = skinOfGeometry[geometryId]
			end
		end
	end

	return scene
end

-- True when the bytes look like an FBX file (binary or ASCII).
function Fbx.isFbx(data: string | buffer): boolean
	local buf = toBuffer(data)
	if FbxBinary.isBinary(buf) then
		return true
	end
	return FbxAscii.isAscii(buffer.readstring(buf, 0, math.min(buffer.len(buf), 4096)))
end

function Fbx.parse(data: string | buffer): Scene.Scene
	local buf = toBuffer(data)
	local root: Node
	local version: number
	if FbxBinary.isBinary(buf) then
		local parsed = FbxBinary.parse(buf)
		root, version = parsed.root, parsed.version
	else
		local text = buffer.tostring(buf)
		if not FbxAscii.isAscii(text) then
			error("fbx: this isn't an FBX file", 0)
		end
		local parsed = FbxAscii.parse(text)
		root, version = parsed.root, parsed.version
	end
	if version ~= 0 and version < 7000 then
		error(`fbx: version {version} isn't supported (7.0 or newer is needed)`, 0)
	end
	return build(root)
end

return Fbx
