--!strict
--[[
	fmod/util.luau - native scratch memory and small FFI helpers shared by the fmod modules.

	Scratch layout (one block, FMOD is used from one thread):
		0..63    output values (handles, ints, floats), one slot per 8 bytes
		64..111  four FMOD_VECTORs (12 bytes each): position, velocity, forward, up
		128..255 a string buffer (names)
]]

const ffi = zune.ffi

const util = {}

util.OUT = 0
util.OUT2 = 8
util.OUT3 = 16
util.OUT4 = 24
util.POS = 64
util.VEL = 76
util.FWD = 88
util.UP = 100
util.STR = 128
util.STR_LEN = 128

local block: any = nil

-- The shared scratch block (allocated on first use, 8-byte aligned).
function util.scratch(): any
	if block == nil then
		block = ffi.alloc(256, 8)
		for i = 0, 255 do
			block:writeu8(i, 0)
		end
	end
	return block
end

function util.isNull(p: any): boolean
	return p == nil or p == ffi.null
end

-- Lua string -> NUL-terminated native string. The caller frees it with ffi.free().
function util.cstr(s: string): any
	return ffi.dupe(buffer.fromstring(s .. "\0"))
end

function util.writeVector(p: any, offset: number, v: vector)
	p:writef32(offset, v.x)
	p:writef32(offset + 4, v.y)
	p:writef32(offset + 8, v.z)
end

function util.readVector(p: any, offset: number): vector
	return vector.create(p:readf32(offset), p:readf32(offset + 4), p:readf32(offset + 8))
end

return util
