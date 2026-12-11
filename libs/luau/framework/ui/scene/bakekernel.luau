--!strict
--[[
	scene/bakekernel.luau - the ray loops of the lightmap bake (scene/lightmap.luau): the luxel passes (sun + sky + bounces), the visibility rays between patches, the final gather.

	They live here and not in lightmap.luau so that the SAME code runs on the bake's own thread (one thread: no threads available, `threads = 0`, or a chunk a worker could not do) and in
	the worker threads (scene/bakeworker.luau, `zune.thread`). The kernel only needs buffers and numbers: no scene, no renderer, no skybox object, so a worker can build it from shared memory.
	Every luxel uses its own random seed, so the result does not depend on the number of threads.

	const kernel = Kernel.new({ params = params, wbuf = wbuf, triAt = triAt, rhoTri = rhoTri, bvh = bvh, faces = faces })
	kernel.pass(pass, y0, y1, rowBase, direct, sunOpen, current, previous, hook)      -- the luxel rows y0 .. y1 - 1 of pass `pass`
	kernel.gather(y0, y1, rowBase, patchOf, emit, final, rays, hook)                 -- the final gather of the rows (adds its light to `final`)
	kernel.transfers(first, last, count, patches, sink, hook)                        -- the visibility rays of the patches first .. last against all the later ones

	`rowBase` = the luxel (index in the atlas) that the first element of the buffers `direct`, `sunOpen`, `current` and `final` stands for: 0 when they are whole atlases, y0 * size when they only
	hold the rows of one chunk. `triAt`, `patchOf` and `previous` are always whole atlases.
]]

const Bvh = require("./bvh")
const SkySample = require("./skysample")

-- The point of the triangle (u0, v0), (u1, v1), (u2, v2) that is nearest to (px, py) (all in the same 2D space; the point itself when it is inside).
const function nearestInTriangle(px: number, py: number, u0: number, v0: number, u1: number, v1: number, u2: number, v2: number): (number, number)
	const det = (v1 - v2) * (u0 - u2) + (u2 - u1) * (v0 - v2)
	if math.abs(det) > 1e-12 then
		const l0 = ((v1 - v2) * (px - u2) + (u2 - u1) * (py - v2)) / det
		const l1 = ((v2 - v0) * (px - u2) + (u0 - u2) * (py - v2)) / det
		if l0 >= 0 and l1 >= 0 and l0 + l1 <= 1 then
			return px, py
		end
	end
	local bx, by, best = u0, v0, math.huge
	const us = { u0, u1, u2 }
	const vs = { v0, v1, v2 }
	for k = 1, 3 do
		const ax, ay = us[k], vs[k]
		const bx2, by2 = us[k % 3 + 1], vs[k % 3 + 1]
		const ex, ey = bx2 - ax, by2 - ay
		const len2 = ex * ex + ey * ey
		const t = if len2 > 1e-18 then math.clamp(((px - ax) * ex + (py - ay) * ey) / len2, 0, 1) else 0
		const cx, cy = ax + ex * t, ay + ey * t
		const d = (cx - px) * (cx - px) + (cy - py) * (cy - py)
		if d < best then
			best, bx, by = d, cx, cy
		end
	end
	return bx, by
end

const VERTEX = 32 -- bytes per vertex of the world buffer: position (3 x f32), normal (3), uv = atlas position (2)

