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

	LODS, BONES and SKINNING (what a decompiled Roblox FileMesh carries; every field is optional):
		lodOffsets   { first face of every LOD range, 0-based }: the ranges run from one offset to the next, the last one to the end of `faces`. Empty ranges are dropped, so
		             { 0, 0 } and { 0, #faces } are one LOD. The faces of all LODs are stored together, LOD 0 (the best) first. Result: `lods` = { { first, count } ... } in vertices.
		bones        { { name, parentIndex (0-based, 65535 or nil = no parent), position = { x, y, z }, rotation = { r00 ... r22 } }, ... } in model space (bind pose)
		skinning     { { subsetIndices = { 4 }, boneWeights = { 4 } } per vertex } (weights 0..255, any scale works), subsets  { { vertsBegin, vertsLength, boneIndices = { bone numbers } } }:
		             a vertex's subsetIndices pick entries of the boneIndices of the subset the vertex lies in. Without subsets the subsetIndices are bone numbers.
	Some dumps list every triangle corner as a vertex of its own (the vertex list is three times the face count) while `skinning` still has one entry per ORIGINAL vertex.
	When the sizes differ, equal vertices (same position, normal and uv) are merged in order of first appearance and matched with the skinning in that order: right when the dump
	kept the original order, otherwise the weights end up on the wrong vertices (a warning says so).
	Result extras: lods = { { first, count } }, skin = buffer (8 bytes per vertex: 4 bone numbers, 4 weights; nil without skinning), bones = { { name, parent (1-based or nil), position, rotation } }.
]]

const mesh = {}

export type Options = { indexBase: number?, normals: string?, flipV: boolean?, flipWinding: boolean? }

-- the same vertex key for equal vertices of a de-indexed dump
const function vertexKey(v: any): string
	const p, n, uv = v.position, v.normal, v.uv
	return string.format(
		"%.5f,%.5f,%.5f,%.4f,%.4f,%.4f,%.5f,%.5f",
		p.x, p.y, p.z, if n then n.x else 0, if n then n.y else 0, if n then n.z else 0, if uv then uv.u or 0 else 0, if uv then uv.v or 0 else 0
	)
end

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
	-- (each triangle: its three vertices, then the numbers of them in `verts`)
	const tris: { { any } } = {}
	local skipped = 0
	const validBefore: { number } = {} -- validBefore[i] = triangles kept from the faces before face i (1-based): face boundaries -> triangle boundaries (LODs)
	for i, f in faces do
		validBefore[i] = #tris
		const a, b, c = f.a, f.b, f.c
		if type(a) == "number" and type(b) == "number" and type(c) == "number" then
			const va, vb, vc = verts[a + shift], verts[b + shift], verts[c + shift]
			if va and vb and vc then
				if o.flipWinding then
					table.insert(tris, { va, vc, vb, c + shift, b + shift, a + shift })
				else
					table.insert(tris, { va, vb, vc, a + shift, b + shift, c + shift })
				end
			else
				skipped += 1
			end
		else
			skipped += 1
		end
	end
	validBefore[#faces + 1] = #tris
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

	-- LOD ranges: the offsets are the first faces of the ranges (0-based); the last range ends at the end of the faces
	const lods: { { first: number, count: number } } = {}
	const offsets = parsed.lodOffsets
	if type(offsets) == "table" and #offsets > 0 then
		const bounds: { number } = {}
		for _, v in offsets do
			if type(v) == "number" then
				table.insert(bounds, math.clamp(math.floor(v), 0, #faces))
			end
		end
		if #bounds > 0 and bounds[#bounds] < #faces then
			table.insert(bounds, #faces)
		end
		for i = 1, #bounds - 1 do
			const t0, t1 = validBefore[bounds[i] + 1] or 0, validBefore[bounds[i + 1] + 1] or #tris
			if t1 > t0 then
				table.insert(lods, { first = t0 * 3, count = (t1 - t0) * 3 })
			end
		end
	end
	if #lods == 0 then
		lods[1] = { first = 0, count = vertexCount }
	end

	-- bones + skin weights per triangle corner
	local bones: { any }? = nil
	local skin: buffer? = nil
	const boneList, skinning = parsed.bones, parsed.skinning
	if type(boneList) == "table" and #boneList > 0 then
		const n = #boneList
		const list: { any } = {}
		for i, b in boneList do
			const parent = b.parentIndex
			table.insert(list, {
				name = b.name or `bone{i}`,
				parent = if type(parent) == "number" and parent >= 0 and parent < n then parent + 1 else nil,
				position = b.position, rotation = b.rotation,
			})
		end
		bones = list

		if type(skinning) == "table" and #skinning > 0 then
			-- vertex number (1-based in `verts`) -> number of its skinning entry (0-based)
			local remap: { [number]: number }? = nil
			local usable = true
			if #skinning ~= #verts then
				const unique: { [string]: number } = {}
				local count = 0
				const map: { [number]: number } = {}
				for i, v in verts do
					const key = vertexKey(v)
					local id = unique[key]
					if id == nil then
						id = count
						unique[key] = id
						count += 1
					end
					map[i] = id
				end
				if count == #skinning then
					remap = map
					warn(`mesh: the mesh has {#verts} vertices but {#skinning} skinning entries; matched in order of first appearance of the merged vertices - if the weights look wrong the dump lost the original vertex order (have the parser keep the vertices as stored in the file)`)
				else
					usable = false
					warn(`mesh: the mesh has {#verts} vertices ({count} different ones) but {#skinning} skinning entries; the skinning is ignored`)
				end
			end
			if usable then
				-- the subset a skinning entry lies in
				const subsetOf: { [number]: any } = {}
				if type(parsed.subsets) == "table" then
					for _, sub in parsed.subsets do
						const first, length = sub.vertsBegin or 0, sub.vertsLength or 0
						for v = first, first + length - 1 do
							subsetOf[v] = sub
						end
					end
				end
				const packed: { [number]: { number } } = {}
				const function pack(vertex: number): { number }
					const cached = packed[vertex]
					if cached ~= nil then
						return cached
					end
					const id = if remap ~= nil then remap[vertex] else vertex - 1
					const entry = if id ~= nil then skinning[id + 1] else nil
					const out = { 0, 0, 0, 0, 0, 0, 0, 0 }
					if entry ~= nil then
						const sub = subsetOf[id]
						for k = 1, 4 do
							const weight = entry.boneWeights[k]
							const slot = entry.subsetIndices[k]
							local bone: number? = slot
							if sub ~= nil and type(sub.boneIndices) == "table" and slot ~= nil then
								bone = sub.boneIndices[slot + 1]
							end
							if type(weight) == "number" and weight > 0 and type(bone) == "number" and bone >= 0 and bone < n then
								out[k] = bone
								out[4 + k] = math.min(math.floor(weight), 255)
							end
						end
					end
					packed[vertex] = out
					return out
				end
				const skinBuf = buffer.create(vertexCount * 8)
				local at = 0
				for _, t in tris do
					for i = 4, 6 do
						const p = pack(t[i])
						for k = 1, 8 do
							buffer.writeu8(skinBuf, at + k - 1, p[k])
						end
						at += 8
					end
				end
				skin = skinBuf
			end
		end
	end

	return {
		vertices = buf,
		vertexCount = vertexCount,
		center = { cx, cy, cz },
		radius = math.max(math.sqrt(r2), 1e-6),
		skipped = skipped,
		lods = lods,
		skin = skin,
		bones = bones,
	}
end

return mesh
