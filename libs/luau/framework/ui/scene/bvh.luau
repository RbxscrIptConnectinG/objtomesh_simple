--!strict
--[[
	scene/bvh.luau - the tree of boxes (BVH) over triangles and the ray test against it. No requires: the lightmap worker threads load this module, so it must stay light.

	const bvh = Bvh.build(cpu, firstVertex, triangleCount)        -- cpu: 32 byte vertices (position 3 x f32, normal 3, uv 2), three per triangle
	const t, tri, u, v = Bvh.intersect(bvh, cpu, ox, oy, oz, dx, dy, dz, limit, doubleSided, flip, anyHit)
	const bytes = Bvh.serialize(bvh)                              -- the whole tree in one buffer (what a worker thread reads from shared memory) ...
	const same = Bvh.deserialize(bytes)                           -- ... and back
]]

const SOURCE_STRIDE = 32 -- bytes per vertex of model.cpu: position (3 x f32), normal (3), uv (2)
const LEAF_SIZE = 4 -- triangles per leaf at most

export type Bvh = {
	count: number, -- triangles
	first: number, -- the first vertex of the first triangle in model.cpu
	order: { number }, -- triangle numbers (1-based); a leaf is a range of this list
	bounds: { number }, -- 6 numbers per node: min x y z, max x y z
	left: { number }, -- inner node: its left child; 0 = a leaf
	right: { number }, -- inner node: its right child; leaf: the number of triangles
	start: { number }, -- leaf: the index in `order` of its first triangle
}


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
		const bx, by, bz = buffer.readf32(cpu, o + SOURCE_STRIDE), buffer.readf32(cpu, o + SOURCE_STRIDE + 4), buffer.readf32(cpu, o + SOURCE_STRIDE + 8)
		const qx, qy, qz = buffer.readf32(cpu, o + 2 * SOURCE_STRIDE), buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 4), buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 8)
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
		bounds[b + 1], bounds[b + 2], bounds[b + 3], bounds[b + 4], bounds[b + 5], bounds[b + 6] = mnx, mny, mnz, mxx, mxy, mxz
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
	return { count = count, first = firstVertex, order = order, bounds = bounds, left = left, right = right, start = start }
end


const function boxEntry(bounds: { number }, id: number, ox: number, oy: number, oz: number, ix: number, iy: number, iz: number, limit: number): number?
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
	bvh: Bvh, cpu: buffer, ox: number, oy: number, oz: number, dx: number, dy: number, dz: number, limit: number, doubleSided: boolean, flip: boolean, anyHit: boolean?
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
				const e1x, e1y, e1z = buffer.readf32(cpu, o + SOURCE_STRIDE) - ax, buffer.readf32(cpu, o + SOURCE_STRIDE + 4) - ay, buffer.readf32(cpu, o + SOURCE_STRIDE + 8) - az
				const e2x, e2y, e2z = buffer.readf32(cpu, o + 2 * SOURCE_STRIDE) - ax, buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 4) - ay, buffer.readf32(cpu, o + 2 * SOURCE_STRIDE + 8) - az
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


-- The tree as one buffer: a header of four u32 (triangles, first vertex, nodes, entries of `order`), then order (u32), bounds (6 x f64 per node), left, right, start (u32 per node).
const function serialize(bvh: Bvh): buffer
	const nodes = #bvh.left
	const orderLen = #bvh.order
	const boundsAt = 16 + orderLen * 4
	const leftAt = boundsAt + nodes * 48
	const rightAt = leftAt + nodes * 4
	const startAt = rightAt + nodes * 4
	const out = buffer.create(startAt + nodes * 4)
	buffer.writeu32(out, 0, bvh.count)
	buffer.writeu32(out, 4, bvh.first)
	buffer.writeu32(out, 8, nodes)
	buffer.writeu32(out, 12, orderLen)
	const order, bounds, left, right, start = bvh.order, bvh.bounds, bvh.left, bvh.right, bvh.start
	for i = 1, orderLen do
		buffer.writeu32(out, 16 + (i - 1) * 4, order[i])
	end
	for i = 1, nodes * 6 do
		buffer.writef64(out, boundsAt + (i - 1) * 8, bounds[i])
	end
	for i = 1, nodes do
		buffer.writeu32(out, leftAt + (i - 1) * 4, left[i])
		buffer.writeu32(out, rightAt + (i - 1) * 4, right[i])
		buffer.writeu32(out, startAt + (i - 1) * 4, start[i])
	end
	return out
end

const function deserialize(data: buffer): Bvh
	const count, first, nodes, orderLen = buffer.readu32(data, 0), buffer.readu32(data, 4), buffer.readu32(data, 8), buffer.readu32(data, 12)
	const boundsAt = 16 + orderLen * 4
	const leftAt = boundsAt + nodes * 48
	const rightAt = leftAt + nodes * 4
	const startAt = rightAt + nodes * 4
	const order: { number } = table.create(orderLen, 0)
	const bounds: { number } = table.create(nodes * 6, 0)
	const left: { number } = table.create(nodes, 0)
	const right: { number } = table.create(nodes, 0)
	const start: { number } = table.create(nodes, 0)
	for i = 1, orderLen do
		order[i] = buffer.readu32(data, 16 + (i - 1) * 4)
	end
	for i = 1, nodes * 6 do
		bounds[i] = buffer.readf64(data, boundsAt + (i - 1) * 8)
	end
	for i = 1, nodes do
		left[i] = buffer.readu32(data, leftAt + (i - 1) * 4)
		right[i] = buffer.readu32(data, rightAt + (i - 1) * 4)
		start[i] = buffer.readu32(data, startAt + (i - 1) * 4)
	end
	return { count = count, first = first, order = order, bounds = bounds, left = left, right = right, start = start }
end

return {
	build = build,
	intersect = intersect,
	serialize = serialize,
	deserialize = deserialize,
}
