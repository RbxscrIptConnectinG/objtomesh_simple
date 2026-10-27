--!strict
-- importers/convert.luau - Scene -> MeshData (see types.luau): vertices (with
-- tangents and colors), faces, bones, per-vertex skinning and the bone subsets
-- Roblox needs.
--
--   local Convert = require("@applibs/mesh/importers/convert")
--   local data = Convert.convert(scene, { scale = 0.1 })
--
-- What it does, in order:
--   1. every mesh instance (a node with a mesh) goes into one vertex / face
--      list. Plain meshes are placed with their node's world transform;
--      skinned ones are already in bind-pose space and are left there.
--   2. missing normals become flat face normals, missing tangents are
--      calculated from the UVs (glTF's convention: bitangent = cross(normal,
--      tangent.xyz) * w, bitangent pointing towards smaller v), colors and
--      tangents become the raw bytes .mesh files store.
--   3. skin joints become bones (parents first, world-space bind pose, orthonormal
--      rotation, "culling" = distance to the furthest vertex they influence).
--      Influences are cut to the four strongest and quantised to bytes summing to 255.
--   4. Roblox allows 26 bones per subset, so faces are grouped into runs that
--      stay under that limit. Vertices used by several groups are duplicated, as
--      the format needs each subset's vertices to be contiguous.
-- 5. the result is turned to face Roblox's -Z, centered on its bounding box and
--    welded (see Options), which is what Studio's own FBX import produces.
-- Bones need a skinned mesh: vertices of rigid meshes in a rigged scene attach
-- to the bone their node sits under (or the first bone), and weightless
-- vertices attach to the first bone.

local Types = require("@applibs/mesh/types")
local Mat4 = require("./mat4")
local Scene = require("./scene")

export type Options = {
	-- Uniform scale applied to everything (after `transform`). Default 1.
	scale: number?,
	-- Extra transform for the whole model, e.g. Mat4.fromEuler(0, 180, 0) to turn
	-- a +Z-facing model to face Roblox's -Z front. Applied before `scale`.
	transform: Mat4.Mat4?,
	-- Also multiply by scene.unitMeters (a glTF is in meters, an FBX in whatever UnitScaleFactor says).
	applyUnits: boolean?,
	-- Return false to leave an instance out of the result.
	filter: ((node: Scene.Node, mesh: Scene.Mesh) -> boolean)?,
	-- Meshes without normals get flat ones (default true; false leaves zeros).
	generateNormals: boolean?,
	-- Meshes with UVs and normals but no tangents get calculated tangents (default true).
	generateTangents: boolean?,
	-- false drops bones, skinning and subsets (default true).
	skeleton: boolean?,
	-- Turn the model 180 degrees about Y, so a model that faces +Z (glTF, FBX) faces Roblox's
	-- -Z front the way Studio's importer leaves it (default true). Bones are turned with it.
	flipFront: boolean?,
	-- Move the model so the middle of its bounding box is the origin, like Studio's importer
	-- (default true). Bones move with it.
	center: boolean?,
	-- Merge vertices that are identical (position, normal, uv, tangent, color, skin) and number
	-- them in the order the faces first use them (default true). That is the order a Draco
	-- encoder keeps, so skinning stays lined up with the vertices after a 7.00 round trip.
	weld: boolean?,
	-- Store v as 1 - v (default false). The default matches a Studio import of the same FBX.
	flipV: boolean?,
}

local Convert = {}

local MAX_SUBSET_BONES = 26
local NO_PARENT = 0xFFFF

-- ── geometry helpers ──────────────────────────────────────────────────────

-- Copies attribute entries of `width` numbers for the vertices listed in `order`.
local function gather(source: { number }?, width: number, order: { number }): { number }?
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

