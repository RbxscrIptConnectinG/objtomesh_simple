--!strict
--[[
	scene/skybox.luau - the sky of a scene: six faces (one BOB file, six pictures, or one HDR panorama), drawn behind the models and used as the sky light of world:bakeLightmaps.

	world.skybox = scene.Skybox.fromBob(zune.fs.readFile("sky.bob", true))         -- LDR: every face is a layer of ONE BOB file
	world.skybox = scene.Skybox.fromHdr(zune.fs.readFile("sky.hdr", true))         -- HDR: a Radiance .hdr panorama (equirectangular), see image/hdr.luau
	world.skybox = scene.Skybox.new({ top = { rgba = buf, width = 512, height = 512 }, ... })   -- decoded faces (8 bit RGBA, or { rgb = f32 triples } for HDR faces)
	world.skybox = nil                                                               -- no sky: the scene's `color` is the background again

	local sky = world.skybox
	sky.exposure = 0.8          -- the picture's brightness (a multiplier of the linear colours, before the tone mapping); default 1
	sky.tonemap = "ACES"        -- "None" (clamp, the default for LDR sources) | "Reinhard" | "ACES" (the default for HDR sources)
	sky.rotation = math.rad(90) -- turns the sky around +Y (like CFrame.Angles(0, rotation, 0)); the picture and the baked sky light turn together
	sky.intensity = 1.5         -- multiplies only the LIGHT the sky gives to world:bakeLightmaps (default 1), not the picture
	sky.faceTurns = { top = { rotate = 90 }, bottom = { rotate = 90 } }   -- turns / mirrors single pictures (see "Orientation" below); this is the default
	sky.swapLeftRight = true    -- the pictures "left" and "right" change places (swapFrontBack: "front" and "back"); true is the default

	Options of new / fromBob / fromHdr / fromEquirect (all optional):
	  textureSize   side of one face on the GPU in pixels (default 512, 4..2048, never above the source). The six faces are kept as a 3 x 2 atlas of 16 bit floats: 8 bytes per pixel, so
	                512 costs 12 MB. Making it takes about a second for 512 (an HDR panorama: a few seconds more for the conversion); it happens when the world is first drawn, or when you call sky:upload(renderer).
	  resolution    side of the small cube (default 16, 2..128) that the baked sky light and sky:sample read: the mean of the source pixels, so a sun in an HDR sky lights softly
	                instead of speckling the lightmap
	  intensity, exposure, tonemap, rotation, faceTurns, swapLeftRight, swapFrontBack   the fields above

	Layer names of a BOB (case does not matter; a layer is the face whose name its own name contains, e.g. "Sky top", or is exactly one of the short names):
	  top (up)    bottom (down, dn)    front (ft)    back (bk)    left (lf)    right (rt)
	A file with fewer faces works too: a missing face is filled with the average colour of the ones that exist. Faces may have any size (they should be square).

	Directions (right-handed, like the rest of the scene: the default camera looks down -Z, +Y is up):
	  front = -Z   back = +Z   right = +X   left = -X   top = +Y   bottom = -Y
	  The pictures are laid out like the usual "cross" (front in the middle, left / right / back in a row with it, top above it and bottom below it) and are NOT mirrored when seen from
	  the middle of the cube: front's right edge is on the +X side, back's right edge is on the -X side, right's right edge is on the +Z side, left's right edge is on the -Z side;
	  top's lower edge touches the front (its upper edge is on the +Z side, its right edge on +X), bottom's upper edge touches the front (its lower edge is on the +Z side, its right edge on +X).
	  An HDR panorama (equirectangular, 2:1): the middle of the picture is -Z (front), +X is to the right of it, the top row is straight up, the bottom row straight down.

	Orientation (for files made with another convention; the sky shows it at once, no rebuilding; a baked lightmap needs a new bake):
	  sky.faceTurns = { [face] = { rotate = 0 | 90 | 180 | 270, flipX = boolean, flipY = boolean } }   per picture ("top", "bottom", "front", "back", "left", "right"): the picture is turned
	                  clockwise by `rotate` degrees as you see it from the middle of the cube, then mirrored left-right (flipX) and / or top-bottom (flipY)
	  sky.swapLeftRight / sky.swapFrontBack = true   the two pictures change places (when "left" and "right" are the wrong way round, or the whole sky stands 180 degrees off)
	  DEFAULTS: top and bottom turned 90 degrees clockwise, left and right swapped (what the files used so far needed): `faceTurns = {}`, `swapLeftRight = false` give the pictures as they are.
	  The options of new / fromBob / fromHdr / fromEquirect take the same fields (`faceTurns` replaces the default table as a whole).
	  sky:setFaceTurn("top", 90, false, false)   sets one picture in one call;   sky:orientation()   the number the shader and the bake read

	Colour: 8 bit faces are taken as display colours (gamma 2.2) and turned into linear light; the sky shader brings the light back to display colours after the exposure and the tone
	mapping, so with tonemap "None" and exposure 1 an LDR sky looks exactly like its picture. The models are not tone mapped (the renderer outputs 8 bit): an HDR sky is what makes the
	light of a baked scene realistic (`intensity`), the tone mapping only concerns the sky you see.

	The sky is drawn into every ViewportFrame whose scene has `skybox`, behind everything else (not for objects with shaders: they get their own layer, over the sky). Needs renderer/shaders/sky.frag
	(with embedMode: shadersBuffers["sky.frag"]).
]]

