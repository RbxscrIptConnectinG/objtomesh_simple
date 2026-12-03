--!strict
--[[
	scene/raycast.luau - rays against the triangles of the models of a World (what `world:raycast` does).

	const params = scene.RaycastParams.new()                      -- like Roblox's RaycastParams, but only what a model scene has:
	params.FilterType = "Exclude"                                 -- "Exclude" (default: the listed models are ignored) | "Include" (only the listed models are hit)
	params.FilterDescendantsInstances = { player, bullet }        -- Models (what world:addModel returns; for a plain table scene: the object tables)
	params.IgnoreInvisible = true                                 -- default: models with visible = false are not hit
	params:AddToFilter(other)                                     -- a model or a list of them

	const result = world:raycast(origin, direction, params)       -- origin, direction: vectors; params optional (a plain table with the same fields works too)
	if result then
		print(result.Instance, result.Position, result.Normal, result.Distance)
	end

	The ray runs from `origin` to `origin + direction`: like in Roblox the LENGTH of `direction` is how far it looks. A zero direction hits nothing. Returns nil on a miss.
	RaycastResult: Instance (the Model that was hit), Position (vector, world space), Normal (the face normal at the hit, unit length, always on the side the ray comes from),
	Distance (studs from the origin), and two extras Roblox does not have: Triangle (1-based number of the triangle in the model's best level of detail) and UV (vector:
	x = u, y = v, z = 0, interpolated at the hit, as the model stores them: `flipV` of mesh.luau is already applied).

	What is hit: the triangles of the model's best LOD (LOD 0), moved by the model's cframe, size and `centered`, whatever LOD / `shaders` / `transparency` the model is drawn with. Bones do not
	move the hit geometry (a Roblox MeshPart does not follow its bones either: use the bone's position with pose:getBoneCFrame for that). A model with doubleSided = false is hit from its
	front only (counter-clockwise triangles; a ray from behind goes through), a doubleSided model from both sides. There are no collision groups, CanCollide or water: every model of the
	list can be hit.

	Speed: the first ray at a model builds a BVH (a tree of boxes) of its triangles (about 0.3 s per 100 000 triangles, kept as long as the model lives); after that a ray costs about
	log2(triangles) box tests. world:prepareRaycast() builds them all at once (e.g. while loading) so the first ray in the game does not stutter. The renderer keeps a CPU copy of each model's
	vertices for this (renderer/resources.luau: model.cpu, 32 bytes per vertex).

]]

const Model = require("./entities/model")

const SOURCE_STRIDE = 32 -- bytes per vertex of model.cpu: position (3 x f32), normal (3), uv (2)
const LEAF_SIZE = 4 -- triangles per leaf at most

--------------------------------------------------------------------------
-- RaycastParams
--------------------------------------------------------------------------

const ParamsClass = {}
ParamsClass.__index = ParamsClass

export type RaycastParamsData = {
	FilterType: string,
	FilterDescendantsInstances: { any },
	IgnoreInvisible: boolean,
}

export type RaycastParams = typeof(setmetatable({} :: RaycastParamsData, ParamsClass))

export type RaycastResult = {
	Instance: any,
	Position: vector,
	Normal: vector,
	Distance: number,
	Triangle: number,
	UV: vector,
}

function ParamsClass.new(): RaycastParams
	return setmetatable(
		{ FilterType = "Exclude", FilterDescendantsInstances = {}, IgnoreInvisible = true } :: RaycastParamsData,
		ParamsClass
	)
end

-- One model (or object table) or a list of them -> the list.
const function asList(value: any): { any }
	if value == nil then
		return {}
	end
	if type(value) == "table" and not Model.isModel(value) and (value :: { [any]: any })[1] ~= nil then
		return value :: { any }
	end
	return { value }
end

-- Adds a model, or a list of models, to FilterDescendantsInstances.
function ParamsClass.AddToFilter(self: RaycastParams, instances: any)
	for _, instance in asList(instances) do
		if table.find(self.FilterDescendantsInstances, instance) == nil then
			table.insert(self.FilterDescendantsInstances, instance)
		end
	end
end

-- RaycastParams or a plain table -> (include, the set of listed models, ignoreInvisible).
const function readParams(params: any): (boolean, { [any]: boolean }, boolean)
	local include = false
	const listed: { [any]: boolean } = {}
	local ignoreInvisible = true
	if params ~= nil then
		if type(params) ~= "table" then
			error("raycast: the parameters must be a RaycastParams (or a table with its fields)", 3)
		end
		const p: { [string]: any } = params
		if p.FilterType ~= nil then
			const name = if type(p.FilterType) == "string" then string.lower(p.FilterType) else nil
			if name == "include" then
				include = true
			elseif name ~= "exclude" then
				error(`raycast: FilterType must be "Exclude" or "Include" (got "{tostring(p.FilterType)}")`, 3)
			end
		end
		for _, instance in asList(p.FilterDescendantsInstances) do
			listed[instance] = true
		end
		if p.IgnoreInvisible == false then
			ignoreInvisible = false
		end
	end
	return include, listed, ignoreInvisible
end

--------------------------------------------------------------------------
-- BVH
--------------------------------------------------------------------------

export type Bvh = {
	count: number, -- triangles
	first: number, -- the first vertex of the first triangle in model.cpu
	order: { number }, -- triangle numbers (1-based); a leaf is a range of this list
	bounds: { number }, -- 6 numbers per node: min x y z, max x y z
	left: { number }, -- inner node: its left child; 0 = a leaf
	right: { number }, -- inner node: its right child; leaf: the number of triangles
	start: { number }, -- leaf: the index in `order` of its first triangle
}

const cache: { [any]: Bvh } = setmetatable({}, { __mode = "k" }) :: any
const warned: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

const function build(cpu: buffer, firstVertex: number, count: number): Bvh
	const lox: { number } = table.create(count, 0)
	const loy: { number } = table.create(count, 0)
	const loz: { number } = table.create(count, 0)
	const hix: { number } = table.create(count, 0)
	const hiy: { number } = table.create(count, 0)
	const hiz: { number } = table.create(count, 0)
	const cx: { number } = table.create(count, 0)
	const cy: { number } = table.create(count, 0)
	const cz: { number } = table.create(count, 0)
	const order: { number } = table.create(count, 0)
	for t = 1, count do
		const o = (firstVertex + (t - 1) * 3) * SOURCE_STRIDE
		const ax, ay, az = buffer.readf32(cpu, o), buffer.readf32(cpu, o + 4), buffer.readf32(cpu, o + 8)
		const bx, by, bz =
			buffer.readf32(cpu, o + SOURCE_STRIDE),
			buffer.readf32(cpu, o + SOURCE_STRIDE + 4),
			buffer.readf32(cpu, o + SOURCE_STRIDE + 8)
		const qx, qy, qz =
			buffer.readf32(cpu, o + 2 * SOURCE_STRIDE),
			buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 4),
			buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 8)
		lox[t], loy[t], loz[t] = math.min(ax, bx, qx), math.min(ay, by, qy), math.min(az, bz, qz)
		hix[t], hiy[t], hiz[t] = math.max(ax, bx, qx), math.max(ay, by, qy), math.max(az, bz, qz)
		cx[t], cy[t], cz[t] = (ax + bx + qx) / 3, (ay + by + qy) / 3, (az + bz + qz) / 3
		order[t] = t
	end

	const bounds: { number } = {}
	const left: { number } = {}
	const right: { number } = {}
	const start: { number } = {}
	local nodes = 0

	-- the box around the triangles order[lo..hi]; appended to `bounds` as the next node (nodes are made in order, so the arrays stay dense)
	const function addNode(lo: number, hi: number)
		local mnx: number, mny: number, mnz: number = math.huge, math.huge, math.huge
		local mxx: number, mxy: number, mxz: number = -math.huge, -math.huge, -math.huge
		for i = lo, hi do
			const t = order[i]
			mnx = math.min(mnx, lox[t])
			mny = math.min(mny, loy[t])
			mnz = math.min(mnz, loz[t])
			mxx = math.max(mxx, hix[t])
			mxy = math.max(mxy, hiy[t])
			mxz = math.max(mxz, hiz[t])
		end
		const b = nodes * 6
		bounds[b + 1], bounds[b + 2], bounds[b + 3], bounds[b + 4], bounds[b + 5], bounds[b + 6] =
			mnx, mny, mnz, mxx, mxy, mxz
		nodes += 1
		left[nodes], right[nodes], start[nodes] = 0, 0, 0
	end

	addNode(1, count) -- node 1 = the root
	const stack: { number } = { 1, 1, count } -- node, lo, hi (three numbers per entry)
	while #stack > 0 do
		const hi: number = table.remove(stack) :: number
		const lo: number = table.remove(stack) :: number
		const id: number = table.remove(stack) :: number
		const n = hi - lo + 1
		if n <= LEAF_SIZE then
			start[id], right[id] = lo, n
			continue
		end
		-- split the longest side of the box around the centres of the triangles, at its middle
		local cmnx: number, cmny: number, cmnz: number = math.huge, math.huge, math.huge
		local cmxx: number, cmxy: number, cmxz: number = -math.huge, -math.huge, -math.huge
		for i = lo, hi do
			const t = order[i]
			cmnx = math.min(cmnx, cx[t])
			cmny = math.min(cmny, cy[t])
			cmnz = math.min(cmnz, cz[t])
			cmxx = math.max(cmxx, cx[t])
			cmxy = math.max(cmxy, cy[t])
			cmxz = math.max(cmxz, cz[t])
		end
		const ex, ey, ez = cmxx - cmnx, cmxy - cmny, cmxz - cmnz
		local axis: { number } = cx
		local split = (cmnx + cmxx) / 2
		if ey > ex and ey >= ez then
			axis, split = cy, (cmny + cmxy) / 2
		elseif ez > ex and ez > ey then
			axis, split = cz, (cmnz + cmxz) / 2
		end
		local i, j = lo, hi
		while i <= j do
			if axis[order[i]] < split then
				i += 1
			else
				order[i], order[j] = order[j], order[i]
				j -= 1
			end
		end
		local mid = i -- the first triangle of the right half
		if mid <= lo or mid > hi then
			mid = lo + n // 2 -- all centres are equal: split by number
		end
		addNode(lo, mid - 1)
		const l = nodes
		addNode(mid, hi)
		const r = nodes
		left[id], right[id] = l, r
		table.insert(stack, l)
		table.insert(stack, lo)
		table.insert(stack, mid - 1)
		table.insert(stack, r)
		table.insert(stack, mid)
		table.insert(stack, hi)
	end
	return {
		count = count,
		first = firstVertex,
		order = order,
		bounds = bounds,
		left = left,
		right = right,
		start = start,
	}
