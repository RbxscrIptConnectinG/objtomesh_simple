--!strict
--[[
	scene/skysample.luau - the colour of a sky cube in a direction (what Skybox:sample reads). No requires: the lightmap worker threads load this module too, with the six faces of the
	skybox's small cube in hand and not the skybox itself.

	const r, g, b = SkySample.sample(faces, size, rotation, intensity, direction, orient)
	  faces      { top, bottom, left, right, front, back } = buffers of size x size texels, linear rgb as f32 triples, row by row (the first row is the top of the picture)
	  rotation   radians around +Y (the sky is turned by this against the scene)
	  orient     (optional) the orientation code of the skybox, see below; 0 = every picture as it is
]]

export type Faces = { [string]: buffer }

-- the faces in the order the lightmap workers get them in one buffer
const FACE_NAMES: { string } = { "top", "bottom", "left", "right", "front", "back" }

-- the number of an image in the orientation code (the order of the faces in the GPU atlas, see sky.frag)
const ORIENT_INDEX: { [string]: number } = { right = 0, left = 1, top = 2, bottom = 3, front = 4, back = 5 }

--[[
	The orientation code (a whole number, see Skybox:orientation): 4 bits per image (index 0 .. 5 as in ORIENT_INDEX): bits 0-1 = quarter turns clockwise (0 .. 3), bit 2 = mirrored left to right,
	bit 3 = mirrored top to bottom (the mirroring comes after the turn); bit 24 = the images "left" and "right" change places, bit 25 = "front" and "back" do.
]]
const SWAP_LEFT_RIGHT = 24
const SWAP_FRONT_BACK = 25

-- the point (u, v) of an image as it is shown -> the point of the picture as it is stored
const function unturn(code: number, u: number, v: number): (number, number)
	if bit32.extract(code, 2, 1) == 1 then
		u = 1 - u
	end
	if bit32.extract(code, 3, 1) == 1 then
		v = 1 - v
	end
	const turns = bit32.extract(code, 0, 2)
	if turns == 1 then
		return v, 1 - u
	elseif turns == 2 then
		return 1 - u, 1 - v
	elseif turns == 3 then
		return 1 - v, u
	end
	return u, v
end

const function sample(faces: Faces, size: number, rotation: number, intensity: number, direction: vector, orient: number?): (number, number, number)
	local x, y, z = direction.x, direction.y, direction.z
	if rotation ~= 0 then
		const c, s = math.cos(rotation), math.sin(rotation)
		x, z = x * c - z * s, x * s + z * c
	end
	const ax, ay, az = math.abs(x), math.abs(y), math.abs(z)
	local face: string
	local u: number -- 0..1 across the face, to the right
	local v: number -- 0..1 down the face
	if ax >= ay and ax >= az then
		if x > 0 then
			face, u, v = "right", 0.5 + 0.5 * z / ax, 0.5 - 0.5 * y / ax
		else
			face, u, v = "left", 0.5 - 0.5 * z / ax, 0.5 - 0.5 * y / ax
		end
	elseif ay >= az then
		if y > 0 then
			face, u, v = "top", 0.5 + 0.5 * x / ay, 0.5 - 0.5 * z / ay
		else
			face, u, v = "bottom", 0.5 + 0.5 * x / ay, 0.5 + 0.5 * z / ay
		end
	else
		if z < 0 then
			face, u, v = "front", 0.5 + 0.5 * x / az, 0.5 - 0.5 * y / az
		else
			face, u, v = "back", 0.5 - 0.5 * x / az, 0.5 - 0.5 * y / az
		end
	end
	if orient ~= nil and orient ~= 0 then
		-- (the faces that change places first, then the image's own turn / mirroring)
		if face == "left" or face == "right" then
			if bit32.extract(orient, SWAP_LEFT_RIGHT, 1) == 1 then
				face = if face == "left" then "right" else "left"
			end
		elseif face == "front" or face == "back" then
			if bit32.extract(orient, SWAP_FRONT_BACK, 1) == 1 then
				face = if face == "front" then "back" else "front"
			end
		end
		u, v = unturn(bit32.extract(orient, ORIENT_INDEX[face] * 4, 4), u, v)
	end
	const tx = math.clamp(math.floor(u * size), 0, size - 1)
	const ty = math.clamp(math.floor(v * size), 0, size - 1)
	const data = faces[face]
	const at = (ty * size + tx) * 12
	return buffer.readf32(data, at) * intensity, buffer.readf32(data, at + 4) * intensity, buffer.readf32(data, at + 8) * intensity
end

-- The six faces in one buffer (in the order of FACE_NAMES) ...
const function pack(faces: Faces, size: number): buffer
	const each = size * size * 12
	const out = buffer.create(each * #FACE_NAMES)
	for i, name in FACE_NAMES do
		buffer.copy(out, (i - 1) * each, faces[name], 0, each)
	end
	return out
end

-- ... and back.
const function unpack(data: buffer, size: number): Faces
	const each = size * size * 12
	const faces: Faces = {}
	for i, name in FACE_NAMES do
		const face = buffer.create(each)
		buffer.copy(face, 0, data, (i - 1) * each, each)
		faces[name] = face
	end
	return faces
end

return {
	ORIENT_INDEX = ORIENT_INDEX,
	SWAP_LEFT_RIGHT = SWAP_LEFT_RIGHT,
	SWAP_FRONT_BACK = SWAP_FRONT_BACK,
	sample = sample,
	pack = pack,
	unpack = unpack,
}
