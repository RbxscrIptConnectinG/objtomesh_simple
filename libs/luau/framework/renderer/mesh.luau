--[[
	renderer/mesh.luau - convert a parser's indexed mesh into the renderer's model format

	Accepted input (what your parsers produce):
		{
			vertices = { { position = { x, y, z }, normal = { x, y, z }, uv = { u, v } }, ... },
			faces    = { { a = i, b = j, c = k }, ... },
		}
	(`position` / `normal` can be tables with x / y / z fields or vectors; `uv` has u / v fields.)

	const m = mesh.fromIndexed(parsed, { indexBase = 1, normals = "auto" })
	const model = renderer:createModel(m)        -- renderer:createModel(parsed) also works directly

	Options:
		indexBase  0 or 1. Default: auto-detect (any index 0 -> 0-based, otherwise 1-based).
		           If your indices never touch the first / last vertex the detection can't know - set it explicitly.
		normals    "auto"   (default) use vertex normals; vertices whose normal is missing / zero get a smooth normal
		           "smooth" ignore provided normals, compute area-weighted smooth normals
		           "flat"   ignore provided normals, one normal per face (faceted look)
		flipV      true = use v' = 1 - v (default false)
		flipWinding true = reverse every triangle's winding. Back-face culling (ModelView doubleSided = false) treats
		           counter-clockwise triangles as front faces; use this if your parser emits clockwise ones.

	Invalid faces (index out of range, non-numbers) are skipped; the count is returned as `skipped`.
	UVs: missing UVs become 0,0. If your parser's V origin is bottom-left (OBJ-style) and textures look upside down,
	pass flipV = true.
]]

const mesh = {}

export type Options = { indexBase: number?, normals: string?, flipV: boolean?, flipWinding: boolean? }

function mesh.fromIndexed(parsed: any, opts: Options?): any
	const o: Options = opts or {}
	const verts, faces = parsed.vertices, parsed.faces
	if type(verts) ~= "table" or type(faces) ~= "table" then
		error("mesh.fromIndexed: expected { vertices = {...}, faces = {...} }", 2)
	end
	const mode = o.normals or "auto"
	if mode ~= "auto" and mode ~= "smooth" and mode ~= "flat" then
		error("mesh.fromIndexed: normals must be 'auto', 'smooth' or 'flat'", 2)
	end

	-- detect index base
	local base: number? = o.indexBase
	if base == nil then
		base = 1
		for _, f in faces do
			if f.a == 0 or f.b == 0 or f.c == 0 then
				base = 0
				break
			end
		end
	end
	const shift = 1 - (base :: number)

	-- collect valid faces as vertex references (tables out of `verts`)
	const tris: { { any } } = {}
	local skipped = 0
	for _, f in faces do
		const a, b, c = f.a, f.b, f.c
		if type(a) == "number" and type(b) == "number" and type(c) == "number" then
			const va, vb, vc = verts[a + shift], verts[b + shift], verts[c + shift]
			if va and vb and vc then
				if o.flipWinding then
					table.insert(tris, { va, vc, vb })
				else
					table.insert(tris, { va, vb, vc })
				end
			else
				skipped += 1
			end
		else
			skipped += 1
		end
	end
	if #tris == 0 then
		error(
			"mesh.fromIndexed: no valid faces" .. (if skipped > 0 then ` ({skipped} skipped - wrong indexBase?)` else ""),
			2
		)
	end

	-- length = 2 * area of the triangle
	const function faceNormal(va: any, vb: any, vc: any): (number, number, number)
		const pa, pb, pc = va.position, vb.position, vc.position
		const e1x, e1y, e1z = pb.x - pa.x, pb.y - pa.y, pb.z - pa.z
		const e2x, e2y, e2z = pc.x - pa.x, pc.y - pa.y, pc.z - pa.z
		return e1y * e2z - e1z * e2y, e1z * e2x - e1x * e2z, e1x * e2y - e1y * e2x
	end

	-- area-weighted smooth normals, keyed by vertex table (only built when needed)
	const smooth: { [any]: { number } } = {}
	local smoothBuilt = false
	const function ensureSmooth()
		if smoothBuilt then
			return
		end
		smoothBuilt = true
		for _, t in tris do
			const fx, fy, fz = faceNormal(t[1], t[2], t[3])
			for i = 1, 3 do
				local acc = smooth[t[i]]
				if not acc then
					acc = { 0, 0, 0 }
					smooth[t[i]] = acc
				end
				acc[1] += fx
				acc[2] += fy
				acc[3] += fz
			end
		end
	end

	const function normalize(x: number, y: number, z: number): (number, number, number)
		const len = math.sqrt(x * x + y * y + z * z)
		if len < 1e-12 then
			return 0, 1, 0
		end
		return x / len, y / len, z / len
	end

	if mode == "smooth" then
		ensureSmooth()
	end

	const vertexCount = #tris * 3
	const buf = buffer.create(vertexCount * 32)
	local minX, minY, minZ = math.huge, math.huge, math.huge
	local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
	local off = 0

	for _, t in tris do
		local fnx, fny, fnz = 0, 1, 0
		if mode == "flat" then
			fnx, fny, fnz = normalize(faceNormal(t[1], t[2], t[3]))
		end
		for i = 1, 3 do
			const v = t[i]
			const p = v.position
			local nx, ny, nz = 0, 1, 0
			if mode == "flat" then
				nx, ny, nz = fnx, fny, fnz
			elseif mode == "smooth" then
				const s = smooth[v]
				nx, ny, nz = normalize(s[1], s[2], s[3])
			else -- auto
				const n = v.normal
				const px, py, pz = if n then n.x else nil, if n then n.y else nil, if n then n.z else nil
				if
					type(px) == "number"
					and type(py) == "number"
					and type(pz) == "number"
					and (px * px + py * py + pz * pz) > 1e-12
				then
					nx, ny, nz = normalize(px, py, pz)
				else
					ensureSmooth()
					const s = smooth[v]
					nx, ny, nz = normalize(s[1], s[2], s[3])
				end
			end

			buffer.writef32(buf, off, p.x)
			buffer.writef32(buf, off + 4, p.y)
			buffer.writef32(buf, off + 8, p.z)
			buffer.writef32(buf, off + 12, nx)
			buffer.writef32(buf, off + 16, ny)
			buffer.writef32(buf, off + 20, nz)
			const uv = v.uv
			const u = if uv and type(uv.u) == "number" then uv.u else 0
			const tv = if uv and type(uv.v) == "number" then uv.v else 0
			buffer.writef32(buf, off + 24, u)
			buffer.writef32(buf, off + 28, if o.flipV then 1 - tv else tv)
			off += 32

			minX, minY, minZ = math.min(minX, p.x), math.min(minY, p.y), math.min(minZ, p.z)
			maxX, maxY, maxZ = math.max(maxX, p.x), math.max(maxY, p.y), math.max(maxZ, p.z)
		end
	end

	const cx, cy, cz = (minX + maxX) / 2, (minY + maxY) / 2, (minZ + maxZ) / 2
	local r2 = 0
	for _, t in tris do
		for i = 1, 3 do
			const p = t[i].position
			const dx, dy, dz = p.x - cx, p.y - cy, p.z - cz
			r2 = math.max(r2, dx * dx + dy * dy + dz * dz)
		end
	end

	return {
		vertices = buf,
		vertexCount = vertexCount,
		center = { cx, cy, cz },
		radius = math.max(math.sqrt(r2), 1e-6),
		skipped = skipped,
	}
end

return mesh