-- Everything numeric that the kernel needs (so it fits one array of f64 in shared memory: encode / decode).
export type Params = {
	size: number, -- the atlas: size x size luxels
	bias: number,
	maxDistance: number,
	triCount: number, -- triangles in the world buffer (the buffer has triCount * 3 * 32 bytes)
	bvhBytes: number, -- size of the serialized BVH
	-- the sun
	hasSun: number, -- 1 / 0
	sunDx: number, sunDy: number, sunDz: number, -- the direction to the sun
	sunTx: number, sunTy: number, sunTz: number, -- two directions across it (the disc)
	sunBx: number, sunBy: number, sunBz: number,
	sunRadius: number,
	sunR: number, sunG: number, sunB: number,
	perSub: number, -- shadow rays per sub-sample
	subCount: number, -- sub-samples per luxel (1 .. 5), the offsets are sub1x, sub1y .. sub5x, sub5y
	sub1x: number, sub1y: number, sub2x: number, sub2y: number, sub3x: number, sub3y: number, sub4x: number, sub4y: number, sub5x: number, sub5y: number,
	-- the sky
	rayCount: number, -- sky / bounce rays per luxel
	useSkybox: number, -- 1 / 0 (the six faces of the small cube come in `faces`)
	skySize: number,
	skyRotation: number,
	skyOrient: number, -- the orientation code of the skybox's pictures (skysample.luau)
	skyIntensity: number,
	skyScale: number,
	uniformR: number, uniformG: number, uniformB: number, -- the sky when there is no skybox
	fallbackR: number, fallbackG: number, fallbackB: number, -- the light of a surface without a lightmap (for the bounces)
}

-- the order of the fields in the buffer
const PARAM_NAMES: { string } = {
	"size", "bias", "maxDistance", "triCount", "bvhBytes",
	"hasSun", "sunDx", "sunDy", "sunDz", "sunTx", "sunTy", "sunTz", "sunBx", "sunBy", "sunBz", "sunRadius", "sunR", "sunG", "sunB",
	"perSub", "subCount", "sub1x", "sub1y", "sub2x", "sub2y", "sub3x", "sub3y", "sub4x", "sub4y", "sub5x", "sub5y",
	"rayCount", "useSkybox", "skySize", "skyRotation", "skyOrient", "skyIntensity", "skyScale", "uniformR", "uniformG", "uniformB", "fallbackR", "fallbackG", "fallbackB",
}

export type Data = {
	params: Params,
	wbuf: buffer, -- the triangles in world space, 3 vertices of 32 bytes each
	triAt: buffer, -- the triangle (1-based, 0 = none) of every luxel, u32
	rhoTri: buffer, -- the colour (reflectivity) of every triangle, 3 x f32
	bvh: Bvh.Bvh,
	faces: SkySample.Faces?,
}

-- The records of the transfers between patches: (i, j, F(i from j), F(j from i)) of 16 bytes, and the sum of the form factors of every patch.
export type Sink = { coo: buffer, cap: number, pairs: number, rowSum: { number } }

export type Kernel = {
	luxel: (x: number, y: number, g: number, ox: number, oy: number) -> (vector, vector, vector), -- the surface at a luxel (or at a sub-sample of it): position, smooth normal, face normal
	pass: (pass: number, y0: number, y1: number, rowBase: number, direct: buffer, sunOpen: buffer, current: buffer, previous: buffer, hook: ((number) -> ())?) -> (),
	gather: (y0: number, y1: number, rowBase: number, patchOf: buffer, emit: buffer, final: buffer, rays: number, hook: ((number) -> ())?) -> (),
	transfers: (first: number, last: number, count: number, patches: buffer, sink: Sink, hook: ((number) -> ())?) -> (),
}

const module = {}

-- A tangent frame around a unit normal.
function module.frame(n: vector): (vector, vector)
	const helper = if math.abs(n.x) > 0.9 then vector.create(0, 1, 0) else vector.create(1, 0, 0)
	const t = vector.normalize(vector.cross(helper, n))
	return t, vector.cross(n, t)
end

function module.xorshift(s: number): number
	local v = bit32.bxor(s, bit32.lshift(s, 13))
	v = bit32.bxor(v, bit32.rshift(v, 17))
	return bit32.bxor(v, bit32.lshift(v, 5))
end

const frame = module.frame
const xorshift = module.xorshift