end

-- The BVH of a renderer model (made on the first call); nil when the model has no CPU copy of its vertices.
const function bvhOf(model: any): Bvh?
	const found = cache[model]
	if found ~= nil then
		return found
	end
	const cpu = model.cpu
	if typeof(cpu) ~= "buffer" then
		if not warned[model] then
			warned[model] = true
			warn("raycast: a model has no CPU copy of its vertices (model.cpu), it cannot be hit")
		end
		return nil
	end
	const range = if model.lods ~= nil then model.lods[1] else { first = 0, count = model.vertexCount }
	const count = range.count // 3
	if count <= 0 then
		return nil
	end
	const made = build(cpu :: buffer, range.first, count)
	cache[model] = made
	return made
end

-- Entry distance (along the ray, in units of the direction) of the ray into the box of node `id`; nil when it misses or enters after `limit`.
const function boxEntry(
	bounds: { number },
	id: number,
	ox: number,
	oy: number,
	oz: number,
	ix: number,
	iy: number,
	iz: number,
	limit: number
): number?
	const b = id * 6 - 5
	local a1: number = (bounds[b] - ox) * ix
	local a2: number = (bounds[b + 3] - ox) * ix
	local tn: number = math.min(a1, a2)
	local tf: number = math.max(a1, a2)
	a1 = (bounds[b + 1] - oy) * iy
	a2 = (bounds[b + 4] - oy) * iy
	tn = math.max(tn, math.min(a1, a2))
	tf = math.min(tf, math.max(a1, a2))
	a1 = (bounds[b + 2] - oz) * iz
	a2 = (bounds[b + 5] - oz) * iz
	tn = math.max(tn, math.min(a1, a2))
	tf = math.min(tf, math.max(a1, a2))
	if tf < 0 or tn > tf or tn > limit then
		return nil
	end
	return math.max(tn, 0)
