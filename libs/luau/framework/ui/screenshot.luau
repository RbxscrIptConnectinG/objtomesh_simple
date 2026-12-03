--[[
	ui/screenshot.luau - screenshots of the whole window at any resolution, as a layered BOB file (one layer per widget) and / or a flat PNG.

	const screenshot = require("@libs/luau/framework/ui/screenshot")
	screenshot.take(app.renderer, { scale = 2, path = "screenshots/menu" }, function(result)
		print(result.ok, result.files)     -- { "screenshots/menu.bob", "screenshots/menu.png" }
	end)

	options (all optional)
	  scale = 1            size = window size * scale (above 1 = more pixels than the window has, or the monitor)
	  size = { w, h }      instead of scale: the biggest size that fits that box, keeping the window's aspect ratio (can be above the window's size)
	  bob = true           a BOB file (image/bob/BOB.md): the background and one layer per widget / overlay (the debug panel included), cut to what each draws, bottom to top
                       and one layer per scene model of a 3D view (`Model "name"`, see renderer/capture.luau): each as it is in the picture (hidden by the other models where they are
                       in front), so models can be switched on and off in an editor. Models in a widget with `shaders` stay in that widget's layer.
	  png = true           a flat PNG of the whole picture
	  path = "screenshots/vkui-<date and time>"    the files are path .. ".bob" / ".png"; missing folders are made
	  skipOverlays = false leave out what gui:addOverlay draws (the debug panel)
	  effort = "fast"      BOB compression: "fast" | "max" (smallest file, slow; see image/bob)
	The files are written after the NEXT frame has been drawn (renderer/capture.luau explains how and what the picture looks like above the window's size: rectangles and models are
	sharp, text, images and effect layers are enlarged textures). onDone(result): { ok = true, files, width, height, layers (count), seconds } or { ok = false, error }.
]]

const bob = require("@libs/luau/framework/image/bob")
const png = require("@libs/luau/framework/image/png")

const screenshot = {}

const function defaultPath(): string
	return "screenshots/vkui-" .. os.date("%Y%m%d-%H%M%S")
end

-- Makes the folders of a file path (every missing one).
const function makeDirs(path: string)
	const dir = string.match(path, "^(.*)[/\\][^/\\]*$")
	if dir == nil or dir == "" then
		return
	end
	local built = if string.sub(dir, 1, 1) == "/" then "/" else ""
	for part in string.gmatch(dir, "[^/\\]+") do
		built = if built == "" or built == "/" then built .. part else built .. "/" .. part
		pcall((zune.fs :: any).writeDir, built)
	end
end

const function save(result: any, options: any, base: string, wantBob: boolean, wantPng: boolean): { string }
	const files: { string } = {}
	makeDirs(base)
	if wantPng then
		if result.flat == nil then
			error("screenshot: the capture has no flat picture", 0)
		end
		const path = base .. ".png"
		zune.fs.writeFileSync(path, png.encode(result.width, result.height, result.flat))
		table.insert(files, path)
	end
	if wantBob then
		const layers: { any } = {}
		const bg = result.background
		if bg ~= nil and bg[4] > 0 then -- the colour the window is cleared to, as the bottom layer
			const count = result.width * result.height
			const solid = buffer.create(count * 4)
			const packed = math.floor(bg[1] * 255 + 0.5)
				+ math.floor(bg[2] * 255 + 0.5) * 256
				+ math.floor(bg[3] * 255 + 0.5) * 65536
				+ math.floor(bg[4] * 255 + 0.5) * 16777216
			buffer.writeu32(solid, 0, packed)
			local filled = 1 -- pixels written: the filled part is copied onto the next part, doubling every time (a few native copies instead of one write per pixel)
			while filled < count do
				const n = math.min(filled, count - filled)
				buffer.copy(solid, filled * 4, solid, 0, n * 4)
				filled += n
			end
			table.insert(layers, { name = "Background", rgba = solid })
		end
		for _, layer in result.layers do
			table.insert(layers, layer)
		end
		if #layers == 0 then
			error("screenshot: nothing was drawn, there are no layers to save", 0)
		end
		const file = bob.encode({
			width = result.width,
			height = result.height,
			srgb = true,
			metadata = { software = "vkui", scale = tostring(result.scale), layers = tostring(#layers) },
			layers = layers,
		}, { effort = options.effort or "fast" })
		const path = base .. ".bob"
		zune.fs.writeFileSync(path, file)
		table.insert(files, path)
	end
	return files
end

function screenshot.take(renderer: any, options: any?, onDone: ((any) -> ())?)
	const o: any = options or {}
	const wantBob, wantPng = o.bob ~= false, o.png ~= false
	if not wantBob and not wantPng then
		error("screenshot: both bob and png are off, nothing to save", 2)
	end
	const base: string = o.path or defaultPath()
	renderer:requestCapture({
		scale = o.scale,
		size = o.size,
		flat = wantPng,
		layers = wantBob,
		skipOverlays = o.skipOverlays == true,
		onDone = function(result: any)
			local summary: any
			if result.error ~= nil then
				summary = { ok = false, error = result.error }
			else
				const ok, files = pcall(save, result, o, base, wantBob, wantPng)
				summary = if ok
					then {
						ok = true,
						files = files,
						width = result.width,
						height = result.height,
						layers = #result.layers,
						seconds = result.seconds,
					}
					else { ok = false, error = tostring(files) }
			end
			if onDone ~= nil then
				onDone(summary)
			elseif not summary.ok then
				warn(`vkui: screenshot failed: {summary.error}`)
			end
		end,
	})
end

return screenshot