-- Gives every triangle its own three vertices and the face's normal.
local function flatShade(prim: Scene.Primitive): Scene.Primitive
	local order = prim.indices
	local positions = gather(prim.positions, 3, order) :: { number }
	local normals: { number } = table.create(#order * 3, 0)
	local sequential: { number } = table.create(#order)

	for t = 0, #order // 3 - 1 do
		local a, b, c = t * 3, t * 3 + 1, t * 3 + 2
		local ux, uy, uz =
			positions[b * 3 + 1] - positions[a * 3 + 1],
			positions[b * 3 + 2] - positions[a * 3 + 2],
			positions[b * 3 + 3] - positions[a * 3 + 3]
		local wx, wy, wz =
			positions[c * 3 + 1] - positions[a * 3 + 1],
			positions[c * 3 + 2] - positions[a * 3 + 2],
			positions[c * 3 + 3] - positions[a * 3 + 3]
		local nx, ny, nz = uy * wz - uz * wy, uz * wx - ux * wz, ux * wy - uy * wx
		local len = math.sqrt(nx * nx + ny * ny + nz * nz)
		if len > 1e-20 then
			nx, ny, nz = nx / len, ny / len, nz / len
		end
		for _, corner in { a, b, c } do
			normals[corner * 3 + 1], normals[corner * 3 + 2], normals[corner * 3 + 3] = nx, ny, nz
		end
	end
	for i = 1, #order do
		sequential[i] = i
	end

	return {
		positions = positions,
		normals = normals,
		tangents = gather(prim.tangents, 4, order),
		uvs = gather(prim.uvs, 2, order),
		colors = gather(prim.colors, 4, order),
		joints = gather(prim.joints, 4, order),
		weights = gather(prim.weights, 4, order),
		indices = sequential,
		material = prim.material,
	}
end

-- Per-vertex tangents (xyz + handedness) from positions, normals and UVs.
local function calculateTangents(prim: Scene.Primitive): { number }?
	local normals, uvs = prim.normals, prim.uvs
	if normals == nil or uvs == nil then
		return nil
	end
	local positions, indices = prim.positions, prim.indices
	local count = #positions // 3
	local tanU: { number } = table.create(count * 3, 0)
	local tanV: { number } = table.create(count * 3, 0)

	for t = 0, #indices // 3 - 1 do
		local i0, i1, i2 = indices[t * 3 + 1] - 1, indices[t * 3 + 2] - 1, indices[t * 3 + 3] - 1
		local e1x, e1y, e1z =
			positions[i1 * 3 + 1] - positions[i0 * 3 + 1],
			positions[i1 * 3 + 2] - positions[i0 * 3 + 2],
			positions[i1 * 3 + 3] - positions[i0 * 3 + 3]
		local e2x, e2y, e2z =
			positions[i2 * 3 + 1] - positions[i0 * 3 + 1],
			positions[i2 * 3 + 2] - positions[i0 * 3 + 2],
			positions[i2 * 3 + 3] - positions[i0 * 3 + 3]
		-- the stored v grows downwards; tangent space wants it growing upwards
		local du1, dt1 = uvs[i1 * 2 + 1] - uvs[i0 * 2 + 1], -(uvs[i1 * 2 + 2] - uvs[i0 * 2 + 2])
		local du2, dt2 = uvs[i2 * 2 + 1] - uvs[i0 * 2 + 1], -(uvs[i2 * 2 + 2] - uvs[i0 * 2 + 2])
		local det = du1 * dt2 - du2 * dt1
		if math.abs(det) > 1e-20 then
			local r = 1 / det
			local tx, ty, tz = (e1x * dt2 - e2x * dt1) * r, (e1y * dt2 - e2y * dt1) * r, (e1z * dt2 - e2z * dt1) * r
			local bx, by, bz = (e2x * du1 - e1x * du2) * r, (e2y * du1 - e1y * du2) * r, (e2z * du1 - e1z * du2) * r
			for _, i in { i0, i1, i2 } do
				tanU[i * 3 + 1] += tx
				tanU[i * 3 + 2] += ty
				tanU[i * 3 + 3] += tz
				tanV[i * 3 + 1] += bx
				tanV[i * 3 + 2] += by
				tanV[i * 3 + 3] += bz
			end
		end
	end

	local out: { number } = table.create(count * 4)
	for i = 0, count - 1 do
		local nx, ny, nz = normals[i * 3 + 1], normals[i * 3 + 2], normals[i * 3 + 3]
		local tx, ty, tz = tanU[i * 3 + 1], tanU[i * 3 + 2], tanU[i * 3 + 3]
		-- Gram-Schmidt against the normal
		local d = nx * tx + ny * ty + nz * tz
		tx, ty, tz = tx - nx * d, ty - ny * d, tz - nz * d
		local len = math.sqrt(tx * tx + ty * ty + tz * tz)
		if len < 1e-12 then
			-- no usable UV direction: any vector perpendicular to the normal
			local ax, ay, az = 1, 0, 0
			if math.abs(nx) > 0.9 then
				ax, ay, az = 0, 1, 0
			end
			tx, ty, tz = ay * nz - az * ny, az * nx - ax * nz, ax * ny - ay * nx
			len = math.sqrt(tx * tx + ty * ty + tz * tz)
		end
		if len > 0 then
			tx, ty, tz = tx / len, ty / len, tz / len
		end
		-- handedness: does cross(normal, tangent) point the same way as the bitangent?
		local cx, cy, cz = ny * tz - nz * ty, nz * tx - nx * tz, nx * ty - ny * tx
		local w = if cx * tanV[i * 3 + 1] + cy * tanV[i * 3 + 2] + cz * tanV[i * 3 + 3] < 0 then -1 else 1
		out[i * 4 + 1], out[i * 4 + 2], out[i * 4 + 3], out[i * 4 + 4] = tx, ty, tz, w
	end
	return out
end

local function tangentByte(x: number): number
	return math.clamp(math.round(x * 127), -127, 127)
end

local function colorByte(x: number): number
	return math.clamp(math.floor(x * 255 + 0.5), 0, 255)
end

-- ── skinning helpers ──────────────────────────────────────────────────────

-- Weights (already sorted, any scale) -> bytes that sum to exactly 255.
local function quantize(weights: { number }): { number }
	local total = 0
	for _, w in weights do
		total += w
	end
	local bytes: { number } = {}
	local fractions: { number } = {}
	local sum = 0
	for i, w in weights do
		local exact = w / total * 255
		bytes[i] = math.floor(exact)
		fractions[i] = exact - bytes[i]
		sum += bytes[i]
	end
	for _ = 1, 255 - sum do
		local best, bestFraction = 1, -1
		for i, f in fractions do
			if f > bestFraction then
				best, bestFraction = i, f
			end
		end
		bytes[best] += 1
		fractions[best] = -1
	end
	return bytes
end

local function normalizeVector(x: number, y: number, z: number): (number?, number?, number?)
	local len = math.sqrt(x * x + y * y + z * z)
	if len < 1e-12 then
		return x, y, z
	end
	return x / len, y / len, z / len
end

-- Merges identical vertices and numbers the survivors in the order the faces first use them.
-- influenceBones / influenceWeights hold 4 entries per vertex (only used with bones).
local function weldVertices(
	vertices: { Types.Vertex },
	faces: { Types.Face },
	influenceBones: { number },
	influenceWeights: { number },
	haveBones: boolean
): ({ Types.Vertex }, { Types.Face }, { number }, { number })
	local pool: { [string]: number } = {}
	local remap: { [number]: number } = {}
	local outVertices: { Types.Vertex } = {}
	local outBones: { number } = {}
	local outWeights: { number } = {}
	local outFaces: { Types.Face } = table.create(#faces)

	local function use(old: number): number
		local known = remap[old]
		if known then
			return known
		end
		local vertex = vertices[old]
		local p, n, uv = vertex.position, vertex.normal, vertex.uv
		local parts: { string } = {
			string.format("%.9g,%.9g,%.9g|%.9g,%.9g,%.9g|%.9g,%.9g", p.x, p.y, p.z, n.x, n.y, n.z, uv.u, uv.v),
		}
		local t, c = vertex.tangent, vertex.color
		if t then
			table.insert(parts, `t{t.x},{t.y},{t.z},{t.s}`)
		end
		if c then
			table.insert(parts, `c{c.r},{c.g},{c.b},{c.a}`)
		end
		if haveBones then
			for k = 1, 4 do
				table.insert(
					parts,
					string.format(
						"b%d,%.9g",
						influenceBones[(old - 1) * 4 + k] or -1,
						influenceWeights[(old - 1) * 4 + k] or 0
					)
				)
			end
		end
		local key = table.concat(parts, "|")

		local existing = pool[key]
		if existing then
			remap[old] = existing
			return existing
		end
		table.insert(outVertices, vertex)
		local mapped = #outVertices
		pool[key] = mapped
		remap[old] = mapped
		if haveBones then
			for k = 1, 4 do
				outBones[(mapped - 1) * 4 + k] = influenceBones[(old - 1) * 4 + k]
				outWeights[(mapped - 1) * 4 + k] = influenceWeights[(old - 1) * 4 + k]
			end
		end
		return mapped
	end

	for i, face in faces do
		outFaces[i] = { a = use(face.a), b = use(face.b), c = use(face.c) }
	end
	return outVertices, outFaces, outBones, outWeights
end

-- ── the conversion ────────────────────────────────────────────────────────

type Instance = { node: number, mesh: Scene.Mesh }

function Convert.convert(scene: Scene.Scene, options: Options?): Types.MeshData
	local opts: Options = options or {}
	local warnings: { string } = table.clone(scene.warnings)
	local nodes = scene.nodes

	local scale = (opts.scale or 1) * (if opts.applyUnits then scene.unitMeters else 1)
	local user = opts.transform or Mat4.identity()
	local flip = if opts.flipFront == false then Mat4.identity() else Mat4.scaling(-1, 1, -1)
	local base = Mat4.multiply(Mat4.scaling(scale, scale, scale), Mat4.multiply(flip, user))
	local useSkeleton = opts.skeleton ~= false

	-- instances, in node order
	local instances: { Instance } = {}
	for i, node in nodes do
		local meshIndex = node.mesh
		if meshIndex then
			local mesh = scene.meshes[meshIndex]
			if mesh and (opts.filter == nil or opts.filter(node, mesh)) then
				table.insert(instances, { node = i, mesh = mesh })
			end
		end
	end

	-- ── bones ──
	local isBone: { [number]: boolean } = {}
	local bindOf: { [number]: Mat4.Mat4 } = {} -- node -> bind pose (inverse of its inverse bind matrix)
	local skinned: { [Scene.Primitive]: boolean } = {}

	if useSkeleton then
		for _, instance in instances do
			local skinIndex = nodes[instance.node].skin
			local skin = if skinIndex then scene.skins[skinIndex] else nil
			if skin then
				local used = false
				for _, prim in instance.mesh.primitives do
					if prim.joints and prim.weights then
						skinned[prim] = true
						used = true
					end
				end
				if used then
					for j, jointNode in skin.joints do
						if nodes[jointNode] and not isBone[jointNode] then
							isBone[jointNode] = true
							local ibm = skin.inverseBindMatrices[j]
							bindOf[jointNode] = (if ibm then Mat4.invert(ibm) else nil) or nodes[jointNode].world
						end
					end
				end
			end
		end
	end

	-- node order: hierarchy depth-first, so parents precede children
	local visited: { [number]: boolean } = {}
	local walk: { number } = {}
	local function visitFrom(start: number)
		local stack: { number } = { start }
		while #stack > 0 do
			local index = table.remove(stack) :: number
			if not visited[index] then
				visited[index] = true
				table.insert(walk, index)
				local children = nodes[index].children
				for k = #children, 1, -1 do
					table.insert(stack, children[k])
				end
			end
		end
	end
	for _, root in scene.roots do
		if nodes[root] then
			visitFrom(root)
		end
	end
	for i, node in nodes do
		if node.parent == nil then
			visitFrom(i)
		end
	end
	for i in nodes do
		visitFrom(i) -- anything left sits in a parent cycle
	end

	local boneNodes: { number } = {}
	local boneIdOfNode: { [number]: number } = {}
	for _, index in walk do
		if isBone[index] then
			table.insert(boneNodes, index)
			boneIdOfNode[index] = #boneNodes - 1
		end
	end

	local bones: { Types.Bone } = {}
	local boneNames: { [string]: number } = {}
	local scaledBones, mirroredBones = 0, 0
	for id, nodeIndex in boneNodes do
		local node = nodes[nodeIndex]

		local parentBone = NO_PARENT
		local ancestor = node.parent
		local guard = 0
		while ancestor ~= nil and guard < 100000 do
			if boneIdOfNode[ancestor] ~= nil then
				parentBone = boneIdOfNode[ancestor]
				break
			end
			ancestor = nodes[ancestor].parent
			guard += 1
		end

		-- bind pose in the output space: rotation / translation only
		-- (the front flip turns the bone's own axes with it: flip * m * flip)
		local m = Mat4.multiply(Mat4.multiply(flip, Mat4.multiply(user, bindOf[nodeIndex])), flip)
		local c1x, c1y, c1z = m[1], m[2], m[3]
		local c2x, c2y, c2z = m[5], m[6], m[7]
		local c3x, c3y, c3z = m[9], m[10], m[11]
		local l1 = math.sqrt(c1x * c1x + c1y * c1y + c1z * c1z)
		local l2 = math.sqrt(c2x * c2x + c2y * c2y + c2z * c2z)
		local l3 = math.sqrt(c3x * c3x + c3y * c3y + c3z * c3z)
		-- a uniform scale (an FBX armature in centimeters, say) is not worth a warning
		if math.abs(l1 - l2) > 1e-3 * l1 or math.abs(l1 - l3) > 1e-3 * l1 then
			scaledBones += 1
		end
		if Mat4.det3(m) < 0 then
			mirroredBones += 1
		end
		-- orthonormal basis: x stays, y is made perpendicular to it, z = x cross y
		local x1, x2, x3 = normalizeVector(c1x, c1y, c1z)
		local ax, ay, az = x1 :: number, x2 :: number, x3 :: number
		local d = c2x * ax + c2y * ay + c2z * az
		local y1, y2, y3 = normalizeVector(c2x - ax * d, c2y - ay * d, c2z - az * d)
		local bx, by, bz = y1 :: number, y2 :: number, y3 :: number
		local cx, cy, cz = ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx

		local name = node.name
		local seen = boneNames[name]
		if seen ~= nil then
			boneNames[name] = seen + 1
			name = `{name}_{seen + 1}`
		end
		boneNames[name] = boneNames[name] or 1

		bones[id] = {
			name = name,
			parentIndex = parentBone,
			lodParentIndex = parentBone,
			culling = 0,
			rotation = { ax, bx, cx, ay, by, cy, az, bz, cz },
			position = { m[13] * scale, m[14] * scale, m[15] * scale },
		}
	end
	if scaledBones > 0 then
		table.insert(
			warnings,
			`{scaledBones} bone(s) have a non-uniform scale in their bind pose; Roblox bones are rotation + position only, so the scale was dropped`
		)
	end
	if mirroredBones > 0 then
		table.insert(warnings, `{mirroredBones} bone(s) have a mirrored bind pose and were made right-handed`)
	end

	-- joint index of each skin -> bone id
	local jointBone: { [number]: { number } } = {}
	for skinIndex, skin in scene.skins do
		local map: { number } = {}
		for j, jointNode in skin.joints do
			map[j] = boneIdOfNode[jointNode] or 0
		end
		jointBone[skinIndex] = map
	end

	local function boneAbove(nodeIndex: number): number
		local at: number? = nodeIndex
		local guard = 0
		while at ~= nil and guard < 100000 do
			local id = boneIdOfNode[at]
			if id ~= nil then
				return id
			end
			at = nodes[at].parent
			guard += 1
		end
		return 0
	end

	-- ── vertices ──
	local vertices: { Types.Vertex } = {}
	local faces: { Types.Face } = {}
	local influenceBones: { number } = {} -- 4 per vertex, bone ids (-1 = none)
	local influenceWeights: { number } = {} -- 4 per vertex
	local haveBones = #bones > 0
	local flatShaded, generatedTangents = 0, 0

	for _, instance in instances do
		local node = nodes[instance.node]
		for _, source in instance.mesh.primitives do
			local isSkinned = haveBones and skinned[source] == true
			local placement = if isSkinned then base else Mat4.multiply(base, node.world)
			local prim = Scene.transformPrimitive(source, placement)

			if prim.normals == nil and opts.generateNormals ~= false then
				prim = flatShade(prim)
				flatShaded += 1
			end
			local tangents = prim.tangents
			if tangents == nil and opts.generateTangents ~= false then
				tangents = calculateTangents(prim)
				if tangents then
					generatedTangents += 1
				end
			end

			local positions, normals, uvs, colors = prim.positions, prim.normals, prim.uvs, prim.colors
			local count = #positions // 3
			local offset = #vertices

			for i = 0, count - 1 do
				local vertex: Types.Vertex = {
					position = {
						x = positions[i * 3 + 1],
						y = positions[i * 3 + 2],
						z = positions[i * 3 + 3],
					},
					normal = {
						x = if normals then normals[i * 3 + 1] else 0,
						y = if normals then normals[i * 3 + 2] else 0,
						z = if normals then normals[i * 3 + 3] else 0,
					},
					uv = {
						u = if uvs then uvs[i * 2 + 1] else 0,
						v = if uvs then (if opts.flipV then 1 - uvs[i * 2 + 2] else uvs[i * 2 + 2]) else 0,
						w = 0,
					},
				}
				if tangents then
					vertex.tangent = {
						x = tangentByte(tangents[i * 4 + 1]),
						y = tangentByte(tangents[i * 4 + 2]),
						z = tangentByte(tangents[i * 4 + 3]),
						s = if tangents[i * 4 + 4] < 0 then -127 else 127,
					}
				end
				if colors then
					vertex.color = {
						r = colorByte(colors[i * 4 + 1]),
						g = colorByte(colors[i * 4 + 2]),
						b = colorByte(colors[i * 4 + 3]),
						a = colorByte(colors[i * 4 + 4]),
					}
				end
				vertices[offset + i + 1] = vertex
			end

			local indices = prim.indices
			for t = 1, #indices - 2, 3 do
				table.insert(
					faces,
					{ a = indices[t] + offset, b = indices[t + 1] + offset, c = indices[t + 2] + offset }
				)
			end

			if haveBones then
				local at = offset * 4
				if isSkinned then
					local map = jointBone[node.skin :: number]
					local joints, weights = prim.joints :: { number }, prim.weights :: { number }
					for k = 1, count * 4 do
						local w = weights[k]
						influenceBones[at + k] = if w > 0 then map[joints[k]] or 0 else -1
						influenceWeights[at + k] = w
					end
				else
					local rigid = boneAbove(instance.node)
					for i = 0, count - 1 do
						influenceBones[at + i * 4 + 1], influenceWeights[at + i * 4 + 1] = rigid, 1
						for k = 2, 4 do
							influenceBones[at + i * 4 + k], influenceWeights[at + i * 4 + k] = -1, 0
						end
					end
				end
			end
		end
	end

	if #vertices == 0 or #faces == 0 then
		error("importers: the scene has no triangle geometry to convert", 0)
	end
	if flatShaded > 0 then
		table.insert(warnings, `{flatShaded} primitive(s) had no normals and got flat ones`)
	end

	if opts.weld ~= false then
		vertices, faces, influenceBones, influenceWeights =
			weldVertices(vertices, faces, influenceBones, influenceWeights, haveBones)
	end

	if opts.center ~= false then
		local lo = { math.huge, math.huge, math.huge }
		local hi = { -math.huge, -math.huge, -math.huge }
		for _, vertex in vertices do
			local p = vertex.position
			lo[1], lo[2], lo[3] = math.min(lo[1], p.x), math.min(lo[2], p.y), math.min(lo[3], p.z)
			hi[1], hi[2], hi[3] = math.max(hi[1], p.x), math.max(hi[2], p.y), math.max(hi[3], p.z)
		end
		local cx, cy, cz = (lo[1] + hi[1]) / 2, (lo[2] + hi[2]) / 2, (lo[3] + hi[3]) / 2
		for _, vertex in vertices do
			local p = vertex.position
			p.x, p.y, p.z = p.x - cx, p.y - cy, p.z - cz
		end
		for _, bone in bones do
			bone.position[1] -= cx
			bone.position[2] -= cy
			bone.position[3] -= cz
		end
	end

	if not haveBones then
		return { vertices = vertices, faces = faces, warnings = warnings }
	end

	-- ── quantise the influences ──
	local count = #vertices
	local qBones: { number } = table.create(count * 4, -1)
	local qWeights: { number } = table.create(count * 4, 0)
	local unbound = 0
	for v = 0, count - 1 do
		-- merge duplicates, keep order of strength
		local ids: { number } = {}
		local ws: { number } = {}
		for k = 1, 4 do
			local b, w = influenceBones[v * 4 + k], influenceWeights[v * 4 + k]
			if b ~= nil and b >= 0 and w > 0 then
				local at = table.find(ids, b)
				if at then
					ws[at] += w
				else
					table.insert(ids, b)
					table.insert(ws, w)
				end
			end
		end
		if #ids == 0 then
			unbound += 1
			ids, ws = { 0 }, { 1 }
		end
		-- sort by weight, strongest first (at most four entries)
		for i = 2, #ids do
			local j = i
			while j > 1 and ws[j - 1] < ws[j] do
				ws[j - 1], ws[j] = ws[j], ws[j - 1]
				ids[j - 1], ids[j] = ids[j], ids[j - 1]
				j -= 1
			end
		end
		local bytes = quantize(ws)
		local slot = 0
		for i, b in bytes do
			if b > 0 then
				slot += 1
				qBones[v * 4 + slot] = ids[i]
				qWeights[v * 4 + slot] = b
			end
		end
	end
	if unbound > 0 then
		table.insert(warnings, `{unbound} vertex/vertices had no bone weights and were attached to the first bone`)
	end

	-- ── culling radius per bone ──
	local reach: { number } = table.create(#bones, 0)
	for v = 0, count - 1 do
		local vertex = vertices[v + 1]
		for k = 1, 4 do
			local b = qBones[v * 4 + k]
			if b >= 0 then
				local pos = bones[b + 1].position
				local at = vertex.position
				local dx, dy, dz = at.x - pos[1], at.y - pos[2], at.z - pos[3]
				local d2 = dx * dx + dy * dy + dz * dz
				if d2 > reach[b + 1] then
					reach[b + 1] = d2
				end
			end
		end
	end
	for i, bone in bones do
		bone.culling = math.sqrt(reach[i])
	end

	-- ── subsets ──
	local usedList: { number } = {}
	local usedSet: { [number]: boolean } = {}
	for i = 1, count * 4 do
		local b = qBones[i]
		if b >= 0 and not usedSet[b] then
			usedSet[b] = true
			table.insert(usedList, b)
		end
	end
	table.sort(usedList)

	local skinning: { Types.Skin } = {}
	local subsets: { Types.Subset } = {}

	local function skinFor(v: number, localOf: { [number]: number }): Types.Skin
		local indices = { 0, 0, 0, 0 }
		local weights = { 0, 0, 0, 0 }
		for k = 1, 4 do
			local b = qBones[(v - 1) * 4 + k]
			if b >= 0 then
				indices[k] = localOf[b]
				weights[k] = qWeights[(v - 1) * 4 + k]
			end
		end
		return { subsetIndices = indices, boneWeights = weights }
	end

	if #usedList <= MAX_SUBSET_BONES then
		local localOf: { [number]: number } = {}
		for i, b in usedList do
			localOf[b] = i - 1
		end
		for v = 1, count do
			skinning[v] = skinFor(v, localOf)
		end
		subsets[1] = {
			facesBegin = 0,
			facesLength = #faces,
			vertsBegin = 0,
			vertsLength = count,
			boneIndices = usedList,
		}
		return {
			vertices = vertices,
			faces = faces,
			bones = bones,
			skinning = skinning,
			subsets = subsets,
			warnings = warnings,
		}
	end

	-- more than 26 bones: group triangles so each group touches at most 26
	local triBones: { { number } } = {}
	local dominant: { number } = {}
	for t = 1, #faces do
		local f = faces[t]
		local list: { number } = {}
		local strength: { [number]: number } = {}
		for _, v in { f.a, f.b, f.c } do
			for k = 1, 4 do
				local b = qBones[(v - 1) * 4 + k]
				if b >= 0 then
					if strength[b] == nil then
						strength[b] = 0
						table.insert(list, b)
					end
					strength[b] += qWeights[(v - 1) * 4 + k]
				end
			end
		end
		local best, bestWeight = list[1], -1
		for _, b in list do
			if strength[b] > bestWeight or (strength[b] == bestWeight and b < best) then
				best, bestWeight = b, strength[b]
			end
		end
		triBones[t] = list
		dominant[t] = best
	end

	local order: { number } = table.create(#faces)
	for t = 1, #faces do
		order[t] = t
	end
	table.sort(order, function(a: number, b: number): boolean
		if dominant[a] ~= dominant[b] then
			return dominant[a] < dominant[b]
		end
		return a < b
	end)

	type Group = { tris: { number }, bones: { number }, localOf: { [number]: number } }
	local groups: { Group } = {}
	local current: Group = { tris = {}, bones = {}, localOf = {} }
	for _, t in order do
		local needed = 0
		for _, b in triBones[t] do
			if current.localOf[b] == nil then
				needed += 1
			end
		end
		if #current.bones + needed > MAX_SUBSET_BONES and #current.tris > 0 then
			table.insert(groups, current)
			current = { tris = {}, bones = {}, localOf = {} }
		end
		for _, b in triBones[t] do
			if current.localOf[b] == nil then
				table.insert(current.bones, b)
				current.localOf[b] = #current.bones - 1
			end
		end
		table.insert(current.tris, t)
	end
	if #current.tris > 0 then
		table.insert(groups, current)
	end

	-- a vertex used by two groups has to exist twice, as two separate tables
	local function copyVertex(source: Types.Vertex): Types.Vertex
		local tangent, color = source.tangent, source.color
		return {
			position = table.clone(source.position),
			normal = table.clone(source.normal),
			uv = table.clone(source.uv),
			tangent = if tangent then table.clone(tangent) else nil,
			color = if color then table.clone(color) else nil,
		}
	end

	local outVertices: { Types.Vertex } = {}
	local outFaces: { Types.Face } = {}
	for _, group in groups do
		local facesBegin, vertsBegin = #outFaces, #outVertices
		local remap: { [number]: number } = {}
		local function vertexIn(v: number): number
			local mapped = remap[v]
			if mapped == nil then
				table.insert(outVertices, copyVertex(vertices[v]))
				mapped = #outVertices
				remap[v] = mapped
				skinning[mapped] = skinFor(v, group.localOf)
			end
			return mapped :: number
		end
		for _, t in group.tris do
			local f = faces[t]
			table.insert(outFaces, { a = vertexIn(f.a), b = vertexIn(f.b), c = vertexIn(f.c) })
		end
		table.insert(subsets, {
			facesBegin = facesBegin,
			facesLength = #outFaces - facesBegin,
			vertsBegin = vertsBegin,
			vertsLength = #outVertices - vertsBegin,
			boneIndices = group.bones,
		})
	end
	table.insert(
		warnings,
		`{#usedList} bones are in use, more than the {MAX_SUBSET_BONES} one subset can hold: split into {#subsets} subsets ({#outVertices} vertices, {count} before splitting)`
	)

	return {
		vertices = outVertices,
		faces = outFaces,
		bones = bones,
		skinning = skinning,
		subsets = subsets,
		warnings = warnings,
	}
end

return Convert
