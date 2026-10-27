--!strict
--[[
	scene/matrix.luau - the 4x4 matrix helpers of the scene renderer.
	Matrices are column-major flat arrays, index = col * 4 + row + 1 (same conventions as ui.luau).
]]

local CFrame = require("@applibs/cframe")

export type Matrix = { number }

local module = {}

function module.mul(a: Matrix, b: Matrix): Matrix
	local r = table.create(16, 0)
	for c = 0, 3 do
		for row = 0, 3 do
			local s = 0
			for k = 0, 3 do
				s += a[k * 4 + row + 1] * b[c * 4 + k + 1]
			end
			r[c * 4 + row + 1] = s
		end
	end
	return r
end

-- Right-handed, depth 0..1, Y flipped for Vulkan clip space. fovY in radians.
function module.perspective(fovY: number, aspect: number, near: number, far: number): Matrix
	local f = 1 / math.tan(fovY / 2)
	return {
		f / aspect,
		0,
		0,
		0,
		0,
		-f,
		0,
		0,
		0,
		0,
		far / (near - far),
		-1,
		0,
		0,
		(far * near) / (near - far),
		0,
	}
end

function module.fromCFrame(c: CFrame.CFrame): Matrix
	return { c.r00, c.r10, c.r20, 0, c.r01, c.r11, c.r21, 0, c.r02, c.r12, c.r22, 0, c.X, c.Y, c.Z, 1 }
end

function module.scale(s: vector): Matrix
	return { s.x, 0, 0, 0, 0, s.y, 0, 0, 0, 0, s.z, 0, 0, 0, 0, 1 }
end

function module.translate(x: number, y: number, z: number): Matrix
	return { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1 }
end

return module