const bob = require("@libs/luau/framework/image/bob")
const hdr = require("@libs/luau/framework/image/hdr")
const SkySample = require("./skysample")

const SkyboxClass = {}
SkyboxClass.__index = SkyboxClass

export type Tonemap = "None" | "Reinhard" | "ACES"

const TONEMAP_CODE: { [string]: number } = { None = 0, Reinhard = 1, ACES = 2 }

const FACE_NAMES: { string } = { "top", "bottom", "front", "back", "left", "right" }
-- the order of the faces in the GPU atlas (3 x 2, see sky.frag)
const ATLAS_ORDER: { string } = { "right", "left", "top", "bottom", "front", "back" }
-- other names of the faces (the whole layer name has to be one of them)
const FACE_ALIASES: { [string]: string } = { up = "top", down = "bottom", dn = "bottom", ft = "front", bk = "back", lf = "left", rt = "right" }

-- the direction of the point (u, v) of a face (u to the right, v down, both 0..1) is origin + u * U + v * V, before it is normalized
const FACE_BASIS: { [string]: { number } } = {
	right = { 1, 1, -1, 0, 0, 2, 0, -2, 0 },
	left = { -1, 1, 1, 0, 0, -2, 0, -2, 0 },
	top = { -1, 1, 1, 2, 0, 0, 0, 0, -2 },
	bottom = { -1, -1, -1, 2, 0, 0, 0, 0, 2 },
	front = { -1, 1, -1, 2, 0, 0, 0, -2, 0 },
	back = { 1, 1, 1, -2, 0, 0, 0, -2, 0 },
}

export type FaceTurn = { rotate: number?, flipX: boolean?, flipY: boolean? }

export type SkyboxData = {
	size: number, -- the small cube: size x size texels per face
	faces: { [string]: buffer }, -- its faces: linear rgb as f32 triples, row by row (the first row is the top of the image)
	average: vector, -- the mean colour (the colour the whole sky has on average)
	intensity: number,
	exposure: number,
	tonemap: Tonemap,
	rotation: number,
	faceTurns: { [string]: FaceTurn }, -- per picture: how it is turned / mirrored (see "Orientation" above); missing = as it is
	swapLeftRight: boolean,
	swapFrontBack: boolean,
	hdr: boolean, -- made from floating point data (a panorama / `rgb` faces)
	faceSize: number, -- texels of a face side on the GPU
	big: { [string]: buffer }, -- the faces at faceSize: linear rgb as f32 triples (what upload turns into the atlas)
	texture: any?,
	textureOwner: any?,
}

export type Skybox = typeof(setmetatable({} :: SkyboxData, SkyboxClass))

export type SkyboxOptions = {
	resolution: number?,
	intensity: number?,
	textureSize: number?,
	exposure: number?,
	tonemap: Tonemap?,
	rotation: number?,
	faceTurns: { [string]: FaceTurn }?,
	swapLeftRight: boolean?,
	swapFrontBack: boolean?,
}

-- the sun as the sky draws it (a disc and a glow); scene/render.luau makes it from the scene's sun: direction (in the scene, towards the sun), color {r, g, b} 0..1, size (degrees across the disc), glow 0..1
export type SkySun = { direction: vector, color: { number }, size: number, glow: number }

-- a face as you give it to Skybox.new: rgba (8 bit, not premultiplied) or rgb (f32 triples, linear light, may be above 1)
export type FaceInput = { rgba: buffer?, rgb: buffer?, width: number, height: number }

const function toLinear(c: number): number
	return (c / 255) ^ 2.2
