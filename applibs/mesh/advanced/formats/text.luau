--!strict
-- mesh/formats/text.luau - Version 1.00 / 1.01 (ASCII).

local Types = require("@applibs/mesh/types")
local Model = require("../model")

type Model = Model.Model

-- ASCII. After the version line: a num_faces line, then one line of
-- concatenated bracketed [x,y,z] triples, 9 per face (position, normal, uv
-- for each of the face's 3 corners). Faces share no vertices. 1.00 stores
-- positions at 2x scale (a bug 1.01 fixed), so they're halved on read and
-- doubled on write.

local TEXT_WRITE_SCALE: { [string]: number } = { ["1.00"] = 2.0, ["1.01"] = 1.0 }

local function formatNumber(n: number): string
	return string.format("%.6g", n)
end

local function decodeText(m: Model, str: string, headerOffset: number)
	local version = m.version
	local scale = 1 / TEXT_WRITE_SCALE[version]

	local nl = string.find(str, "\n", headerOffset + 1, true)
	if not nl then
		error(`Mesh.decompile: {version} - couldn't find the num_faces line's newline`)
	end
	local numFacesLine = string.sub(str, headerOffset + 1, nl - 1)
	local numFaces = tonumber(numFacesLine)
	if not numFaces then
		error(`Mesh.decompile: {version} - expected a number on the num_faces line, got '{numFacesLine}'`)
	end

	local dataLineStart = nl + 1
	local dataLineEnd = string.find(str, "\n", dataLineStart, true)
	local dataLine = if dataLineEnd
		then string.sub(str, dataLineStart, dataLineEnd - 1)
		else string.sub(str, dataLineStart)

	-- Every 9 consecutive [x,y,z] groups form one face.
	local groups: { { number } } = {}
	for inner in string.gmatch(dataLine, "%[([^%]]+)%]") do
		local x, y, z = string.match(inner, "^([^,]+),([^,]+),([^,]+)$")
		table.insert(groups, { tonumber(x) or 0, tonumber(y) or 0, tonumber(z) or 0 })
	end

	local expectedGroups = numFaces * 9
	if #groups ~= expectedGroups then
		error(
			`Mesh.decompile: {version} - expected {expectedGroups} [x,y,z] groups for {numFaces} faces, found {#groups}`
		)
	end

	local vertices: { Types.Vertex } = table.create(numFaces * 3)
	local faces: { Types.Face } = table.create(numFaces)
	for f = 1, numFaces do
		local base = (f - 1) * 9
		for c = 0, 2 do
			local pos = groups[base + c * 3 + 1]
			local nrm = groups[base + c * 3 + 2]
			local uv = groups[base + c * 3 + 3]
			table.insert(vertices, {
				position = {
					x = pos[1] * scale,
					y = pos[2] * scale,
					z = pos[3] * scale,
				},
				normal = {
					x = nrm[1],
					y = nrm[2],
					z = nrm[3],
				},
				uv = {
					u = uv[1],
					v = 1 - uv[2],
					w = 0,
				},
			})
		end
		local base3 = (f - 1) * 3
		faces[f] = { a = base3 + 1, b = base3 + 2, c = base3 + 3 }
	end

	m.vertices = vertices
	m.faces = faces
end

-- Faces are expanded corner by corner, so shared/deduplicated vertices (from
-- any other version) encode correctly. No LODs (1.xx predates them).
local function encodeText(m: Model): string
	local scale = TEXT_WRITE_SCALE[m.version]
	local parts: { string } = { `version {m.version}\n`, tostring(#m.faces), "\n" }

	for _, f in m.faces do
		for _, vi in { f.a, f.b, f.c } do
			local v = m.vertices[vi]
			table.insert(
				parts,
				`[{formatNumber(v.position.x * scale)},{formatNumber(v.position.y * scale)},{formatNumber(
					v.position.z * scale
				)}]`
					.. `[{formatNumber(v.normal.x)},{formatNumber(v.normal.y)},{formatNumber(v.normal.z)}]`
					.. `[{formatNumber(v.uv.u)},{formatNumber(1 - v.uv.v)},0]`
			)
		end
	end

	return table.concat(parts)
end

return {
	decode = decodeText,
	encode = encodeText,
}
