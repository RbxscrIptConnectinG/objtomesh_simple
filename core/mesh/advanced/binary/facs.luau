--!strict
-- mesh/binary/facs.luau - FACS data (the 5.00 trailing blob and the 6.00/7.00
-- FACS chunk): QuantizedMatrix plus the whole FileMeshFacsData layout.

local Spec = require("../spec")
local IO = require("./io")

local need, readU64, writeU64 = IO.need, IO.readU64, IO.writeU64
local splitCStrings, joinCStrings = IO.splitCStrings, IO.joinCStrings

-- QuantizedMatrix: u16 version, u32 rows, u32 cols, then
--   v1: f32 data[rows*cols]
--   v2: f32 min, f32 max, u16 data[rows*cols]
type QMatrixRead = { matrix: Spec.QuantizedMatrix, nextOffset: number }

local function readQMatrix(buf: buffer, o: number, limit: number): QMatrixRead
	need(limit, o, 10, "QuantizedMatrix header")
	local version = buffer.readu16(buf, o)
	local rows = buffer.readu32(buf, o + 2)
	local cols = buffer.readu32(buf, o + 6)
	o += 10
	local count = rows * cols
	local data: { number } = table.create(count)
	local min: number? = nil
	local max: number? = nil
	if version == 2 then
		need(limit, o, 8 + count * 2, "QuantizedMatrix v2 data")
		min = buffer.readf32(buf, o)
		max = buffer.readf32(buf, o + 4)
		o += 8
		for i = 1, count do
			data[i] = buffer.readu16(buf, o)
			o += 2
		end
	elseif version == 1 then
		need(limit, o, count * 4, "QuantizedMatrix v1 data")
		for i = 1, count do
			data[i] = buffer.readf32(buf, o)
			o += 4
		end
	else
		error(`Mesh.decompile: unknown QuantizedMatrix version {version}`)
	end
	return {
		matrix = { version = version, rows = rows, cols = cols, min = min, max = max, data = data },
		nextOffset = o,
	}
end

local function qMatrixSize(m: Spec.QuantizedMatrix): number
	if m.version == 2 then
		return 10 + 8 + #m.data * 2
	end
	return 10 + #m.data * 4
end

local function writeQMatrix(out: buffer, o: number, m: Spec.QuantizedMatrix): number
	if #m.data ~= m.rows * m.cols then
		error(`Mesh.build: QuantizedMatrix has {#m.data} entries, expected rows*cols = {m.rows * m.cols}`)
	end
	buffer.writeu16(out, o, m.version)
	buffer.writeu32(out, o + 2, m.rows)
	buffer.writeu32(out, o + 6, m.cols)
	o += 10
	if m.version == 2 then
		buffer.writef32(out, o, m.min or 0)
		buffer.writef32(out, o + 4, m.max or 0)
		o += 8
		for _, q in m.data do
			buffer.writeu16(out, o, q)
			o += 2
		end
	elseif m.version == 1 then
		for _, f in m.data do
			buffer.writef32(out, o, f)
			o += 4
		end
	else
		error(`Mesh.build: unknown QuantizedMatrix version {m.version}`)
	end
	return o
end

-- FileMeshFacsData: u32 boneNamesSize, u32 controlNamesSize, u64
-- quantizedTransformsSize, u32 twoPoseSize, u32 threePoseSize, then
-- boneNames, controlNames (NUL-terminated strings), six QuantizedMatrix
-- (px, py, pz, rx, ry, rz), twoPose (2 x u16 each), threePose (3 x u16 each).
local function decodeFacs(buf: buffer, start: number, size: number): Spec.FacsData
	if size < 24 then
		error("Mesh.decompile: FACS data is smaller than its 24-byte header")
	end
	local limit = start + size
	local boneNamesSize = buffer.readu32(buf, start)
	local controlNamesSize = buffer.readu32(buf, start + 4)
	local quantSize = readU64(buf, start + 8)
	local twoSize = buffer.readu32(buf, start + 16)
	local threeSize = buffer.readu32(buf, start + 20)
	if 24 + boneNamesSize + controlNamesSize + quantSize + twoSize + threeSize ~= size then
		error("Mesh.decompile: FACS section sizes don't add up to the FACS data size")
	end

	local o = start + 24
	local faceBoneNames = splitCStrings(buf, o, boneNamesSize)
	o += boneNamesSize
	local faceControlNames = splitCStrings(buf, o, controlNamesSize)
	o += controlNamesSize

	local mats: { Spec.QuantizedMatrix } = table.create(6)
	for i = 1, 6 do
		local read = readQMatrix(buf, o, limit)
		mats[i] = read.matrix
		o = read.nextOffset
	end

	local two: { { number } } = {}
	for i = 0, twoSize // 4 - 1 do
		table.insert(two, { buffer.readu16(buf, o + i * 4), buffer.readu16(buf, o + i * 4 + 2) })
	end
	o += twoSize
	local three: { { number } } = {}
	for i = 0, threeSize // 6 - 1 do
		table.insert(three, {
			buffer.readu16(buf, o + i * 6), buffer.readu16(buf, o + i * 6 + 2), buffer.readu16(buf, o + i * 6 + 4),
		})
	end

	return {
		faceBoneNames = faceBoneNames,
		faceControlNames = faceControlNames,
		quantizedTransforms = { px = mats[1], py = mats[2], pz = mats[3], rx = mats[4], ry = mats[5], rz = mats[6] },
		twoPoseCorrectives = two,
		threePoseCorrectives = three,
	}
end

local function encodeFacs(f: Spec.FacsData): buffer
	local boneNames = joinCStrings(f.faceBoneNames)
	local controlNames = joinCStrings(f.faceControlNames)
	local qt = f.quantizedTransforms
	local mats = { qt.px, qt.py, qt.pz, qt.rx, qt.ry, qt.rz }
	local quantSize = 0
	for _, mat in mats do
		quantSize += qMatrixSize(mat)
	end
	local two, three = f.twoPoseCorrectives, f.threePoseCorrectives
	local twoSize, threeSize = #two * 4, #three * 6

	local out = buffer.create(24 + #boneNames + #controlNames + quantSize + twoSize + threeSize)
	buffer.writeu32(out, 0, #boneNames)
	buffer.writeu32(out, 4, #controlNames)
	writeU64(out, 8, quantSize)
	buffer.writeu32(out, 16, twoSize)
	buffer.writeu32(out, 20, threeSize)

	local o = 24
	buffer.writestring(out, o, boneNames)
	o += #boneNames
	buffer.writestring(out, o, controlNames)
	o += #controlNames
	for _, mat in mats do
		o = writeQMatrix(out, o, mat)
	end
	for _, e in two do
		buffer.writeu16(out, o, e[1] or 0)
		buffer.writeu16(out, o + 2, e[2] or 0)
		o += 4
	end
	for _, e in three do
		buffer.writeu16(out, o, e[1] or 0)
		buffer.writeu16(out, o + 2, e[2] or 0)
		buffer.writeu16(out, o + 4, e[3] or 0)
		o += 6
	end
	return out
end

return {
	decode = decodeFacs,
	encode = encodeFacs,
}