end

-- RGBA8 image (w x h) -> f32 rgb triples of size x size: the mean of the source texels each one covers (in linear light, alpha ignored)
const function reduceRgba8(rgba: buffer, w: number, h: number, size: number): buffer
	const out = buffer.create(size * size * 12)
	const lut: { number } = table.create(256, 0)
	for i = 0, 255 do
		lut[i + 1] = toLinear(i)
	end
	for ty = 0, size - 1 do
		const y0 = math.floor(ty * h / size)
		const y1 = math.min(math.max(y0 + 1, math.floor((ty + 1) * h / size)), h)
		for tx = 0, size - 1 do
			const x0 = math.floor(tx * w / size)
			const x1 = math.min(math.max(x0 + 1, math.floor((tx + 1) * w / size)), w)
			local r, g, b = 0.0, 0.0, 0.0
			for y = y0, y1 - 1 do
				for x = x0, x1 - 1 do
					const o = (y * w + x) * 4
					r += lut[buffer.readu8(rgba, o) + 1]
					g += lut[buffer.readu8(rgba, o + 1) + 1]
					b += lut[buffer.readu8(rgba, o + 2) + 1]
				end
			end
			const n = math.max((y1 - y0) * (x1 - x0), 1)
			const at = (ty * size + tx) * 12
			buffer.writef32(out, at, r / n)
			buffer.writef32(out, at + 4, g / n)
			buffer.writef32(out, at + 8, b / n)
		end
	end
	return out
end

-- f32 rgb triples (w x h) -> f32 rgb triples of size x size (the mean of the covered texels)
const function reduceF32(src: buffer, w: number, h: number, size: number): buffer
	const out = buffer.create(size * size * 12)
	for ty = 0, size - 1 do
		const y0 = math.floor(ty * h / size)
		const y1 = math.min(math.max(y0 + 1, math.floor((ty + 1) * h / size)), h)
		for tx = 0, size - 1 do
			const x0 = math.floor(tx * w / size)
			const x1 = math.min(math.max(x0 + 1, math.floor((tx + 1) * w / size)), w)
			local r, g, b = 0.0, 0.0, 0.0
			for y = y0, y1 - 1 do
				for x = x0, x1 - 1 do
					const o = (y * w + x) * 12
					r += buffer.readf32(src, o)
					g += buffer.readf32(src, o + 4)
					b += buffer.readf32(src, o + 8)
				end
			end
			const n = math.max((y1 - y0) * (x1 - x0), 1)
			const at = (ty * size + tx) * 12
			buffer.writef32(out, at, r / n)
			buffer.writef32(out, at + 4, g / n)
			buffer.writef32(out, at + 8, b / n)
		end
	end
	return out
end

const function meanOf(face: buffer, size: number): vector
	local r, g, b = 0.0, 0.0, 0.0
	for i = 0, size * size - 1 do
		r += buffer.readf32(face, i * 12)
		g += buffer.readf32(face, i * 12 + 4)
		b += buffer.readf32(face, i * 12 + 8)
	end
	const n = size * size
	return vector.create(r / n, g / n, b / n)
end

-- The six faces of the cube (f32 triples, size x size) from an equirectangular panorama (see the header for the orientation), bilinear.
const function cubeFromEquirect(rgb: buffer, w: number, h: number, size: number): { [string]: buffer }
	const faces: { [string]: buffer } = {}
	const twoPi = 2 * math.pi
	for _, name in FACE_NAMES do
		const k = FACE_BASIS[name]
		const out = buffer.create(size * size * 12)
		for ty = 0, size - 1 do
			const v = (ty + 0.5) / size
			for tx = 0, size - 1 do
				const u = (tx + 0.5) / size
				local dx = k[1] + u * k[4] + v * k[7]
				local dy = k[2] + u * k[5] + v * k[8]
				local dz = k[3] + u * k[6] + v * k[9]
				const inv = 1 / math.sqrt(dx * dx + dy * dy + dz * dz)
				dx, dy, dz = dx * inv, dy * inv, dz * inv
				const fx = (0.5 + math.atan2(dx, -dz) / twoPi) * w - 0.5
				const fy = (0.5 - math.asin(math.clamp(dy, -1, 1)) / math.pi) * h - 0.5
				const x0, y0 = math.floor(fx), math.floor(fy)
				const sx, sy = fx - x0, fy - y0
				const xa, xb = x0 % w, (x0 + 1) % w
				const ya, yb = math.clamp(y0, 0, h - 1), math.clamp(y0 + 1, 0, h - 1)
				const w00, w10, w01, w11 = (1 - sx) * (1 - sy), sx * (1 - sy), (1 - sx) * sy, sx * sy
				const o00, o10, o01, o11 = (ya * w + xa) * 12, (ya * w + xb) * 12, (yb * w + xa) * 12, (yb * w + xb) * 12
				const at = (ty * size + tx) * 12
				for c = 0, 8, 4 do
					buffer.writef32(out, at + c,
						buffer.readf32(rgb, o00 + c) * w00 + buffer.readf32(rgb, o10 + c) * w10 + buffer.readf32(rgb, o01 + c) * w01 + buffer.readf32(rgb, o11 + c) * w11)
				end
			end
		end
		faces[name] = out
	end
	return faces
