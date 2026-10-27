--!strict
-- rbxm/types.luau - The data model: instances and their (tagged) property
-- values. Every Value has a `type` field naming its binary type, which is
-- what keeps encode(decode(x)) lossless (an Int32 stays an Int32, an Enum
-- stays an Enum, ...).
--
-- Rotations are row-major: { R00, R01, R02, R10, R11, R12, R20, R21, R22 }.

export type Vec2 = { x: number, y: number }
export type Vec3 = { x: number, y: number, z: number }
export type Pose = { position: Vec3, rotation: { number } }
export type Int64Parts = { hi: number, lo: number } -- hi: signed 32 bits, lo: unsigned 32 bits

export type StringValue = { type: "String", value: string }
export type BoolValue = { type: "Bool", value: boolean }
export type Int32Value = { type: "Int32", value: number }
export type Float32Value = { type: "Float32", value: number }
export type Float64Value = { type: "Float64", value: number }
export type UDimValue = { type: "UDim", scale: number, offset: number }
export type UDim2Value = { type: "UDim2", xScale: number, xOffset: number, yScale: number, yOffset: number }
export type RayValue = { type: "Ray", origin: Vec3, direction: Vec3 }
export type FacesValue = {
	type: "Faces",
	front: boolean, bottom: boolean, left: boolean, back: boolean, top: boolean, right: boolean,
}
export type AxesValue = { type: "Axes", x: boolean, y: boolean, z: boolean }
export type BrickColorValue = { type: "BrickColor", value: number }
export type Color3Value = { type: "Color3", r: number, g: number, b: number }
export type Vector2Value = { type: "Vector2", x: number, y: number }
export type Vector3Value = { type: "Vector3", x: number, y: number, z: number }
export type CFrameValue = { type: "CFrame", position: Vec3, rotation: { number } }
export type EnumValue = { type: "Enum", value: number }
export type RefValue = { type: "Ref", value: Instance? }
export type Vector3int16Value = { type: "Vector3int16", x: number, y: number, z: number }
export type NumberSequenceKeypoint = { time: number, value: number, envelope: number }
export type NumberSequenceValue = { type: "NumberSequence", keypoints: { NumberSequenceKeypoint } }
export type ColorSequenceKeypoint = { time: number, r: number, g: number, b: number }
export type ColorSequenceValue = { type: "ColorSequence", keypoints: { ColorSequenceKeypoint } }
export type NumberRangeValue = { type: "NumberRange", min: number, max: number }
export type RectValue = { type: "Rect", minX: number, minY: number, maxX: number, maxY: number }
export type PhysicalPropertiesValue = {
	type: "PhysicalProperties",
	custom: boolean, -- false = "use the material's defaults"; the numbers below are then ignored
	density: number, friction: number, elasticity: number,
	frictionWeight: number, elasticityWeight: number, acousticAbsorption: number,
}
export type Color3uint8Value = { type: "Color3uint8", r: number, g: number, b: number }
export type Int64Value = { type: "Int64", hi: number, lo: number }
-- A capability bit set (the `Capabilities` property of instances). Not on the spec page; stored with
-- Int64's layout and parts, see props/scalar.luau.
export type SecurityCapabilitiesValue = { type: "SecurityCapabilities", hi: number, lo: number }
export type SharedStringValue = { type: "SharedString", value: string }
export type BytecodeValue = { type: "Bytecode", value: string }
export type OptionalCFrameValue = { type: "OptionalCFrame", value: Pose? }
-- Stored exactly as on disk (little-endian fields, random untransformed).
export type UniqueIdValue = { type: "UniqueId", index: number, time: number, randomHi: number, randomLo: number }
export type FontValue = { type: "Font", family: string, weight: number, style: number, cachedFaceId: string }
export type ContentValue = { type: "Content", kind: "None" | "Uri" | "Object", uri: string?, object: Instance? }

export type Value =
	StringValue | BoolValue | Int32Value | Float32Value | Float64Value | UDimValue | UDim2Value | RayValue
	| FacesValue | AxesValue | BrickColorValue | Color3Value | Vector2Value | Vector3Value | CFrameValue
	| EnumValue | RefValue | Vector3int16Value | NumberSequenceValue | ColorSequenceValue | NumberRangeValue
	| RectValue | PhysicalPropertiesValue | Color3uint8Value | Int64Value | SharedStringValue | BytecodeValue
	| OptionalCFrameValue | UniqueIdValue | FontValue | ContentValue | SecurityCapabilitiesValue

export type Instance = {
	className: string,
	-- Service classes (Workspace, Lighting, ...) are flagged in the INST chunk.
	isService: boolean,
	-- Property name -> value. "Name" is an ordinary String property.
	properties: { [string]: Value },
	children: { Instance },
	parent: Instance?,
}

export type RawChunk = { name: string, data: string }

export type Document = {
	roots: { Instance },
	-- META chunk entries (e.g. ExplicitAutoJoints = "true").
	metadata: { [string]: string },
	-- Things the decoder skipped (unknown property types, dangling referents, ...).
	warnings: { string },
	-- Chunks the decoder has no model for - Roblox's HASH and SIGN signature chunks, and anything newer -
	-- kept verbatim (already decompressed) so tools can inspect them. The encoder doesn't write them back:
	-- a signature over the original bytes would be wrong for a re-encoded file anyway.
	extraChunks: { RawChunk },
}

return {}
