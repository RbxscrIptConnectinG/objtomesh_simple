local sift = require("@pkgs/Sift")
local meshTypes = require("./types")
local utils = {}
utils.VERTEX_SIZE = 40 -- position(12)+normal(12)+uv(8)+tangent(4)+rgba(4)
utils.FACE_SIZE = 12 -- 3 x uint32
function utils.readVertex(data: buffer, offset: number): meshTypes.Vertex
	return {
		position = {
			x = buffer.readf32(data, offset),
			y = buffer.readf32(data, offset + 4),
			z = buffer.readf32(data, offset + 8),
		},
		normal = {
			x = buffer.readf32(data, offset + 12),
			y = buffer.readf32(data, offset + 16),
			z = buffer.readf32(data, offset + 20),
		},
		uv = {
			u = buffer.readf32(data, offset + 24),
			v = 1 - buffer.readf32(data, offset + 28),
			w = 0,
		},
	}
end

function utils.writeVertex(out: buffer, offset: number, v: meshTypes.Vertex)
	buffer.writef32(out, offset, v.position.x)
	buffer.writef32(out, offset + 4, v.position.y)
	buffer.writef32(out, offset + 8, v.position.z)
	buffer.writef32(out, offset + 12, v.normal.x)
	buffer.writef32(out, offset + 16, v.normal.y)
	buffer.writef32(out, offset + 20, v.normal.z)
	buffer.writef32(out, offset + 24, v.uv.u)
	buffer.writef32(out, offset + 28, 1 - v.uv.v)
	local t = v.tangent
	buffer.writei8(out, offset + 32, if t then t.x else 127)
	buffer.writei8(out, offset + 33, if t then t.y else 0)
	buffer.writei8(out, offset + 34, if t then t.z else 0)
	buffer.writei8(out, offset + 35, if t then t.s else 127)
	local c = v.color
	buffer.writeu8(out, offset + 36, if c then c.r else 255)
	buffer.writeu8(out, offset + 37, if c then c.g else 255)
	buffer.writeu8(out, offset + 38, if c then c.b else 255)
	buffer.writeu8(out, offset + 39, if c then c.a else 255)
end
function utils.readFace(data: buffer, offset: number): meshTypes.Face
	return {
		a = buffer.readu32(data, offset) + 1, -- 0-based on disk -> 1-based here
		b = buffer.readu32(data, offset + 4) + 1,
		c = buffer.readu32(data, offset + 8) + 1,
	}
end

function utils.writeFace(out: buffer, offset: number, f: meshTypes.Face)
	buffer.writeu32(out, offset, f.a - 1) -- 1-based here -> 0-based on disk
	buffer.writeu32(out, offset + 4, f.b - 1)
	buffer.writeu32(out, offset + 8, f.c - 1)
end

function utils.resolveLodOffsets(mesh: meshTypes.MeshData): { number }
	local numFaces = #mesh.faces
	local provided = mesh.lodOffsets
	if not provided then
		return { 0, numFaces }
	end
	if provided[1] ~= 0 or provided[#provided] ~= numFaces then
		error(
			`meshUtils.resolveLodOffsets: lodOffsets must start at 0 and end at #faces ({numFaces}) - got \{{provided[1]}, ..., {provided[#provided]}\}`
		)
	end
	for i = 2, #provided do
		if provided[i] < provided[i - 1] then
			error("meshUtils.resolveLodOffsets: lodOffsets must be non-decreasing")
		end
	end
	return provided
end

function utils.fmt(n: number): string
	return string.format("%.6g", n)
end

function utils.parseIndex(token: string, count: number): number?
	if token == "" then
		return nil
	end
	local n = tonumber(token)
	if not n then
		return nil
	end
	if n < 0 then
		return count + n + 1 -- OBJ relative indices count back from the current total
	end
	return n
end

return utils
