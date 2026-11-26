--!strict
-- importers/mat4.luau - 4x4 matrices as plain 16-number arrays, column-major
-- (the glTF layout): element [row r, column c] (both 0-based) is m[c * 4 + r + 1],
-- so the translation sits in m[13], m[14], m[15] and a point transforms as
-- M * (x, y, z, 1). FBX stores its matrices in the same flat order.

export type Mat4 = { number }

local Mat4 = {}

function Mat4.identity(): Mat4
	return { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }
end

function Mat4.translation(x: number, y: number, z: number): Mat4
	return { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1 }
end

function Mat4.scaling(x: number, y: number, z: number): Mat4
	return { x, 0, 0, 0, 0, y, 0, 0, 0, 0, z, 0, 0, 0, 0, 1 }
end

-- a * b (b is applied first).
function Mat4.multiply(a: Mat4, b: Mat4): Mat4
	local out: Mat4 = table.create(16, 0)
	for c = 0, 3 do
		local b1, b2, b3, b4 = b[c * 4 + 1], b[c * 4 + 2], b[c * 4 + 3], b[c * 4 + 4]
		for r = 1, 4 do
			out[c * 4 + r] = a[r] * b1 + a[4 + r] * b2 + a[8 + r] * b3 + a[12 + r] * b4
		end
	end
	return out
end

-- General inverse (Gauss-Jordan with partial pivoting); nil if singular.
function Mat4.invert(m: Mat4): Mat4?
	-- work on rows of [m | I] so the elimination reads naturally
	local rows: { { number } } = {}
	for r = 0, 3 do
		rows[r + 1] = {
			m[r + 1], m[4 + r + 1], m[8 + r + 1], m[12 + r + 1],
			if r == 0 then 1 else 0, if r == 1 then 1 else 0, if r == 2 then 1 else 0, if r == 3 then 1 else 0,
		}
	end

	for col = 1, 4 do
		local pivot = col
		local best = math.abs(rows[col][col])
		for r = col + 1, 4 do
			local v = math.abs(rows[r][col])
			if v > best then
				best = v
				pivot = r
			end
		end
		if best < 1e-30 then
			return nil
		end
		if pivot ~= col then
			rows[pivot], rows[col] = rows[col], rows[pivot]
		end

		local prow = rows[col]
		local inv = 1 / prow[col]
		for k = 1, 8 do
			prow[k] *= inv
		end
		for r = 1, 4 do
			if r ~= col then
				local row = rows[r]
				local f = row[col]
				if f ~= 0 then
					for k = 1, 8 do
						row[k] -= f * prow[k]
					end
				end
			end
		end
	end

	local out: Mat4 = table.create(16, 0)
	for r = 0, 3 do
		for c = 0, 3 do
			out[c * 4 + r + 1] = rows[r + 1][4 + c + 1]
		end
	end
	return out
end

-- Determinant of the upper-left 3x3 (negative = the matrix mirrors space).
function Mat4.det3(m: Mat4): number
	return m[1] * (m[6] * m[11] - m[10] * m[7]) - m[5] * (m[2] * m[11] - m[10] * m[3]) + m[9] * (m[2] * m[7] - m[6] * m[3])
end

-- Translation * Rotation * Scale, as glTF defines node TRS.
-- t = {x, y, z}, q = {x, y, z, w} (unit quaternion), s = {x, y, z}; all optional.
function Mat4.compose(t: { number }?, q: { number }?, s: { number }?): Mat4
	local sx, sy, sz = 1, 1, 1
	if s then
		sx, sy, sz = s[1] or 1, s[2] or 1, s[3] or 1
	end

	local r00, r01, r02, r10, r11, r12, r20, r21, r22 = 1, 0, 0, 0, 1, 0, 0, 0, 1
	if q then
		local x, y, z, w = q[1] or 0, q[2] or 0, q[3] or 0, q[4] or 1
		local len = math.sqrt(x * x + y * y + z * z + w * w)
		if len > 0 then
			x, y, z, w = x / len, y / len, z / len, w / len
		else
			x, y, z, w = 0, 0, 0, 1
		end
		r00, r01, r02 = 1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)
		r10, r11, r12 = 2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)
		r20, r21, r22 = 2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)
	end

	local tx, ty, tz = 0, 0, 0
	if t then
		tx, ty, tz = t[1] or 0, t[2] or 0, t[3] or 0
	end

	return {
		r00 * sx, r10 * sx, r20 * sx, 0,
		r01 * sy, r11 * sy, r21 * sy, 0,
		r02 * sz, r12 * sz, r22 * sz, 0,
		tx, ty, tz, 1,
	}
end

local function axisRotation(axis: number, degrees: number): Mat4
	local a = math.rad(degrees)
	local c, s = math.cos(a), math.sin(a)
	if axis == 1 then
		return { 1, 0, 0, 0, 0, c, s, 0, 0, -s, c, 0, 0, 0, 0, 1 }
	elseif axis == 2 then
		return { c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, 0, 0, 0, 1 }
	end
	return { c, s, 0, 0, -s, c, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }
end

-- FBX "RotationOrder" values 0-5 -> the axes (1 = X, 2 = Y, 3 = Z) in the order they are applied.
local EULER_ORDERS: { { number } } = {
	[0] = { 1, 2, 3 }, -- XYZ
	[1] = { 1, 3, 2 }, -- XZY
	[2] = { 2, 3, 1 }, -- YZX
	[3] = { 2, 1, 3 }, -- YXZ
	[4] = { 3, 1, 2 }, -- ZXY
	[5] = { 3, 2, 1 }, -- ZYX
}

-- Rotation from Euler angles in degrees. order is FBX's RotationOrder enum
-- (0 = XYZ means X is applied first, i.e. the matrix is Rz * Ry * Rx).
-- Spheric order (6) is treated as XYZ.
function Mat4.fromEuler(rx: number, ry: number, rz: number, order: number?): Mat4
	local axes = EULER_ORDERS[order or 0] or EULER_ORDERS[0]
	local angles = { rx, ry, rz }
	local m = Mat4.identity()
	for _, axis in axes do
		m = Mat4.multiply(axisRotation(axis, angles[axis]), m)
	end
	return m
end

-- Only the rotation/scale part of the matrix (translation zeroed).
function Mat4.linearPart(m: Mat4): Mat4
	return { m[1], m[2], m[3], 0, m[5], m[6], m[7], 0, m[9], m[10], m[11], 0, 0, 0, 0, 1 }
end

function Mat4.transpose(m: Mat4): Mat4
	return {
		m[1], m[5], m[9], m[13],
		m[2], m[6], m[10], m[14],
		m[3], m[7], m[11], m[15],
		m[4], m[8], m[12], m[16],
	}
end

-- Matrix from 16 numbers in file order, or the identity if the array is short.
function Mat4.fromArray(values: { number }, start: number?): Mat4
	local base = (start or 1) - 1
	if #values < base + 16 then
		return Mat4.identity()
	end
	local out: Mat4 = table.create(16, 0)
	for i = 1, 16 do
		out[i] = values[base + i]
	end
	return out
end

return Mat4
