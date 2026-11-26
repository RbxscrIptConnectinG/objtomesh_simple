--!strict
-- importers/scene.luau - The format-neutral scene that gltfscene.luau and
-- fbxscene.luau produce and convert.luau consumes.
--
-- It is deliberately glTF-shaped: a node tree, meshes made of indexed
-- primitives, and skins that list joint nodes with inverse bind matrices.
-- Conventions every importer normalises to, so nothing downstream cares which
-- file format it came from:
--
--   * right-handed, Y-up (FBX files in other axis systems are rotated at import)
--   * matrices are Mat4: 16 numbers, column-major (see mat4.luau)
--   * indices into nodes / meshes / skins / materials are 1-based
--   * UVs have their origin top-left (v grows downwards), like glTF and like
--     Vertex.uv.v; FBX's bottom-left UVs are flipped at import
--   * triangles wind counter-clockwise, quads and polygons are already triangulated
--   * a skinned mesh's vertices are in bind-pose space: its node's own
--     transform is ignored (as glTF specifies) and joint j sits at
--     inverse(skin.inverseBindMatrices[j]) in that same space

local Mat4 = require("./mat4")

export type Mat4 = Mat4.Mat4

export type Material = {
	name: string,
	-- RGBA, 0..1 (glTF baseColorFactor / FBX diffuse). Informational: .mesh files have no materials.
	baseColor: { number }?,
}

-- Vertex arrays are flat; vertex i (1-based) occupies [(i-1)*N + 1, i*N].
export type Primitive = {
	positions: { number }, -- 3 per vertex
	normals: { number }?, -- 3 per vertex
	tangents: { number }?, -- 4 per vertex: xyz + handedness (+1 / -1, bitangent = cross(normal, tangent.xyz) * w)
	uvs: { number }?, -- 2 per vertex (first UV set)
	colors: { number }?, -- 4 per vertex, RGBA 0..1
	joints: { number }?, -- 4 per vertex: 1-based indices into Skin.joints
	weights: { number }?, -- 4 per vertex; unused influences have weight 0
	indices: { number }, -- 1-based vertex indices, 3 per triangle
	material: number?,
}

export type Mesh = {
	name: string,
	primitives: { Primitive },
}

export type Skin = {
	name: string,
	-- node indices
	joints: { number },
	-- one per joint: maps bind-pose space to joint space
	inverseBindMatrices: { Mat4 },
}

export type Node = {
	name: string,
	parent: number?,
	children: { number },
	-- transform relative to the parent
	matrix: Mat4,
	-- transform relative to the scene (filled in by Scene.updateWorld)
	world: Mat4,
	mesh: number?,
	skin: number?,
}

export type Scene = {
	source: "gltf" | "fbx",
	nodes: { Node },
	roots: { number },
	meshes: { Mesh },
	skins: { Skin },
	materials: { Material },
	-- Length of one scene unit in meters: 1 for glTF, UnitScaleFactor / 100 for FBX.
	unitMeters: number,
	-- Things that were skipped or guessed while importing.
	warnings: { string },
}

local Scene = {}

function Scene.new(source: "gltf" | "fbx"): Scene
	return {
		source = source,
		nodes = {},
		roots = {},
		meshes = {},
		skins = {},
		materials = {},
		unitMeters = 1,
		warnings = {},
	}
end

function Scene.warn(scene: Scene, message: string)
	table.insert(scene.warnings, message)
end

-- Recomputes every node's `world` from the `matrix` values: from the scene
-- roots first, then from any other parentless node (a node outside the
-- selected glTF scene, say). A parent cycle is cut open and reported.
function Scene.updateWorld(scene: Scene)
	local nodes = scene.nodes
	local visited: { [number]: boolean } = {}

	local function walk(startIndex: number)
		local start = nodes[startIndex]
		if start == nil or visited[startIndex] then
			return
		end
		start.world = start.matrix
		local stack: { number } = { startIndex }
		while #stack > 0 do
			local index = table.remove(stack) :: number
			if not visited[index] then
				visited[index] = true
				local node = nodes[index]
				for i = #node.children, 1, -1 do
					local childIndex = node.children[i]
					local child = nodes[childIndex]
					if child and not visited[childIndex] then
						child.world = Mat4.multiply(node.world, child.matrix)
						table.insert(stack, childIndex)
					end
				end
			end
		end
	end

	for _, rootIndex in scene.roots do
		walk(rootIndex)
	end
	for i, node in nodes do
		if node.parent == nil then
			walk(i)
		end
	end
	for i, node in nodes do
		if not visited[i] then
			Scene.warn(scene, `node {i} ('{node.name}') is part of a parent cycle; the loop was cut open there`)
			walk(i)
		end
	end
