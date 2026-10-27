--!strict
-- rbxm/props/cframe.luau - CFrame and OptionalCFrame.
--
-- A CFrame array is: per value one ID byte (0 = nine raw f32 rotation
-- entries follow; otherwise the rotation is one of 24 axis-aligned
-- orientations), then the positions as three interleaved float arrays.
-- OptionalCFrame = the CFrame type ID, a CFrame array, the Bool type ID, a
-- bool per value (missing values are written as identity CFrames).

local Types = require("../types")
local Reader = require("../binary/reader")
local Writer = require("../binary/writer")
local Interleave = require("../binary/interleave")
local Codec = require("./codec")

local mismatch = Codec.mismatch

type Value = Types.Value
type Pose = Types.Pose
type ReadContext = Codec.ReadContext
type WriteContext = Codec.WriteContext

local CFRAME_TYPE_ID = 0x10
local BOOL_TYPE_ID = 0x02

-- Orientation ID -> row-major rotation. Derived from the spec's table of
-- Euler angles (degrees, applied Y -> X -> Z).
local ROTATIONS: { [number]: { number } } = {
	[0x02] = { 1, 0, 0, 0, 1, 0, 0, 0, 1 }, -- (0, 0, 0)
	[0x03] = { 1, 0, 0, 0, 0, -1, 0, 1, 0 }, -- (90, 0, 0)
	[0x05] = { 1, 0, 0, 0, -1, 0, 0, 0, -1 }, -- (0, 180, 180)
	[0x06] = { 1, 0, 0, 0, 0, 1, 0, -1, 0 }, -- (-90, 0, 0)
	[0x07] = { 0, 1, 0, 1, 0, 0, 0, 0, -1 }, -- (0, 180, 90)
	[0x09] = { 0, 0, 1, 1, 0, 0, 0, 1, 0 }, -- (0, 90, 90)
	[0x0a] = { 0, -1, 0, 1, 0, 0, 0, 0, 1 }, -- (0, 0, 90)
	[0x0c] = { 0, 0, -1, 1, 0, 0, 0, -1, 0 }, -- (0, -90, 90)
	[0x0d] = { 0, 1, 0, 0, 0, 1, 1, 0, 0 }, -- (-90, -90, 0)
	[0x0e] = { 0, 0, -1, 0, 1, 0, 1, 0, 0 }, -- (0, -90, 0)
	[0x10] = { 0, -1, 0, 0, 0, -1, 1, 0, 0 }, -- (90, -90, 0)
	[0x11] = { 0, 0, 1, 0, -1, 0, 1, 0, 0 }, -- (0, 90, 180)
	[0x14] = { -1, 0, 0, 0, 1, 0, 0, 0, -1 }, -- (0, 180, 0)
	[0x15] = { -1, 0, 0, 0, 0, 1, 0, 1, 0 }, -- (-90, -180, 0)
	[0x17] = { -1, 0, 0, 0, -1, 0, 0, 0, 1 }, -- (0, 0, 180)
	[0x18] = { -1, 0, 0, 0, 0, -1, 0, -1, 0 }, -- (90, 180, 0)
	[0x19] = { 0, 1, 0, -1, 0, 0, 0, 0, 1 }, -- (0, 0, -90)
	[0x1b] = { 0, 0, -1, -1, 0, 0, 0, 1, 0 }, -- (0, -90, -90)
	[0x1c] = { 0, -1, 0, -1, 0, 0, 0, 0, -1 }, -- (0, -180, -90)
	[0x1e] = { 0, 0, 1, -1, 0, 0, 0, -1, 0 }, -- (0, 90, -90)
	[0x1f] = { 0, 1, 0, 0, 0, -1, -1, 0, 0 }, -- (90, 90, 0)
	[0x20] = { 0, 0, 1, 0, 1, 0, -1, 0, 0 }, -- (0, 90, 0)
	[0x22] = { 0, -1, 0, 0, 0, 1, -1, 0, 0 }, -- (-90, 90, 0)
	[0x23] = { 0, 0, -1, 0, -1, 0, -1, 0, 0 }, -- (0, -90, 180)
}

-- "r00,r01,...,r22" -> orientation ID, for encoding.
local ID_BY_KEY: { [string]: number } = {}
for id, rot in ROTATIONS do
	ID_BY_KEY[table.concat(rot, ",")] = id
end

