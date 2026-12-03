--!strict
--[[
	image/hdr.luau - Radiance RGBE (.hdr / .pic) decoder: high dynamic range pictures (sky panoramas, light probes).

	const doc = hdr.decode(zune.fs.readFile("sky.hdr", true))     -- string | buffer
	doc.width, doc.height      pixels
	doc.rgb                    buffer: width * height * 3 f32 (r, g, b linear light, can be far above 1), top row first, left to right
	hdr.isHDR(data)            true when the data starts like a Radiance file

	Supported: the header ("#?RADIANCE" / "#?RGBE"), the format line "32-bit_rle_rgbe" (XYZE is refused), the usual resolution line "-Y h +X w" (and "+Y" / "-X" for flipped
	files), run-length coded scanlines (the new format, 8 to 32767 pixels wide) and plain / old-style coded ones. The EXPOSURE lines are ignored.
	Errors are thrown with a message (use pcall for files you do not control).

	Untested at runtime; typechecked with luau-lsp.
]]

const module = {}

export type Document = { width: number, height: number, rgb: buffer }

-- 256 factors: a pixel's mantissas times 2^(e - 136)
const SCALE: { number } = table.create(256, 0)
for e = 1, 255 do
	SCALE[e + 1] = math.ldexp(1, e - 136)
end

function module.isHDR(data: string | buffer): boolean
	const b: buffer = if type(data) == "string" then buffer.fromstring(data) else data
	return buffer.len(b) >= 10 and buffer.readstring(b, 0, 2) == "#?"
end

function module.decode(data: string | buffer): Document
	const b: buffer = if type(data) == "string" then buffer.fromstring(data) else data
	const len = buffer.len(b)
	if not module.isHDR(b) then
		error("hdr.decode: not a Radiance file (it has to start with #?RADIANCE or #?RGBE)", 2)
	end
	-- header lines up to the empty line, then the resolution line
	local pos = 0
	const function readLine(): string?
		if pos >= len then
			return nil
		end
		local stop = pos
		while stop < len and buffer.readu8(b, stop) ~= 10 do
			stop += 1
		end
		const line = buffer.readstring(b, pos, stop - pos)
		pos = stop + 1
		return line
	end
	readLine() -- #?RADIANCE
	while true do
		const line = readLine()
		if line == nil then
			error("hdr.decode: the file ends inside the header", 2)
		end
		if line == "" or line == "\r" then
			break
		end
		const format = string.match(line, "^FORMAT=(.*)$")
		if format ~= nil and string.find(format, "32%-bit_rle_rgbe") == nil then
			error("hdr.decode: only the 32-bit_rle_rgbe format is supported (got " .. format .. ")", 2)
		end
	end
	const res = readLine()
	if res == nil then
		error("hdr.decode: the resolution line is missing", 2)
	end
	const ySign, ay, xSign, ax = string.match(res, "^%s*([%+%-])Y%s+(%d+)%s+([%+%-])X%s+(%d+)")
	if ySign == nil or ay == nil or xSign == nil or ax == nil then
		error("hdr.decode: unsupported resolution line '" .. res .. "' (expected -Y <height> +X <width>)", 2)
	end
	const height, width = tonumber(ay) :: number, tonumber(ax) :: number
	if width < 1 or height < 1 then
		error("hdr.decode: empty picture", 2)
	end

	const rgb = buffer.create(width * height * 3 * 4)
	const line = buffer.create(width * 4) -- one scanline of RGBE
	for row = 0, height - 1 do
		-- 1. one scanline as RGBE bytes
		if pos + 4 > len then
			error("hdr.decode: the pixel data ends early", 2)
		end
		const b0, b1, b2, b3 = buffer.readu8(b, pos), buffer.readu8(b, pos + 1), buffer.readu8(b, pos + 2), buffer.readu8(b, pos + 3)
		if width >= 8 and width < 32768 and b0 == 2 and b1 == 2 and b2 < 128 then
			if b2 * 256 + b3 ~= width then
				error("hdr.decode: a scanline has the wrong width", 2)
			end
			pos += 4
			for channel = 0, 3 do
				local x = 0
				while x < width do
					if pos >= len then
						error("hdr.decode: the pixel data ends early", 2)
					end
					local count = buffer.readu8(b, pos)
					pos += 1
					if count > 128 then
						count -= 128
						if x + count > width or pos >= len then
							error("hdr.decode: a run is longer than its scanline", 2)
						end
						const value = buffer.readu8(b, pos)
						pos += 1
						for _ = 1, count do
							buffer.writeu8(line, x * 4 + channel, value)
							x += 1
						end
					else
						if count == 0 or x + count > width or pos + count > len then
							error("hdr.decode: a literal run is longer than its scanline", 2)
						end
						for _ = 1, count do
							buffer.writeu8(line, x * 4 + channel, buffer.readu8(b, pos))
							pos += 1
							x += 1
						end
					end
				end
			end
		else
			-- flat pixels, with the old run-length code (1, 1, 1, n repeats the previous pixel n << shift times)
			local x = 0
			local shift = 0
			while x < width do
				if pos + 4 > len then
					error("hdr.decode: the pixel data ends early", 2)
				end
				const r, g, bl, e = buffer.readu8(b, pos), buffer.readu8(b, pos + 1), buffer.readu8(b, pos + 2), buffer.readu8(b, pos + 3)
				pos += 4
				if r == 1 and g == 1 and bl == 1 and x > 0 then
					const repeats = e * (2 ^ shift)
					for _ = 1, math.min(repeats, width - x) do
						buffer.copy(line, x * 4, line, (x - 1) * 4, 4)
						x += 1
					end
					shift += 8
				else
					buffer.writeu8(line, x * 4, r)
					buffer.writeu8(line, x * 4 + 1, g)
					buffer.writeu8(line, x * 4 + 2, bl)
					buffer.writeu8(line, x * 4 + 3, e)
					x += 1
					shift = 0
				end
			end
		end
		-- 2. to floats (the flips of the resolution line: "+Y" = bottom row first, "-X" = right to left)
		const outRow = if ySign == "-" then row else height - 1 - row
		for x = 0, width - 1 do
			const e = buffer.readu8(line, x * 4 + 3)
			const outX = if xSign == "+" then x else width - 1 - x
			const at = (outRow * width + outX) * 12
			if e == 0 then
				buffer.writef32(rgb, at, 0)
				buffer.writef32(rgb, at + 4, 0)
				buffer.writef32(rgb, at + 8, 0)
			else
				const f = SCALE[e + 1]
				buffer.writef32(rgb, at, buffer.readu8(line, x * 4) * f)
				buffer.writef32(rgb, at + 4, buffer.readu8(line, x * 4 + 1) * f)
				buffer.writef32(rgb, at + 8, buffer.readu8(line, x * 4 + 2) * f)
			end
		end
	end
	return { width = width, height = height, rgb = rgb }
end

return module