end

-- IEEE half precision (as the 16 bits of an integer) of a non-negative number; negatives and NaN become 0, too large values the largest half (65504)
const function toHalf(v: number): number
	if v ~= v or v <= 0 then
		return 0
	end
	if v >= 65504 then
		return 0x7BFF
	end
	if v < 6.103515625e-5 then
		return math.floor(v * 16777216 + 0.5) -- subnormal: units of 2^-24
	end
	const m, e = math.frexp(v) -- v = m * 2^e, m in [0.5, 1)
	local mant = math.floor((m * 2 - 1) * 1024 + 0.5)
	local exp = e + 14
	if mant >= 1024 then
		mant = 0
		exp += 1
	end
	if exp >= 31 then
		return 0x7BFF
	end
	return exp * 1024 + mant
end

-- Puts the faces (f32 triples, size x size each; any may be missing, not all) together: the small cube, the average, filled-in missing faces.
-- the orientation a skybox starts with (a new table every time, so changing one skybox does not change the next)
const function defaultFaceTurns(): { [string]: FaceTurn }
	return { top = { rotate = 90 }, bottom = { rotate = 90 } }
end

const function assemble(big: { [string]: buffer }, size: number, isHdr: boolean, o: SkyboxOptions): Skybox
	const small = math.clamp(math.floor(o.resolution or 16), 2, 128)
	const reduced: { [string]: buffer } = {}
	const means: { vector } = {}
	for _, name in FACE_NAMES do
		const face = big[name]
		if face ~= nil then
			const r = if small == size then face else reduceF32(face, size, size, small)
			reduced[name] = r
			table.insert(means, meanOf(r, small))
		end
	end
	if #means == 0 then
		error("Skybox: no face was given (top, bottom, front, back, left, right)", 3)
	end
	local sum = vector.create(0, 0, 0)
	for _, m in means do
		sum += m
	end
	const average = sum / #means
	const function flat(n: number): buffer -- a missing face: the average colour
		const b = buffer.create(n * n * 12)
		for i = 0, n * n - 1 do
			buffer.writef32(b, i * 12, average.x)
			buffer.writef32(b, i * 12 + 4, average.y)
			buffer.writef32(b, i * 12 + 8, average.z)
		end
		return b
	end
	for _, name in FACE_NAMES do
		if reduced[name] == nil then
			reduced[name] = flat(small)
			big[name] = flat(size)
		end
	end
	const tonemap: Tonemap = o.tonemap or (if isHdr then "ACES" else "None")
	if TONEMAP_CODE[tonemap] == nil then
		error(`Skybox: tonemap must be "None", "Reinhard" or "ACES" (got "{tostring(tonemap)}")`, 3)
	end
	return setmetatable({
		size = small, faces = reduced, average = average, intensity = o.intensity or 1, exposure = o.exposure or 1, tonemap = tonemap,
		rotation = o.rotation or 0, faceTurns = o.faceTurns or defaultFaceTurns(), swapLeftRight = o.swapLeftRight ~= false, swapFrontBack = o.swapFrontBack == true, hdr = isHdr, faceSize = size, big = big, texture = nil, textureOwner = nil,
	} :: SkyboxData, SkyboxClass)
end

