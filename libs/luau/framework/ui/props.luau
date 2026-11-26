--[[
	ui/props.luau - Helpers for reading widget properties (sizes, names, alpha, interpolation) that the widget files share,
	and the one layout constant they all need.
]]

const BAR_W = 10 -- scrollbar thickness in px: layout and text measuring reserve it, draw paints it

-- `position` / `size` value -> (x, y) in pixels. `v` is {x, y} (pixels) or {scaleX, offsetX, scaleY, offsetY};
-- pw / ph are the parent's width / height the scale parts refer to.
const function udim(v: { number }, pw: number, ph: number): (number?, number?)
	if #v >= 4 then
		return v[1] * pw + v[2], v[3] * ph + v[4]
	end
	return v[1], v[2]
end

-- interpolation (textures: Image, ModelView, Button icon): how texels are filtered when a texture is scaled. Case, spaces and dashes are ignored.
--   "Linear" (default; "Bilinear")        smooth
--   "Nearest Neighbor" ("Nearest", "Point")  hard blocky pixels
--   "Cubic" ("Bicubic", "Catmull-Rom")    sharper than linear
--   "Cubic B-spline" ("BSpline")          very smooth
--   "Mitchell"                            balanced cubic (little ringing)
--   "Lanczos"                             sharpest, best for downscaling
const INTERPOLATION: { [string]: number } = {
	linear = 0, bilinear = 0,
	nearest = 1, nearestneighbor = 1, nearestneighbour = 1, point = 1,
	cubic = 2, bicubic = 2, catmullrom = 2,
	bspline = 3, cubicbspline = 3,
	mitchell = 4,
	lanczos = 5, lanczos3 = 5,
}

const function normalizeName(value: any): string
	const key = string.lower(tostring(value))
	return (string.gsub(key, "[^%a%d]", ""))
end

-- interpolation name -> id (scene objects have their own)
const function interpolationId(value: any): number
	const id = INTERPOLATION[normalizeName(value)]
	if not id then
		error(`ui: unknown interpolation "{value}" (use "Linear", "Nearest Neighbor", "Cubic", "Cubic B-spline", "Mitchell" or "Lanczos")`, 0)
	end
	return id
end

-- Alpha rule: the 4th value of a colour is optional (default 1). A transparency property (0 opaque .. 1 invisible) that is set
-- (not nil) ALWAYS overrides the colour's own alpha:
--   backgroundTransparency (alias: transparency)  the background `color` (Frame, Button, Text, ...) and Image `backgroundColor`
--   textTransparency                               text of every widget with text (TextBox too: text, placeholder, caret)
--   imageTransparency                              the Image texture tint / the rendered ModelView model
-- Borders, scrollbars and the Button icon keep the alpha of their own colours.
const function resolveAlpha(color: { number }?, transparency: number?): number
	if transparency ~= nil then
		return 1 - math.clamp(transparency, 0, 1)
	end
	return (color and color[4]) or 1
end

-- transparencyMethod / modelTransparencyMethod: "blend" (default, smooth alpha blending) | "dither" (dot pattern, no blending)
const function methodName(value: any, prop: string): string
	if value == nil then
		return "blend"
	end
	const key = normalizeName(value)
	if key == "blend" or key == "dither" then
		return key
	end
	error(`ui: {prop} must be "blend" or "dither" (got "{tostring(value)}")`, 0)
end

return {
	BAR_W = BAR_W,
	interpolationId = interpolationId,
	methodName = methodName,
	normalizeName = normalizeName,
	resolveAlpha = resolveAlpha,
	udim = udim,
}