end

-- A copy of `prim` with every position, normal and tangent run through `m`
-- (normals by the inverse transpose, so non-uniform scales stay correct).
-- When `m` mirrors space the winding is reversed and the tangent handedness
-- flipped, so faces keep pointing outwards. Untouched arrays are shared with
-- `prim`, never copied: treat primitives as read-only.
function Scene.transformPrimitive(prim: Primitive, m: Mat4): Primitive
	local out: Primitive = {
		positions = prim.positions,
		normals = prim.normals,
		tangents = prim.tangents,
		uvs = prim.uvs,
		colors = prim.colors,
		joints = prim.joints,
		weights = prim.weights,
		indices = prim.indices,
		material = prim.material,
	}

	local m1, m2, m3, m5, m6, m7, m9, m10, m11, m13, m14, m15 = m[1], m[2], m[3], m[5], m[6], m[7], m[9], m[10], m[11], m[13], m[14], m[15]

	local src = prim.positions
	local count = #src // 3
	local positions: { number } = table.create(#src)
	for i = 0, count - 1 do
		local x, y, z = src[i * 3 + 1], src[i * 3 + 2], src[i * 3 + 3]
		positions[i * 3 + 1] = m1 * x + m5 * y + m9 * z + m13
		positions[i * 3 + 2] = m2 * x + m6 * y + m10 * z + m14
		positions[i * 3 + 3] = m3 * x + m7 * y + m11 * z + m15
	end
	out.positions = positions

	local normals = prim.normals
	if normals then
		-- inverse transpose of the linear part (falls back to the part itself if singular)
		local inv = Mat4.invert(Mat4.linearPart(m))
		local n1, n2, n3, n5, n6, n7, n9, n10, n11
		if inv then
			n1, n2, n3, n5, n6, n7, n9, n10, n11 = inv[1], inv[2], inv[3], inv[5], inv[6], inv[7], inv[9], inv[10], inv[11]
		else
			n1, n2, n3, n5, n6, n7, n9, n10, n11 = m1, m5, m9, m2, m6, m10, m3, m7, m11
		end
		local result: { number } = table.create(#normals)
		for i = 0, count - 1 do
			local x, y, z = normals[i * 3 + 1], normals[i * 3 + 2], normals[i * 3 + 3]
			local nx = n1 * x + n2 * y + n3 * z
			local ny = n5 * x + n6 * y + n7 * z
			local nz = n9 * x + n10 * y + n11 * z
			local len = math.sqrt(nx * nx + ny * ny + nz * nz)
			if len > 1e-12 then
				nx, ny, nz = nx / len, ny / len, nz / len
			end
			result[i * 3 + 1], result[i * 3 + 2], result[i * 3 + 3] = nx, ny, nz
		end
		out.normals = result
	end

	local mirrored = Mat4.det3(m) < 0

	local tangents = prim.tangents
	if tangents then
		local result: { number } = table.create(#tangents)
		for i = 0, count - 1 do
			local x, y, z, w = tangents[i * 4 + 1], tangents[i * 4 + 2], tangents[i * 4 + 3], tangents[i * 4 + 4]
			local tx = m1 * x + m5 * y + m9 * z
			local ty = m2 * x + m6 * y + m10 * z
			local tz = m3 * x + m7 * y + m11 * z
			local len = math.sqrt(tx * tx + ty * ty + tz * tz)
			if len > 1e-12 then
				tx, ty, tz = tx / len, ty / len, tz / len
			end
			result[i * 4 + 1], result[i * 4 + 2], result[i * 4 + 3] = tx, ty, tz
			result[i * 4 + 4] = if mirrored then -w else w
		end
		out.tangents = result
	end

	if mirrored then
		local tris = prim.indices
		local flipped: { number } = table.create(#tris)
		for i = 1, #tris - 2, 3 do
			flipped[i], flipped[i + 1], flipped[i + 2] = tris[i], tris[i + 2], tris[i + 1]
		end
		out.indices = flipped
	end

	return out
end

return Scene
