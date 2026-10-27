--!strict
-- rbxm/value.luau - Constructors for property values, plus a zero/default
-- value per type (used when an instance lacks a property its siblings have).
--
--   inst.properties.Size = Value.Vector3(4, 1, 2)
--   inst.properties.Anchored = Value.Bool(true)

local Types = require("./types")
local CFrame = require("@applibs/cframe")

type Value = Types.Value
type Instance = Types.Instance

local IDENTITY: { number } = { 1, 0, 0, 0, 1, 0, 0, 0, 1 }

local V = {}

function V.String(value: string): Types.StringValue
	return { type = "String", value = value }
end

function V.Bool(value: boolean): Types.BoolValue
	return { type = "Bool", value = value }
end

function V.Int32(value: number): Types.Int32Value
	return { type = "Int32", value = value }
end

function V.Float32(value: number): Types.Float32Value
	return { type = "Float32", value = value }
end

function V.Float64(value: number): Types.Float64Value
	return { type = "Float64", value = value }
end

function V.UDim(scale: number, offset: number): Types.UDimValue
	return { type = "UDim", scale = scale, offset = offset }
end

function V.UDim2(xScale: number, xOffset: number, yScale: number, yOffset: number): Types.UDim2Value
	return { type = "UDim2", xScale = xScale, xOffset = xOffset, yScale = yScale, yOffset = yOffset }
end

function V.Ray(origin: Types.Vec3, direction: Types.Vec3): Types.RayValue
	return { type = "Ray", origin = origin, direction = direction }
end

function V.Faces(
	front: boolean?,
	bottom: boolean?,
	left: boolean?,
	back: boolean?,
	top: boolean?,
	right: boolean?
): Types.FacesValue
	return {
		type = "Faces",
		front = front == true,
		bottom = bottom == true,
		left = left == true,
		back = back == true,
		top = top == true,
		right = right == true,
	}
end

function V.Axes(x: boolean?, y: boolean?, z: boolean?): Types.AxesValue
	return { type = "Axes", x = x == true, y = y == true, z = z == true }
end

function V.BrickColor(number: number): Types.BrickColorValue
	return { type = "BrickColor", value = number }
end

function V.Color3(r: number, g: number, b: number): Types.Color3Value
	return { type = "Color3", r = r, g = g, b = b }
end

function V.Vector2(x: number, y: number): Types.Vector2Value
	return { type = "Vector2", x = x, y = y }
end

function V.Vector3(x: number, y: number, z: number): Types.Vector3Value
	return { type = "Vector3", x = x, y = y, z = z }
end

-- rotation: row-major { R00, R01, R02, R10, R11, R12, R20, R21, R22 }; identity when omitted.
function V.CFrame(x: number | CFrame.CFrame, y: number?, z: number?, rotation: { number }?): Types.CFrameValue
	if typeof(x) == "table" then
		return {
			type = "CFrame",
			position = { x = x.X, y = x.Y, z = x.Z },
			rotation = {
				x.Rotation.r00,
				x.Rotation.r01,
				x.Rotation.r02,
				x.Rotation.r10,
				x.Rotation.r11,
				x.Rotation.r12,
				x.Rotation.r20,
				x.Rotation.r21,
				x.Rotation.r22,
			},
		}
	end
	return {
		type = "CFrame",
		position = { x = x or 0, y = y or 0, z = z or 0 },
		rotation = if rotation then table.clone(rotation) else table.clone(IDENTITY),
	}
end

function V.Enum(value: number): Types.EnumValue
	return { type = "Enum", value = value }
end

function V.Ref(instance: Instance?): Types.RefValue
	return { type = "Ref", value = instance }
end

function V.Vector3int16(x: number, y: number, z: number): Types.Vector3int16Value
	return { type = "Vector3int16", x = x, y = y, z = z }
end

function V.NumberSequence(keypoints: { Types.NumberSequenceKeypoint }): Types.NumberSequenceValue
	return { type = "NumberSequence", keypoints = keypoints }
end

function V.ColorSequence(keypoints: { Types.ColorSequenceKeypoint }): Types.ColorSequenceValue
	return { type = "ColorSequence", keypoints = keypoints }
end

function V.NumberRange(min: number, max: number): Types.NumberRangeValue
	return { type = "NumberRange", min = min, max = max }
end

function V.Rect(minX: number, minY: number, maxX: number, maxY: number): Types.RectValue
	return { type = "Rect", minX = minX, minY = minY, maxX = maxX, maxY = maxY }
end

-- PhysicalProperties.new() semantics: custom = false uses the material's defaults.
function V.PhysicalProperties(custom: boolean?): Types.PhysicalPropertiesValue
	return {
		type = "PhysicalProperties",
		custom = custom == true,
		density = 1,
		friction = 0.5,
		elasticity = 0.5,
		frictionWeight = 1,
		elasticityWeight = 1,
		acousticAbsorption = 1,
	}