function module.encode(params: Params): buffer
	const out = buffer.create(#PARAM_NAMES * 8)
	const fields: { [string]: number } = params :: any
	for i, name in PARAM_NAMES do
		buffer.writef64(out, (i - 1) * 8, fields[name])
	end
	return out
end

function module.decode(data: buffer): Params
	const fields: { [string]: number } = {}
	for i, name in PARAM_NAMES do
		fields[name] = buffer.readf64(data, (i - 1) * 8)
	end
	return fields :: any
end

module.PARAM_BYTES = #PARAM_NAMES * 8
module.nearestInTriangle = nearestInTriangle
module.VERTEX = VERTEX

function module.newSink(count: number): Sink
	return { coo = buffer.create(16 * 65536), cap = 65536, pairs = 0, rowSum = table.create(count, 0) }
end

-- How the visibility work of `count` patches is cut into `chunks` ranges of patch rows with about the same number of rays (row i has count - i pairs, so the first rows are the longest):
-- returns the first and last row of every chunk (fewer than `chunks` when there are few rows). The bake and the workers cut it the same way.
function module.splitTransfers(count: number, chunks: number): ({ number }, { number })
	const firsts: { number } = {}
	const lasts: { number } = {}
	const rows = count - 1
	if rows < 1 then
		return firsts, lasts
	end
	const n = math.clamp(chunks, 1, rows)
	const totalPairs = rows * (rows + 1) / 2
	local row = 1
	for c = 1, n do
		if row > rows then
			break
		end
		const first = row
		-- the rows until the pairs so far reach c / n of all: pairs(1 .. r) = r * (2 * rows - r + 1) / 2
		const goal = totalPairs * c / n
		local last = first
		while last < rows and last * (2 * rows - last + 1) / 2 < goal do
			last += 1
		end
		if c == n then
			last = rows
		end
		table.insert(firsts, first)
		table.insert(lasts, last)
		row = last + 1
	end
	return firsts, lasts
end

function module.new(data: Data): Kernel
	const p = data.params
	const wbuf, triAt, rhoTri, bvh, faces = data.wbuf, data.triAt, data.rhoTri, data.bvh, data.faces
	const size = p.size
	const sizeSq = size * size
	const bias = p.bias
	const maxDistance = p.maxDistance
	const hasSun = p.hasSun ~= 0
	const sunDir = vector.create(p.sunDx, p.sunDy, p.sunDz)
	const sunT = vector.create(p.sunTx, p.sunTy, p.sunTz)
	const sunB2 = vector.create(p.sunBx, p.sunBy, p.sunBz)
	const sunRadius = p.sunRadius
	const sunR, sunG, sunB = p.sunR, p.sunG, p.sunB
	const perSub = p.perSub
	const rayCount = p.rayCount
	const useSkybox = p.useSkybox ~= 0 and faces ~= nil
	const skySize, skyRotation, skyOrient, skyIntensity, skyScale = p.skySize, p.skyRotation, p.skyOrient, p.skyIntensity, p.skyScale
	const uniformR, uniformG, uniformB = p.uniformR, p.uniformG, p.uniformB
	const fallbackR, fallbackG, fallbackB = p.fallbackR, p.fallbackG, p.fallbackB
	const subs: { { number } } = {}
	const subValues: { number } = { p.sub1x, p.sub1y, p.sub2x, p.sub2y, p.sub3x, p.sub3y, p.sub4x, p.sub4y, p.sub5x, p.sub5y }
	for i = 1, math.clamp(math.floor(p.subCount), 1, 5) do
		table.insert(subs, { subValues[i * 2 - 1], subValues[i * 2] })
	end
	const inv32 = 1 / 4294967296

	-- the surface at a luxel, or at a sub-sample of it (ox, oy luxels from its centre): position, smooth normal, and the normal of the triangle (facing the same way) for the ray start
	const function luxel(x: number, y: number, g: number, ox: number, oy: number): (vector, vector, vector)
		const o3 = (g - 1) * 3 * VERTEX
		const u0, v0 = buffer.readf32(wbuf, o3 + 24) * size, buffer.readf32(wbuf, o3 + 28) * size
		const u1, v1 = buffer.readf32(wbuf, o3 + VERTEX + 24) * size, buffer.readf32(wbuf, o3 + VERTEX + 28) * size
		const u2, v2 = buffer.readf32(wbuf, o3 + 2 * VERTEX + 24) * size, buffer.readf32(wbuf, o3 + 2 * VERTEX + 28) * size
		const det = (v1 - v2) * (u0 - u2) + (u2 - u1) * (v0 - v2)
		local px, py = x + 0.5 + ox, y + 0.5 + oy
		local l0 = ((v1 - v2) * (px - u2) + (u2 - u1) * (py - v2)) / det
		local l1 = ((v2 - v0) * (px - u2) + (u0 - u2) * (py - v2)) / det
		local l2 = 1 - l0 - l1
		if l0 < 0 or l1 < 0 or l2 < 0 then
			-- the sub-sample is outside the triangle (on the plane past its edge): use the centre of the luxel instead; a luxel that only touches a thin triangle (its centre is
			-- outside: see the atlas step "the luxels" in lightmap.luau) takes the nearest point of the triangle, so it is always a point ON the surface
			px, py = nearestInTriangle(x + 0.5, y + 0.5, u0, v0, u1, v1, u2, v2)
			l0 = ((v1 - v2) * (px - u2) + (u2 - u1) * (py - v2)) / det
			l1 = ((v2 - v0) * (px - u2) + (u0 - u2) * (py - v2)) / det
			l2 = 1 - l0 - l1
		end
		const function point(k: number, off: number): vector
			const b = o3 + k * VERTEX + off
			return vector.create(buffer.readf32(wbuf, b), buffer.readf32(wbuf, b + 4), buffer.readf32(wbuf, b + 8))
		end
		const pos = point(0, 0) * l0 + point(1, 0) * l1 + point(2, 0) * l2
		const face = vector.cross(point(1, 0) - point(0, 0), point(2, 0) - point(0, 0))
		local n = point(0, 12) * l0 + point(1, 12) * l1 + point(2, 12) * l2
		const nl = vector.magnitude(n)
		const fl = vector.magnitude(face)
		const fn = if fl > 1e-12 then face / fl else vector.create(0, 1, 0)
		n = if nl > 1e-6 then n / nl else fn
		return pos, n, if vector.dot(fn, n) < 0 then -fn else fn
	end

	-- the luxel (index into the atlas) under a ray hit: the triangle number `tri` (1-based, in the world buffer) and the barycentric hu, hv of the hit; -1 when that triangle has no lightmap
	const neighbours = { 1, -1, size, -size, size + 1, size - 1, -size + 1, -size - 1 }
	const function hitLuxel(tri: number, hu: number, hv: number): number
		const o3 = (tri - 1) * 3 * VERTEX
		const au = buffer.readf32(wbuf, o3 + 24)
		if au < 0 then
			return -1
		end
		const w0 = 1 - hu - hv
		const hx = math.clamp(math.floor((w0 * au + hu * buffer.readf32(wbuf, o3 + VERTEX + 24) + hv * buffer.readf32(wbuf, o3 + 2 * VERTEX + 24)) * size), 0, size - 1)
		const hy = math.clamp(math.floor((w0 * buffer.readf32(wbuf, o3 + 28) + hu * buffer.readf32(wbuf, o3 + VERTEX + 28) + hv * buffer.readf32(wbuf, o3 + 2 * VERTEX + 28)) * size), 0, size - 1)
		local at = hy * size + hx
		if buffer.readu32(triAt, at * 4) == 0 then
			-- the centre of that texel is not on a surface: take a covered neighbour
			for _, off in neighbours do
				const nb = at + off
				if nb >= 0 and nb < sizeSq and buffer.readu32(triAt, nb * 4) ~= 0 then
					at = nb
					break
				end
			end
		end
		return at
	end

	-- the colour (reflectivity) of a triangle
	const function rhoOf(tri: number): (number, number, number)
		const o = (tri - 1) * 12
		return buffer.readf32(rhoTri, o), buffer.readf32(rhoTri, o + 4), buffer.readf32(rhoTri, o + 8)
	end

	-- the luxel rows y0 .. y1 - 1 of one pass. Pass 0 = the sun (sub-samples, soft) + the sky (rays that leave the scene) = the direct light; every further pass adds the light of
	-- `previous` at the places the rays hit (bounces). direct (the light of the sun: written by pass 0, read by the others), sunOpen and current (direct + sky + bounces) are written here.
	const function pass(passIndex: number, y0: number, y1: number, rowBase: number, direct: buffer, sunOpen: buffer, current: buffer, previous: buffer, hook: ((number) -> ())?)
		const bounced = passIndex > 0
		local counted = 0
		for y = y0, y1 - 1 do
			for x = 0, size - 1 do
				const idx = y * size + x
				const g = buffer.readu32(triAt, idx * 4)
				if g == 0 then
					continue
				end
				const at12 = (idx - rowBase) * 12
				const p0, n, fn = luxel(x, y, g, 0, 0)
				const start = p0 + fn * bias
				local s = ((idx % 4194304) * 747796405 + (idx // 4194304) * 2891336453 + passIndex * 12345 + 2891336453) % 4294967296
				if s == 0 then
					s = 1
				end
				s = xorshift(s)
				if passIndex == 0 then
					-- the sun: shadow rays through its disc, from every sub-sample of the luxel
					local dr, dg, db = 0.0, 0.0, 0.0
					local open = 0.0
					if hasSun then
						local acc, acc0 = 0.0, 0.0
						for _, sub in subs do
							local sp, sn, sf = p0, n, fn
							if sub[1] ~= 0 or sub[2] ~= 0 then
								sp, sn, sf = luxel(x, y, g, sub[1], sub[2])
							end
							const ndl = vector.dot(sn, sunDir)
							acc0 += math.max(ndl, 0)
							if ndl > 0 then
								const origin = sp + sf * bias
								local lit = 0
								-- the samples of the sun's disc: a spiral (golden angle, equal areas) with a random turn per luxel, much less grain than independent random points
								s = xorshift(s)
								const turn = s * inv32 * 6.283185307
								for i = 0, perSub - 1 do
									s = xorshift(s)
									const a = turn + i * 2.399963
									const r = math.sqrt((i + s * inv32) / perSub) * sunRadius
									const d = vector.normalize(sunDir + sunT * (math.cos(a) * r) + sunB2 * (math.sin(a) * r))
									const hit = Bvh.intersect(bvh, wbuf, origin.x, origin.y, origin.z, d.x, d.y, d.z, maxDistance, true, false, true)
									if hit == nil then
										lit += 1
									end
								end
								acc += ndl * lit / perSub
							end
						end
						const k = acc / #subs
						dr, dg, db = sunR * k, sunG * k, sunB * k
						open = acc0 / #subs
					end
					buffer.writef32(sunOpen, (idx - rowBase) * 4, open)
					buffer.writef32(direct, at12, dr)
					buffer.writef32(direct, at12 + 4, dg)
					buffer.writef32(direct, at12 + 8, db)
				end
				-- the sky and the bounces: cosine-weighted rays (stratified over the hemisphere)
				const t, b = frame(n)
				const side = math.max(math.floor(math.sqrt(rayCount) + 0.5), 1)
				const total = side * side
				local ar, ag, ab = 0.0, 0.0, 0.0
				for i = 0, total - 1 do
					s = xorshift(s)
					const r1 = ((i % side) + s * inv32) / side
					s = xorshift(s)
					const r2 = ((i // side) + s * inv32) / side
					const phi = 6.283185307 * r1
					const rr = math.sqrt(r2)
					const d = t * (math.cos(phi) * rr) + b * (math.sin(phi) * rr) + n * math.sqrt(1 - r2)
					local hitT: number? = nil
					local tri: number? = nil
					local hu: number? = nil
					local hv: number? = nil
					if bounced then
						hitT, tri, hu, hv = Bvh.intersect(bvh, wbuf, start.x, start.y, start.z, d.x, d.y, d.z, maxDistance, true, false, false)
					else
						hitT, tri = Bvh.intersect(bvh, wbuf, start.x, start.y, start.z, d.x, d.y, d.z, maxDistance, true, false, true)
					end
					if hitT == nil then
						if useSkybox then
							const sr, sg, sb = SkySample.sample(faces :: SkySample.Faces, skySize, skyRotation, skyIntensity, d, skyOrient)
							ar += sr * skyScale
							ag += sg * skyScale
							ab += sb * skyScale
						else
							ar += uniformR
							ag += uniformG
							ab += uniformB
						end
					elseif bounced and tri ~= nil and hu ~= nil and hv ~= nil then
						const rr0, rg0, rb0 = rhoOf(tri)
						const at = hitLuxel(tri, hu, hv)
						if at < 0 then
							ar += rr0 * fallbackR
							ag += rg0 * fallbackG
							ab += rb0 * fallbackB
						else
							ar += rr0 * buffer.readf32(previous, at * 12)
							ag += rg0 * buffer.readf32(previous, at * 12 + 4)
							ab += rb0 * buffer.readf32(previous, at * 12 + 8)
						end
					end
					-- (anyHit rays of pass 0: a hit = no sky and no bounce, nothing to add)
				end
				buffer.writef32(current, at12, buffer.readf32(direct, at12) + ar / total)
				buffer.writef32(current, at12 + 4, buffer.readf32(direct, at12 + 4) + ag / total)
				buffer.writef32(current, at12 + 8, buffer.readf32(direct, at12 + 8) + ab / total)
				counted += 1
				if hook ~= nil and counted % 64 == 0 then
					hook(y + x / size)
				end
			end
		end
	end

	-- Hybrid: the final gather of the rows y0 .. y1 - 1. Every luxel shoots `rays` cosine rays; a ray that hits a surface brings the TOTAL light of the patch it hit (direct + all bounces,
	-- times its colour: `emit`, 3 x f32 per patch) or, on a surface without a patch, the fallback light. What the luxel gathers is ADDED to `final`.
	const function gather(y0: number, y1: number, rowBase: number, patchOf: buffer, emit: buffer, final: buffer, total: number, hook: ((number) -> ())?)
		const side = math.max(math.floor(math.sqrt(total) + 0.5), 1)
		const rays = side * side
		local done = 0
		for y = y0, y1 - 1 do
			for x = 0, size - 1 do
				const idx = y * size + x
				const g = buffer.readu32(triAt, idx * 4)
				if g == 0 then
					continue
				end
				const p0, n, fn = luxel(x, y, g, 0, 0)
				const start = p0 + fn * bias
				const t, b = frame(n)
				local s = ((idx % 4194304) * 747796405 + (idx // 4194304) * 2891336453 + 99991) % 4294967296
				if s == 0 then
					s = 1
				end
				s = xorshift(s)
				local ar, ag, ab = 0.0, 0.0, 0.0
				for i = 0, rays - 1 do
					s = xorshift(s)
					const r1 = ((i % side) + s * inv32) / side
					s = xorshift(s)
					const r2 = ((i // side) + s * inv32) / side
					const phi = 6.283185307 * r1
					const rr = math.sqrt(r2)
					const d = t * (math.cos(phi) * rr) + b * (math.sin(phi) * rr) + n * math.sqrt(1 - r2)
					const hitT, tri, hu, hv = Bvh.intersect(bvh, wbuf, start.x, start.y, start.z, d.x, d.y, d.z, maxDistance, true, false, false)
					if hitT ~= nil and tri ~= nil and hu ~= nil and hv ~= nil then
						const at = hitLuxel(tri, hu, hv)
						const id = if at >= 0 then buffer.readu32(patchOf, at * 4) else 0
						if id ~= 0 then
							const e = (id - 1) * 12
							ar += buffer.readf32(emit, e)
							ag += buffer.readf32(emit, e + 4)
							ab += buffer.readf32(emit, e + 8)
						else
							const rr0, rg0, rb0 = rhoOf(tri)
							ar += rr0 * fallbackR
							ag += rg0 * fallbackG
							ab += rb0 * fallbackB
						end
					end
				end
				const o = (idx - rowBase) * 12
				buffer.writef32(final, o, buffer.readf32(final, o) + ar / rays)
				buffer.writef32(final, o + 4, buffer.readf32(final, o + 4) + ag / rays)
				buffer.writef32(final, o + 8, buffer.readf32(final, o + 8) + ab / rays)
				done += 1
				if hook ~= nil and done % 64 == 0 then
					hook(y + x / size)
				end
			end
		end
	end

	-- the patches of the last call of `transfers` (so that a worker or a loop of chunks reads them once)
	local loadedFrom: buffer? = nil
	local pX: { number } = {}
	local pY: { number } = {}
	local pZ: { number } = {}
	local nX: { number } = {}
	local nY: { number } = {}
	local nZ: { number } = {}
	local area: { number } = {}

	-- The transfers of the patches first .. last (1-based): every pair (i, j) with j > i that faces each other, with a form factor each way (reciprocal) and one ray for the visibility.
	-- `patches`: 7 x f64 per patch (x, y, z, normal x, y, z, area). The records and the row sums are added to `sink`.
	const function transfers(first: number, last: number, count: number, patches: buffer, sink: Sink, hook: ((number) -> ())?)
		if loadedFrom ~= patches then
			loadedFrom = patches
			pX, pY, pZ, nX, nY, nZ, area = table.create(count, 0), table.create(count, 0), table.create(count, 0), table.create(count, 0), table.create(count, 0), table.create(count, 0), table.create(count, 0)
			for i = 1, count do
				const o = (i - 1) * 56
				pX[i], pY[i], pZ[i] = buffer.readf64(patches, o), buffer.readf64(patches, o + 8), buffer.readf64(patches, o + 16)
				nX[i], nY[i], nZ[i] = buffer.readf64(patches, o + 24), buffer.readf64(patches, o + 32), buffer.readf64(patches, o + 40)
				area[i] = buffer.readf64(patches, o + 48)
			end
		end
		const rowSum = sink.rowSum
		const bias2 = bias * 2
		const pi = math.pi
		for i = first, math.min(last, count - 1) do
			const ix, iy, iz = pX[i], pY[i], pZ[i]
			const inx, iny, inz = nX[i], nY[i], nZ[i]
			const ai = area[i]
			const sx0, sy0, sz0 = ix + inx * bias2, iy + iny * bias2, iz + inz * bias2
			for j = i + 1, count do
				const dx, dy, dz = pX[j] - ix, pY[j] - iy, pZ[j] - iz
				const r2 = dx * dx + dy * dy + dz * dz
				if r2 > 1e-10 then
					const inv = 1 / math.sqrt(r2)
					const ci = (inx * dx + iny * dy + inz * dz) * inv
					if ci > 1e-3 then
						const cj = -(nX[j] * dx + nY[j] * dy + nZ[j] * dz) * inv
						if cj > 1e-3 then
							const cc = ci * cj
							const aj = area[j]
							const fij = cc * aj / (pi * r2 + aj) -- the share of i's hemisphere that j fills
							const fji = cc * ai / (pi * r2 + ai)
							if fij + fji > 1e-6 then
								const tx, ty, tz = pX[j] + nX[j] * bias2 - sx0, pY[j] + nY[j] * bias2 - sy0, pZ[j] + nZ[j] * bias2 - sz0
								const dist = math.sqrt(tx * tx + ty * ty + tz * tz)
								if dist > 1e-6 and Bvh.intersect(bvh, wbuf, sx0, sy0, sz0, tx / dist, ty / dist, tz / dist, dist, true, false, true) == nil then
									if sink.pairs >= sink.cap then
										const bigger = buffer.create(sink.cap * 2 * 16)
										buffer.copy(bigger, 0, sink.coo, 0, sink.pairs * 16)
										sink.coo = bigger
										sink.cap *= 2
									end
									const rec = sink.pairs * 16
									buffer.writeu32(sink.coo, rec, i)
									buffer.writeu32(sink.coo, rec + 4, j)
									buffer.writef32(sink.coo, rec + 8, fij)
									buffer.writef32(sink.coo, rec + 12, fji)
									sink.pairs += 1
									rowSum[i] += fij
									rowSum[j] += fji
								end
							end
						end
					end
				end
			end
			if hook ~= nil and i % 4 == 0 then
				hook(i)
			end
		end
	end

	return { luxel = luxel, pass = pass, gather = gather, transfers = transfers }
end

return module