end

--[[
	The nearest hit of the ray o + t * d (t from 0 to `limit`) with the triangles of `bvh`, all in the model's own space.
	Returns t, the triangle number, the barycentric u and v of the hit (the weights of the 2nd and 3rd vertex), nothing on a miss.
	front-facing = counter-clockwise seen from the ray; `flip` turns that round (a mirrored model); with doubleSided = false the back faces are skipped.
]]
const function intersect(
	bvh: Bvh,
	cpu: buffer,
	ox: number,
	oy: number,
	oz: number,
	dx: number,
	dy: number,
	dz: number,
	limit: number,
	doubleSided: boolean,
	flip: boolean,
	anyHit: boolean?
): (number?, number?, number?, number?)
	const ix = 1 / (if dx ~= 0 then dx else 1e-30)
	const iy = 1 / (if dy ~= 0 then dy else 1e-30)
	const iz = 1 / (if dz ~= 0 then dz else 1e-30)
	const bounds, left, right, start, order, first = bvh.bounds, bvh.left, bvh.right, bvh.start, bvh.order, bvh.first
	local bestT: number? = nil
	local bestTri: number? = nil
	local bestU, bestV = 0, 0
	local reach = limit
	if boxEntry(bounds, 1, ox, oy, oz, ix, iy, iz, reach) == nil then
		return nil, nil, nil, nil
	end
	const stack: { number } = { 1 }
	local sp = 1
	while sp > 0 do
		const id = stack[sp]
		sp -= 1
		const l = left[id]
		if l == 0 then
			-- a leaf: Moeller-Trumbore on each triangle
			const from = start[id]
			for k = from, from + right[id] - 1 do
				const tri = order[k]
				const o = (first + (tri - 1) * 3) * SOURCE_STRIDE
				const ax, ay, az = buffer.readf32(cpu, o), buffer.readf32(cpu, o + 4), buffer.readf32(cpu, o + 8)
				const e1x, e1y, e1z =
					buffer.readf32(cpu, o + SOURCE_STRIDE) - ax,
					buffer.readf32(cpu, o + SOURCE_STRIDE + 4) - ay,
					buffer.readf32(cpu, o + SOURCE_STRIDE + 8) - az
				const e2x, e2y, e2z =
					buffer.readf32(cpu, o + 2 * SOURCE_STRIDE) - ax,
					buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 4) - ay,
					buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 8) - az
				const px, py, pz = dy * e2z - dz * e2y, dz * e2x - dx * e2z, dx * e2y - dy * e2x -- d x e2
				const det = e1x * px + e1y * py + e1z * pz
				if det == 0 then
					continue -- parallel to the triangle (or a degenerate one)
				end
				if not doubleSided and ((det > 0) == flip) then
					continue -- seen from behind
				end
				const inv = 1 / det
				const tx, ty, tz = ox - ax, oy - ay, oz - az
				const u = (tx * px + ty * py + tz * pz) * inv
				if u < 0 or u > 1 then
					continue
				end
				const qx, qy, qz = ty * e1z - tz * e1y, tz * e1x - tx * e1z, tx * e1y - ty * e1x -- t x e1
				const v = (dx * qx + dy * qy + dz * qz) * inv
				if v < 0 or u + v > 1 then
					continue
				end
				const t = (e2x * qx + e2y * qy + e2z * qz) * inv
				if t >= 0 and t <= reach then
					reach, bestT, bestTri, bestU, bestV = t, t, tri, u, v
					if anyHit then
						return t, tri, u, v -- (shadow rays: any hit is enough)
					end
				end
			end
		else
			const r = right[id]
			const tl = boxEntry(bounds, l, ox, oy, oz, ix, iy, iz, reach)
			const tr = boxEntry(bounds, r, ox, oy, oz, ix, iy, iz, reach)
			if tl ~= nil and tr ~= nil then
				-- the nearer box is popped first
				if tl <= tr then
					stack[sp + 1], stack[sp + 2] = r, l
				else
					stack[sp + 1], stack[sp + 2] = l, r
				end
				sp += 2
			elseif tl ~= nil then
				sp += 1
				stack[sp] = l
			elseif tr ~= nil then
				sp += 1
				stack[sp] = r
			end
		end
	end
	return bestT, bestTri, bestU, bestV
