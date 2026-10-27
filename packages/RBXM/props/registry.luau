--!strict
-- rbxm/props/registry.luau - Every known property codec, by binary type ID
-- (for decoding) and by Value.type name (for encoding).

local Codec = require("./codec")
local Scalar = require("./scalar")
local Vector = require("./vector")
local CFrame = require("./cframe")
local Compound = require("./compound")
local Refs = require("./refs")

local all: { Codec.Codec } = {
	Scalar.String, Scalar.Bool, Scalar.Int32, Scalar.Float32, Scalar.Float64, Scalar.BrickColor, Scalar.Enum,
	Scalar.Int64, Scalar.SecurityCapabilities, Scalar.SharedString, Scalar.Bytecode,
	Vector.UDim, Vector.UDim2, Vector.Vector2, Vector.Vector3, Vector.Color3, Vector.Rect, Vector.Ray,
	Vector.Vector3int16, Vector.Color3uint8,
	CFrame.CFrame, CFrame.OptionalCFrame,
	Compound.Faces, Compound.Axes, Compound.NumberSequence, Compound.ColorSequence, Compound.NumberRange,
	Compound.PhysicalProperties, Compound.Font, Compound.UniqueId,
	Refs.Ref, Refs.Content,
}

local byId: { [number]: Codec.Codec } = {}
local byName: { [string]: Codec.Codec } = {}
for _, codec in all do
	byId[codec.id] = codec
	byName[codec.name] = codec
end

return {
	byId = byId,
	byName = byName,
}