end

function V.Color3uint8(r: number, g: number, b: number): Types.Color3uint8Value
	return { type = "Color3uint8", r = r, g = g, b = b }
end

function V.Int64(hi: number, lo: number): Types.Int64Value
	return { type = "Int64", hi = hi, lo = lo }
end

-- Plain integer helper for the common case (|n| < 2^53).
function V.Int64FromNumber(n: number): Types.Int64Value
	local hi = n // 4294967296
	return { type = "Int64", hi = hi, lo = n - hi * 4294967296 }
end

function V.SecurityCapabilities(hi: number, lo: number): Types.SecurityCapabilitiesValue
	return { type = "SecurityCapabilities", hi = hi, lo = lo }
end

function V.SharedString(data: string): Types.SharedStringValue
	return { type = "SharedString", value = data }
end

function V.Bytecode(data: string): Types.BytecodeValue
	return { type = "Bytecode", value = data }
end

function V.OptionalCFrame(pose: Types.Pose?): Types.OptionalCFrameValue
	return { type = "OptionalCFrame", value = pose }
end

function V.UniqueId(index: number, time: number, randomHi: number, randomLo: number): Types.UniqueIdValue
	return { type = "UniqueId", index = index, time = time, randomHi = randomHi, randomLo = randomLo }
end

function V.Font(family: string, weight: number?, style: number?, cachedFaceId: string?): Types.FontValue
	return {
		type = "Font",
		family = family,
		weight = weight or 400,
		style = style or 0,
		cachedFaceId = cachedFaceId or "",
	}
end

function V.ContentNone(): Types.ContentValue
	return { type = "Content", kind = "None", uri = nil, object = nil }
end

function V.ContentUri(uri: string): Types.ContentValue
	return { type = "Content", kind = "Uri", uri = uri, object = nil }
end

function V.ContentObject(object: Instance): Types.ContentValue
	return { type = "Content", kind = "Object", uri = nil, object = object }
end

-- The "zero" value of a type, by its `type` name; nil for an unknown name.
local DEFAULTS: { [string]: () -> Value } = {
	String = function()
		return V.String("")
	end,
	Bool = function()
		return V.Bool(false)
	end,
	Int32 = function()
		return V.Int32(0)
	end,
	Float32 = function()
		return V.Float32(0)
	end,
	Float64 = function()
		return V.Float64(0)
	end,
	UDim = function()
		return V.UDim(0, 0)
	end,
	UDim2 = function()
		return V.UDim2(0, 0, 0, 0)
	end,
	Ray = function()
		return V.Ray({ x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 0 })
	end,
	Faces = function()
		return V.Faces()
	end,
	Axes = function()
		return V.Axes()
	end,
	BrickColor = function()
		return V.BrickColor(194)
	end,
	Color3 = function()
		return V.Color3(0, 0, 0)
	end,
	Vector2 = function()
		return V.Vector2(0, 0)
	end,
	Vector3 = function()
		return V.Vector3(0, 0, 0)
	end,
	CFrame = function()
		return V.CFrame(0, 0, 0)
	end,
	Enum = function()
		return V.Enum(0)
	end,
	Ref = function()
		return V.Ref(nil)
	end,
	Vector3int16 = function()
		return V.Vector3int16(0, 0, 0)
	end,
	NumberSequence = function()
		return V.NumberSequence({ { time = 0, value = 0, envelope = 0 }, { time = 1, value = 0, envelope = 0 } })
	end,
	ColorSequence = function()
		return V.ColorSequence({ { time = 0, r = 1, g = 1, b = 1 }, { time = 1, r = 1, g = 1, b = 1 } })
	end,
	NumberRange = function()
		return V.NumberRange(0, 0)
	end,
	Rect = function()
		return V.Rect(0, 0, 0, 0)
	end,
	PhysicalProperties = function()
		return V.PhysicalProperties(false)
	end,
	Color3uint8 = function()
		return V.Color3uint8(0, 0, 0)
	end,
	Int64 = function()
		return V.Int64(0, 0)
	end,
	SecurityCapabilities = function()
		return V.SecurityCapabilities(0, 0)
	end,
	SharedString = function()
		return V.SharedString("")
	end,
	Bytecode = function()
		return V.Bytecode("")
	end,
	OptionalCFrame = function()
		return V.OptionalCFrame(nil)
	end,
	UniqueId = function()
		return V.UniqueId(0, 0, 0, 0)
	end,
	Font = function()
		return V.Font("rbxasset://fonts/families/SourceSansPro.json")
	end,
	Content = function()
		return V.ContentNone()
	end,
}

function V.default(typeName: string): Value?
	local make = DEFAULTS[typeName]
	return if make then make() else nil
end

return V