end

--------------------------------------------------------------------------
-- cast
--------------------------------------------------------------------------

const module = {}

module.RaycastParams = ParamsClass

-- For scene/lightmap.luau (rays against a BVH it built itself): build(cpu, firstVertex, triangleCount) and intersect, see above. `cpu` has the 32 byte vertices of model.cpu.
module.build = build
module.intersect = intersect

--[[
	The nearest hit of the ray from `origin` to `origin + direction` with `objects` (a World's `objects`, or the objects of a plain table scene), or nil. See the header.
]]
function module.cast(objects: { any }, origin: vector, direction: vector, params: any?): RaycastResult?
	if typeof(origin) ~= "vector" or typeof(direction) ~= "vector" then
		error("raycast: origin and direction must be vectors (vector.create(x, y, z))", 3)
	end
	const length = vector.magnitude(direction)
	if length == 0 or length ~= length then
		return nil
	end
	const include, listed, ignoreInvisible = readParams(params)
	local limit = 1 -- the ray ends at t = 1: origin + direction
	local hitSource: any = nil
	local hitObj: any = nil
	local hitBvh: any = nil
	local hitCpu: any = nil
	local hitTri: number, hitU: number, hitV: number = 0, 0, 0
	for _, source in objects do
		if (listed[source] == true) ~= include then
			continue -- excluded (or not among the included)
		end
		const obj = Model.from(source)
		const model: any = obj.model
		if model == nil or (ignoreInvisible and not obj.visible) then
			continue
		end
		const s = obj.size
		if s.x == 0 or s.y == 0 or s.z == 0 then
			continue
		end
		const bvh = bvhOf(model)
		if bvh == nil then
			continue
		end
		-- the ray in the model's own units: the model -> world matrix is a rotation, a scale and a shift, so `t` is the same on both sides
		const cf = obj.cframe
		const o = obj:toModelSpace(origin)
		const d = cf:VectorToObjectSpace(direction)
		const t, tri, u, v = intersect(
			bvh,
			model.cpu,
			o.x,
			o.y,
			o.z,
			d.x / s.x,
			d.y / s.y,
			d.z / s.z,
			limit,
			obj.doubleSided,
			s.x * s.y * s.z < 0
		)
		if t ~= nil and tri ~= nil and u ~= nil and v ~= nil then
			limit = t
			hitSource, hitObj, hitBvh, hitCpu, hitTri, hitU, hitV = source, obj, bvh, model.cpu, tri, u, v
		end
	end
	if hitObj == nil or hitBvh == nil or hitCpu == nil then
		return nil
	end
	-- the face normal of the triangle: model space -> world (normals use the inverse of the scale), turned to the side the ray came from
	const base = (hitBvh.first + (hitTri - 1) * 3) * SOURCE_STRIDE
	const ax, ay, az = buffer.readf32(hitCpu, base), buffer.readf32(hitCpu, base + 4), buffer.readf32(hitCpu, base + 8)
	const bx, by, bz =
		buffer.readf32(hitCpu, base + SOURCE_STRIDE),
		buffer.readf32(hitCpu, base + SOURCE_STRIDE + 4),
		buffer.readf32(hitCpu, base + SOURCE_STRIDE + 8)
	const qx, qy, qz =
		buffer.readf32(hitCpu, base + 2 * SOURCE_STRIDE),
		buffer.readf32(hitCpu, base + 2 * SOURCE_STRIDE + 4),
		buffer.readf32(hitCpu, base + 2 * SOURCE_STRIDE + 8)
	const e1x, e1y, e1z, e2x, e2y, e2z = bx - ax, by - ay, bz - az, qx - ax, qy - ay, qz - az
	const target = hitObj :: Model.Model
	const s = target.size
	const local_ =
		vector.create((e1y * e2z - e1z * e2y) / s.x, (e1z * e2x - e1x * e2z) / s.y, (e1x * e2y - e1y * e2x) / s.z)
	local normal = target.cframe:VectorToWorldSpace(local_)
	const nl = vector.magnitude(normal)
	normal = if nl > 0 then normal / nl else vector.create(0, 1, 0)
	if vector.dot(normal, direction) > 0 then
		normal = -normal
	end
	const w = 1 - hitU - hitV
	const uvA, uvB, uvC = base + 24, base + SOURCE_STRIDE + 24, base + 2 * SOURCE_STRIDE + 24
	const uvx = w * buffer.readf32(hitCpu, uvA)
		+ hitU * buffer.readf32(hitCpu, uvB)
		+ hitV * buffer.readf32(hitCpu, uvC)
	const uvy = w * buffer.readf32(hitCpu, uvA + 4)
		+ hitU * buffer.readf32(hitCpu, uvB + 4)
		+ hitV * buffer.readf32(hitCpu, uvC + 4)
	return {
		Instance = hitSource,
		Position = origin + direction * limit,
		Normal = normal,
		Distance = limit * length,
		Triangle = hitTri,
		UV = vector.create(uvx, uvy, 0),
	}
end

-- Builds the BVH of every model of `objects` now (instead of at its first ray).
function module.prepare(objects: { any })
	for _, source in objects do
		const obj = Model.from(source)
		if obj.model ~= nil then
			bvhOf(obj.model)
		end
	end
end

return module