--[[
	faces: { top = FaceInput, bottom = ..., front, back, left, right }: { rgba = buffer, width, height } (RGBA8, not premultiplied) or { rgb = buffer, width, height } (f32 r, g, b
	triples in linear light, above 1 allowed). Any face may be missing, but not all.
]]
function SkyboxClass.new(faces: { [string]: FaceInput }, options: SkyboxOptions?): Skybox
	const o: SkyboxOptions = options or {}
	local maxSide = 0
	local isHdr = false
	for _, name in FACE_NAMES do
		const f = faces[name]
		if f ~= nil then
			maxSide = math.max(maxSide, f.width, f.height)
			if f.rgb ~= nil then
				isHdr = true
				assert(buffer.len(f.rgb) >= f.width * f.height * 12, `Skybox.new: the rgb buffer of "{name}" is too small`)
			elseif f.rgba ~= nil then
				assert(buffer.len(f.rgba) >= f.width * f.height * 4, `Skybox.new: the rgba buffer of "{name}" is too small`)
			else
				error(`Skybox.new: the face "{name}" needs rgba (8 bit) or rgb (f32 triples)`, 2)
			end
		end
	end
	if maxSide == 0 then
		error("Skybox.new: no face was given (top, bottom, front, back, left, right)", 2)
	end
	const size = math.min(math.clamp(math.floor(o.textureSize or 512), 4, 2048), maxSide)
	const big: { [string]: buffer } = {}
	for _, name in FACE_NAMES do
		const f = faces[name]
		if f ~= nil then
			big[name] = if f.rgb ~= nil then reduceF32(f.rgb, f.width, f.height, size) else reduceRgba8(f.rgba :: buffer, f.width, f.height, size)
		end
	end
	return assemble(big, size, isHdr, o)
end