-- Orientation ID of a rotation matrix, or nil when it isn't one of the 24
-- axis-aligned ones (then the full matrix is written).
local function orientationId(rotation: { number }): number?
	local snapped: { number } = table.create(9)
	for i = 1, 9 do
		local v = rotation[i] or 0
		local rounded = math.round(v)
		if math.abs(v - rounded) > 1e-4 then
			return nil
		end
		snapped[i] = rounded + 0 -- + 0 turns -0 into 0, so the key matches
	end
	return ID_BY_KEY[table.concat(snapped, ",")]
end

local IDENTITY: Pose = { position = { x = 0, y = 0, z = 0 }, rotation = { 1, 0, 0, 0, 1, 0, 0, 0, 1 } }

local function readPoses(r: Reader.Reader, count: number): { Pose }
	local rotations: { { number } } = table.create(count)
	for i = 1, count do
		local id = Reader.u8(r)
		if id == 0 then
			local rot: { number } = table.create(9)
			for k = 1, 9 do
				rot[k] = Reader.f32(r)
			end
			rotations[i] = rot
		else
			local known = ROTATIONS[id]
			if known == nil then
				error(`rbxm: unknown CFrame orientation ID 0x{string.format("%02x", id)}`)
			end
			rotations[i] = table.clone(known)
		end
	end

	local xs = Interleave.readFloats(r, count)
	local ys = Interleave.readFloats(r, count)
	local zs = Interleave.readFloats(r, count)
	local poses: { Pose } = table.create(count)
	for i = 1, count do
		poses[i] = { position = { x = xs[i], y = ys[i], z = zs[i] }, rotation = rotations[i] }
	end
	return poses
end

local function writePoses(w: Writer.Writer, poses: { Pose })
	local n = #poses
	local xs: { number } = table.create(n)
	local ys: { number } = table.create(n)
	local zs: { number } = table.create(n)
	for i, pose in poses do
		local id = orientationId(pose.rotation)
		if id then
			Writer.u8(w, id)
		else
			Writer.u8(w, 0)
			for k = 1, 9 do
				Writer.f32(w, pose.rotation[k] or 0)
			end
		end
		xs[i], ys[i], zs[i] = pose.position.x, pose.position.y, pose.position.z
	end
	Interleave.writeFloats(w, xs)
	Interleave.writeFloats(w, ys)
	Interleave.writeFloats(w, zs)
end

local CFrame: Codec.Codec = {
	id = CFRAME_TYPE_ID,
	name = "CFrame",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local poses = readPoses(r, count)
		local out: { Value } = table.create(count)
		for i, pose in poses do
			out[i] = { type = "CFrame", position = pose.position, rotation = pose.rotation }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local poses: { Pose } = table.create(#values)
		for i, v in values do
			if v.type ~= "CFrame" then
				error(mismatch("CFrame", v))
			end
			poses[i] = { position = v.position, rotation = v.rotation }
		end
		writePoses(w, poses)
	end,
}

local OptionalCFrame: Codec.Codec = {
	id = 0x1e,
	name = "OptionalCFrame",
	read = function(r: Reader.Reader, count: number, _: ReadContext): { Value }
		local cframeId = Reader.u8(r)
		if cframeId ~= CFRAME_TYPE_ID then
			error(`rbxm: OptionalCFrame expected an inner CFrame type ID (0x10), found 0x{string.format("%02x", cframeId)}`)
		end
		local poses = readPoses(r, count)
		local boolId = Reader.u8(r)
		if boolId ~= BOOL_TYPE_ID then
			error(`rbxm: OptionalCFrame expected an inner Bool type ID (0x02), found 0x{string.format("%02x", boolId)}`)
		end
		local out: { Value } = table.create(count)
		for i = 1, count do
			local present = Reader.u8(r) ~= 0
			out[i] = { type = "OptionalCFrame", value = if present then poses[i] else nil }
		end
		return out
	end,
	write = function(w: Writer.Writer, values: { Value }, _: WriteContext)
		local poses: { Pose } = table.create(#values)
		local present: { boolean } = table.create(#values)
		for i, v in values do
			if v.type ~= "OptionalCFrame" then
				error(mismatch("OptionalCFrame", v))
			end
			local pose = v.value
			poses[i] = pose or IDENTITY
			present[i] = pose ~= nil
		end
		Writer.u8(w, CFRAME_TYPE_ID)
		writePoses(w, poses)
		Writer.u8(w, BOOL_TYPE_ID)
		for _, p in present do
			Writer.u8(w, if p then 1 else 0)
		end
	end,
}

return {
	CFrame = CFrame,
	OptionalCFrame = OptionalCFrame,
}