-- A skybox from an equirectangular panorama: rgb = width * height * 3 f32 (linear light, top row first), see the header for the orientation. HDR values are kept.
function SkyboxClass.fromEquirect(rgb: buffer, width: number, height: number, options: SkyboxOptions?): Skybox
	const o: SkyboxOptions = options or {}
	assert(buffer.len(rgb) >= width * height * 12, "Skybox.fromEquirect: the rgb buffer is too small")
	const size = math.min(math.clamp(math.floor(o.textureSize or 512), 4, 2048), math.max(width // 2, 4))
	return assemble(cubeFromEquirect(rgb, width, height, size), size, true, o)
end

-- A skybox from the contents of a Radiance .hdr file (a panorama, see image/hdr.luau).
function SkyboxClass.fromHdr(data: string | buffer, options: SkyboxOptions?): Skybox
	const doc = hdr.decode(data)
	return SkyboxClass.fromEquirect(doc.rgb, doc.width, doc.height, options)
end

-- A skybox from the contents of a BOB file whose layers are the faces (see the header for the names).
function SkyboxClass.fromBob(data: string | buffer, options: SkyboxOptions?): Skybox
	const doc = bob.decodeLayers(data)
	const faces: { [string]: FaceInput } = {}
	for _, layer in doc.layers do
		const name = string.lower(layer.name)
		local face: string? = FACE_ALIASES[name]
		if face == nil then
			for _, candidate in FACE_NAMES do
				if string.find(name, candidate, 1, true) ~= nil then
					face = candidate
					break
				end
			end
		end
		if face ~= nil and faces[face] == nil then
			faces[face] = { rgba = layer.rgba, width = layer.width, height = layer.height }
		end
	end
	if next(faces) == nil then
		error('Skybox.fromBob: no layer is named like a face ("top", "bottom", "front", "back", "left", "right")', 2)
	end
	return SkyboxClass.new(faces, options)
end

function SkyboxClass.isSkybox(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == SkyboxClass
end

-- A direction of the scene as a direction of the sky picture (the sky turned by `rotation` around +Y).
function SkyboxClass.toLocal(self: Skybox, v: vector): vector
	const a = self.rotation
	if a == 0 then
		return v
	end
	const c, s = math.cos(a), math.sin(a)
	return vector.create(v.x * c - v.z * s, v.y, v.x * s + v.z * c)
end

--[[
	The linear colour of the sky in `direction` (a vector of the scene, any length; times `intensity`): returns r, g, b. Reads the small cube (`resolution`): this is the sky as light, not as picture.
]]
function SkyboxClass.sample(self: Skybox, direction: vector): (number, number, number)
	return SkySample.sample(self.faces, self.size, self.rotation, self.intensity, direction, self:orientation())
end

-- quarter turns (0 .. 3, clockwise) of a `rotate` in degrees; a value that is not a multiple of 90 is rounded
const function quarterTurns(degrees: number): number
	return math.floor(degrees / 90 + 0.5) % 4
end

--[[
	The orientation as one whole number (what the sky shader and the lightmap bake read): 4 bits per picture (quarter turns, mirrored left-right, mirrored top-bottom) and the two swaps.
	0 = every picture as it is. See skysample.luau.
]]
function SkyboxClass.orientation(self: Skybox): number
	local code = 0
	for name, turn in self.faceTurns do
		const index = SkySample.ORIENT_INDEX[name]
		if index == nil then
			warn(`Skybox.faceTurns: "{name}" is not a face (top, bottom, front, back, left, right)`)
		else
			local bits = quarterTurns(turn.rotate or 0)
			if turn.flipX == true then
				bits += 4
			end
			if turn.flipY == true then
				bits += 8
			end
			code += bits * 2 ^ (index * 4)
		end
	end
	if self.swapLeftRight then
		code += 2 ^ SkySample.SWAP_LEFT_RIGHT
	end
	if self.swapFrontBack then
		code += 2 ^ SkySample.SWAP_FRONT_BACK
	end
	return code
end

-- Sets how one picture is turned: `rotate` degrees clockwise (0, 90, 180, 270), then mirrored left-right (flipX) and / or top-bottom (flipY).
function SkyboxClass.setFaceTurn(self: Skybox, face: string, rotate: number?, flipX: boolean?, flipY: boolean?)
	if SkySample.ORIENT_INDEX[face] == nil then
		error(`Skybox:setFaceTurn: "{face}" is not a face (top, bottom, front, back, left, right)`, 2)
	end
	self.faceTurns[face] = { rotate = rotate or 0, flipX = flipX == true, flipY = flipY == true }
end

--[[
	The GPU texture of the sky (made on the first call, cached): the six faces in a 3 x 2 atlas of RGBA16F. The scene's renderer calls this when it draws the sky; call it yourself at
	load time to move the second or so it takes out of the first frame. A skybox belongs to one renderer.
]]
function SkyboxClass.upload(self: Skybox, renderer: any): any
	if self.texture ~= nil and self.textureOwner == renderer then
		return self.texture
	end
	const s = self.faceSize
	const width, height = s * 3, s * 2
	const half = buffer.create(width * height * 8)
	const one = 0x3C00 -- 1.0 as a half
	for index, name in ATLAS_ORDER do
		const face = self.big[name]
		const col, row = (index - 1) % 3, (index - 1) // 3
		for ty = 0, s - 1 do
			local dst = ((row * s + ty) * width + col * s) * 8
			local src = ty * s * 12
			for _ = 0, s - 1 do
				buffer.writeu16(half, dst, toHalf(buffer.readf32(face, src)))
				buffer.writeu16(half, dst + 2, toHalf(buffer.readf32(face, src + 4)))
				buffer.writeu16(half, dst + 4, toHalf(buffer.readf32(face, src + 8)))
				buffer.writeu16(half, dst + 6, one)
				dst += 8
				src += 12
			end
		end
	end
	self.texture = renderer:createHdrTexture(width, height, half)
	self.textureOwner = renderer
	return self.texture
end

-- Draws the sky into the pixel rect (x, y, w, h) as seen by a camera at `cframe` (its CFrame) with the vertical field of view `fov` (degrees); `sun`: a disc with a glow at the sun's direction. Used by scene/render.luau.
function SkyboxClass.draw(self: Skybox, renderer: any, x: number, y: number, w: number, h: number, cframe: any, fov: number, sun: SkySun?)
	const texture = self:upload(renderer)
	const right, up, forward = self:toLocal(cframe.RightVector), self:toLocal(cframe.UpVector), self:toLocal(cframe.LookVector)
	local sunOptions: any = nil
	if sun ~= nil and sun.size > 0 then
		const d = self:toLocal(sun.direction) -- (the camera vectors above are in the sky's space, so the sun goes there too)
		sunOptions = { direction = { d.x, d.y, d.z }, radius = math.rad(sun.size) / 2, color = sun.color, glow = sun.glow }
	end
	renderer:drawSky(texture, x, y, w, h, {
		right = { right.x, right.y, right.z }, up = { up.x, up.y, up.z }, forward = { forward.x, forward.y, forward.z },
		tanHalfY = math.tan(math.rad(fov) / 2), exposure = self.exposure, tonemap = TONEMAP_CODE[self.tonemap] or 0, faceSize = self.faceSize,
		orient = self:orientation(), sun = sunOptions,
	})
end

-- Frees the GPU texture (the skybox can be uploaded again afterwards).
function SkyboxClass.destroy(self: Skybox)
	if self.texture ~= nil then
		self.texture:destroy()
		self.texture, self.textureOwner = nil, nil
	end
end

return SkyboxClass
