--!strict
--[[
	ui/window/theme.luau - colours of the native window frame (title bar, border, dark mode) and the user's Windows theme

	const windowtheme = require("@libs/luau/framework/ui/window/theme")

	-- what the user's Windows theme is
	const theme = windowtheme.getTheme()
	--   { appsDark = true, systemDark = true, accent = { r, g, b } (0..1), accentOnTitleBars = false }   (a field is nil when it can't be read)

	-- make the frame fit the theme: dark title bar when the user uses dark mode for apps
	windowtheme.apply(app.window, { dark = "auto" })

	-- or set the colours yourself ({ r, g, b } 0..1, "accent" = the user's accent colour, "default" = back to the system colour, "none" = no border)
	windowtheme.apply(app.window, { dark = true, caption = { 0.08, 0.08, 0.1 }, text = { 1, 1, 1 }, border = "accent" })

	-- keep following the theme while the app runs (checks the registry once per second):
	const tick = windowtheme.follow(app.window, { dark = "auto", caption = "accent" })
	app.gui:onRender(function(dt) tick(dt) end)

	apply options
		dark     true | false | "auto"   immersive dark mode for the frame (dark title bar, dark system buttons). "auto" = the user's app theme.
		caption  colour | "accent" | "default"          title bar background
		text     colour | "default"                     title bar text
		border   colour | "accent" | "default" | "none" window border
		corners  "default" | "square" | "round" | "roundSmall"        (Windows 11)
	Everything you leave out stays as it is. apply returns true, or false and a message when Windows refused (the attributes need
	Windows 10 20H1+ for `dark` and Windows 11 for `caption` / `text` / `border` / `corners`; the others simply have no effect on older systems).

	Windows only (DWM + the registry through zune.ffi); on other systems getTheme returns nil and apply returns false, "windowtheme: only supported on Windows".
	Linux / macOS draw the frame themselves (the window manager); GLFW has no way to change it.
	Untested on real systems (written from the DwmSetWindowAttribute / RegGetValueW documentation and the Zune 0.5.9 FFI source).
]]

const ffi = zune.ffi
ffi.int64AsNumber(true) -- 64-bit results (HKEY / LRESULT / pointer-sized longs) are numbers
const T = ffi.types

const windowtheme = {}

export type Color = { number }
export type Theme = { appsDark: boolean?, systemDark: boolean?, accent: Color?, accentOnTitleBars: boolean? }
export type Options = {
	dark: (boolean | string)?,
	caption: (Color | string)?,
	text: (Color | string)?,
	border: (Color | string)?,
	corners: string?,
}

const DWMWA_USE_IMMERSIVE_DARK_MODE = 20
const DWMWA_WINDOW_CORNER_PREFERENCE = 33
const DWMWA_BORDER_COLOR = 34
const DWMWA_CAPTION_COLOR = 35
const DWMWA_TEXT_COLOR = 36
const COLOR_DEFAULT = 0xFFFFFFFF
const COLOR_NONE = 0xFFFFFFFE
const HKEY_CURRENT_USER = 0x80000001
const RRF_RT_REG_DWORD = 0x10

const CORNERS: { [string]: number } = { default = 0, square = 1, round = 2, roundsmall = 3 }

local libs: { advapi: any, dwm: any, user32: any, gdi32: any }? = nil
const function load(): { advapi: any, dwm: any, user32: any, gdi32: any }?
	if libs ~= nil then
		return libs
	end
	const okA, advapi = pcall(ffi.dlopen, "advapi32.dll", {
		-- LONG RegGetValueW(HKEY, LPCWSTR subKey, LPCWSTR value, DWORD flags, LPDWORD type, PVOID data, LPDWORD size); HKEY as a 64-bit number
		RegGetValueW = { returns = T.i32, args = { T.u64, T.pointer, T.pointer, T.u32, T.pointer, T.pointer, T.pointer } },
	})
	const okD, dwm = pcall(ffi.dlopen, "dwmapi.dll", {
		DwmSetWindowAttribute = { returns = T.i32, args = { T.pointer, T.u32, T.pointer, T.u32 } },
		DwmExtendFrameIntoClientArea = { returns = T.i32, args = { T.pointer, T.pointer } },
		DwmEnableBlurBehindWindow = { returns = T.i32, args = { T.pointer, T.pointer } },
	})
	const okU, user32 = pcall(ffi.dlopen, "user32.dll", {
		SetWindowPos = { returns = T.i32, args = { T.pointer, T.pointer, T.i32, T.i32, T.i32, T.i32, T.u32 } },
		RedrawWindow = { returns = T.i32, args = { T.pointer, T.pointer, T.pointer, T.u32 } },
		-- (the 32-bit versions are enough: GWL_STYLE / GWL_EXSTYLE fit in a LONG)
		GetWindowLongW = { returns = T.i32, args = { T.pointer, T.i32 } },
		SetWindowLongW = { returns = T.i32, args = { T.pointer, T.i32, T.i32 } },
		GetDC = { returns = T.pointer, args = { T.pointer } },
		ReleaseDC = { returns = T.i32, args = { T.pointer, T.pointer } },
		GetClientRect = { returns = T.i32, args = { T.pointer, T.pointer } },
		GetWindowRect = { returns = T.i32, args = { T.pointer, T.pointer } },
		SetClassLongPtrW = { returns = T.u64, args = { T.pointer, T.i32, T.pointer } }, -- (HBRUSH as a pointer)
		SendMessageW = { returns = T.i64, args = { T.pointer, T.u32, T.u64, T.i64 } },
	})
	const okG, gdi32 = pcall(ffi.dlopen, "gdi32.dll", {
		GetStockObject = { returns = T.pointer, args = { T.i32 } },
		CreateRectRgn = { returns = T.pointer, args = { T.i32, T.i32, T.i32, T.i32 } },
		PatBlt = { returns = T.i32, args = { T.pointer, T.i32, T.i32, T.i32, T.i32, T.u32 } },
		DeleteObject = { returns = T.i32, args = { T.pointer } },
	})
	if not okA or not okD or not okU or not okG then
		return nil
	end
	libs = { advapi = advapi, dwm = dwm, user32 = user32, gdi32 = gdi32 }
	return libs
end

const function wide(str: string): any -- native NUL-terminated UTF-16 copy (ASCII is enough for registry names); free with ffi.free
	const b = buffer.create((#str + 1) * 2)
	for i = 1, #str do
		buffer.writeu16(b, (i - 1) * 2, (string.byte(str, i)))
	end
	return ffi.dupe(b)
end

const function readDword(subKey: string, value: string): number?
	const l = load()
	if l == nil then
		return nil
	end
	const k, v = wide(subKey), wide(value)
	const data = buffer.create(4)
	const size = buffer.create(4)
	buffer.writeu32(size, 0, 4)
	const dataPtr = ffi.dupe(data)
	const sizePtr = ffi.dupe(size)
	const status = l.advapi.RegGetValueW(HKEY_CURRENT_USER, k, v, RRF_RT_REG_DWORD, ffi.null, dataPtr, sizePtr) :: number
	const result: number? = if status == 0 then dataPtr:readu32(0) else nil
	ffi.free(k)
	ffi.free(v)
	ffi.free(dataPtr)
	ffi.free(sizePtr)
	return result
end

function windowtheme.getTheme(): Theme?
	if string.lower(zune.platform.os) ~= "windows" then
		return nil
	end
	const apps = readDword("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", "AppsUseLightTheme")
	const system = readDword("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", "SystemUsesLightTheme")
	const accent = readDword("Software\\Microsoft\\Windows\\DWM", "AccentColor") -- 0xAABBGGRR
	const prevalence = readDword("Software\\Microsoft\\Windows\\DWM", "ColorPrevalence")
	const theme: Theme = {}
	if apps ~= nil then
		theme.appsDark = apps == 0
	end
	if system ~= nil then
		theme.systemDark = system == 0
	end
	if accent ~= nil then
		theme.accent = { bit32.band(accent, 0xFF) / 255, bit32.band(bit32.rshift(accent, 8), 0xFF) / 255, bit32.band(bit32.rshift(accent, 16), 0xFF) / 255 }
	end
	if prevalence ~= nil then
		theme.accentOnTitleBars = prevalence == 1
	end
	return theme
end

const function colorref(c: Color): number -- 0x00BBGGRR
	const r = math.floor(math.clamp(c[1] or 0, 0, 1) * 255 + 0.5)
	const g = math.floor(math.clamp(c[2] or 0, 0, 1) * 255 + 0.5)
	const b = math.floor(math.clamp(c[3] or 0, 0, 1) * 255 + 0.5)
	return r + g * 256 + b * 65536
end

const function setAttribute(hwnd: any, attribute: number, value: number): boolean
	const l = load()
	if l == nil then
		return false
	end
	const b = buffer.create(4)
	buffer.writeu32(b, 0, value)
	const p = ffi.dupe(b)
	const hr = l.dwm.DwmSetWindowAttribute(hwnd, attribute, p, 4) :: number
	ffi.free(p)
	return hr == 0
end

const function resolve(value: any, accent: Color?, allowNone: boolean): number?
	if value == "default" then
		return COLOR_DEFAULT
	elseif value == "none" and allowNone then
		return COLOR_NONE
	elseif value == "accent" then
		return if accent ~= nil then colorref(accent) else COLOR_DEFAULT
	elseif type(value) == "table" then
		return colorref(value)
	end
	return nil
end

-- The new colours only show once Windows rebuilds the frame; without that it happened on the first drag / resize / activation of the window.
-- Force it: a 1 px resize and back (the same thing a drag does), a WM_NCACTIVATE (caption redraw) and a frame repaint.
-- All of it is synchronous, so the swapchain never sees the temporary size.
const function refreshFrame(hwnd: any)
	const l = load()
	if l == nil then
		return
	end
	const rect = buffer.create(16)
	const rectPtr = ffi.dupe(rect)
	if l.user32.GetWindowRect(hwnd, rectPtr) ~= 0 then
		const w = rectPtr:readi32(8) - rectPtr:readi32(0)
		const h = rectPtr:readi32(12) - rectPtr:readi32(4)
		l.user32.SetWindowPos(hwnd, ffi.null, 0, 0, w + 1, h, 0x16) -- SWP_NOMOVE | NOZORDER | NOACTIVATE
		l.user32.SetWindowPos(hwnd, ffi.null, 0, 0, w, h, 0x16)
	end
	ffi.free(rectPtr)
	l.user32.SendMessageW(hwnd, 0x86, 1, 0) -- WM_NCACTIVATE
	l.user32.SetWindowPos(hwnd, ffi.null, 0, 0, 0, 0, 0x37) -- SWP_FRAMECHANGED
	l.user32.RedrawWindow(hwnd, ffi.null, ffi.null, 0x1 + 0x4 + 0x400 + 0x80 + 0x100) -- INVALIDATE | ERASE | FRAME | ALLCHILDREN | UPDATENOW
end

-- Clears the DWM redirection surface of the window to zero alpha with GDI: PatBlt(BLACKNESS) over the client area (demo 06 of jeweg/win32-window-transparency;
-- BLACKNESS sets RGB and alpha to 0). windowtheme.makeTransparent calls it; it is also useful on its own after anything that left "ghost pixels".
-- Returns true, or false and a message.
function windowtheme.wipe(window: any): (boolean, string?)
	const hwnd = window:getWin32Window()
	const l = load()
	if hwnd == nil or l == nil then
		return false, "windowtheme: no HWND / could not load the system libraries"
	end
	const rect = buffer.create(16)
	const rectPtr = ffi.dupe(rect)
	local ok = false
	if l.user32.GetClientRect(hwnd, rectPtr) ~= 0 then
		const w = rectPtr:readi32(8)
		const h = rectPtr:readi32(12)
		const hdc = l.user32.GetDC(hwnd)
		if hdc ~= nil then
			ok = l.gdi32.PatBlt(hdc, 0, 0, w, h, 0x00000042) ~= 0 -- BLACKNESS
			l.user32.ReleaseDC(hwnd, hdc)
		end
	end
	ffi.free(rectPtr)
	return ok, if ok then nil else "windowtheme: GDI wipe failed"
end

-- Forces Windows to rebuild and repaint the frame of the window (see refreshFrame).
function windowtheme.refresh(window: any)
	const hwnd = window:getWin32Window()
	if hwnd ~= nil then
		refreshFrame(hwnd)
	end
end

function windowtheme.apply(window: any, options: Options): (boolean, string?)
	if string.lower(zune.platform.os) ~= "windows" then
		return false, "windowtheme: only supported on Windows"
	end
	const hwnd = window:getWin32Window()
	if hwnd == nil then
		return false, "windowtheme: the window has no HWND"
	end
	if load() == nil then
		return false, "windowtheme: could not load dwmapi.dll / advapi32.dll"
	end
	const theme = windowtheme.getTheme()
	const accent = if theme then theme.accent else nil
	const failed: { string } = {}
	const function set(name: string, attribute: number, value: number?)
		if value ~= nil and not setAttribute(hwnd, attribute, value) then
			table.insert(failed, name)
		end
	end

	local dark = options.dark
	if dark == "auto" then
		dark = if theme and theme.appsDark ~= nil then theme.appsDark else nil
	end
	if type(dark) == "boolean" then
		set("dark", DWMWA_USE_IMMERSIVE_DARK_MODE, if dark then 1 else 0)
	end
	set("caption", DWMWA_CAPTION_COLOR, resolve(options.caption, accent, false))
	set("text", DWMWA_TEXT_COLOR, resolve(options.text, accent, false))
	set("border", DWMWA_BORDER_COLOR, resolve(options.border, accent, true))
	if options.corners ~= nil then
		const preference = CORNERS[string.lower(options.corners)]
		if preference == nil then
			error(`windowtheme: corners must be "default", "square", "round" or "roundSmall" (got "{options.corners}")`, 0)
		end
		set("corners", DWMWA_WINDOW_CORNER_PREFERENCE, preference)
	end
	refreshFrame(hwnd)
	if #failed > 0 then
		return false, `windowtheme: Windows refused {table.concat(failed, ", ")} (needs Windows 10 20H1+ for dark, Windows 11 for the rest)`
	end
	return true, nil
end

-- Makes a window created with `transparent = true` really see-through on screen, without "ghost pixels" (a white rectangle that only goes away where the
-- window is resized). This is the method from github.com/jeweg/win32-window-transparency (demos 05 / 06 / 07), which is also what the GLFW fix for the same bug
-- (glfw/glfw PR #2815) does:
--   * the cause: DWM keeps a "redirection surface" behind the swapchain, and GLFW leaves its ALPHA undefined (our NULL brush made it worse: nothing cleared it);
--   * the window class background brush becomes BLACK_BRUSH (a plain Win32 window would then clear that surface to zero alpha on every WM_ERASEBKGND);
--   * DwmEnableBlurBehindWindow with an empty region (DWM_BB_ENABLE | DWM_BB_BLURREGION) makes DWM use the alpha of the pixels;
--   * the swapchain presents with a pre-multiplied composite alpha (renderer `transparent = true`);
--   * the surface is cleared with PatBlt(BLACKNESS) (windowtheme.wipe) now and again on every WM_PAINT (GLFW swallows WM_ERASEBKGND, so the brush alone does nothing).
-- Do NOT use WS_EX_NOREDIRECTIONBITMAP (swapchain content may then not reach the screen at all) or an extended frame ("glass": solid black on screen).
-- Call it before the window is shown (createApp does); calling it later works too. Returns true, or false and a message.
const keepClear: { [any]: () -> () } = setmetatable({}, { __mode = "k" }) :: any

function windowtheme.makeTransparent(window: any): (boolean, string?)
	if string.lower(zune.platform.os) ~= "windows" then
		return false, "windowtheme: only supported on Windows"
	end
	const hwnd = window:getWin32Window()
	const l = load()
	if hwnd == nil or l == nil then
		return false, "windowtheme: no HWND / could not load the system libraries"
	end
	l.user32.SetClassLongPtrW(hwnd, -10, l.gdi32.GetStockObject(4)) -- GCLP_HBRBACKGROUND = BLACK_BRUSH: erasing writes alpha 0
	const region = l.gdi32.CreateRectRgn(0, 0, -1, -1)
	-- DWM_BLURBEHIND: u32 dwFlags (DWM_BB_ENABLE 1 | DWM_BB_BLURREGION 2), i32 fEnable, HRGN hRgn @8, i32 fTransitionOnMaximized @16
	const bb = buffer.create(24)
	buffer.writeu32(bb, 0, 3)
	buffer.writei32(bb, 4, 1)
	const bbPtr = ffi.dupe(bb)
	bbPtr:writeptr(8, region)
	const hr = l.dwm.DwmEnableBlurBehindWindow(hwnd, bbPtr) :: number
	ffi.free(bbPtr)
	l.gdi32.DeleteObject(region)
	windowtheme.wipe(window)
	-- GLFW's window procedure answers WM_ERASEBKGND itself, so the class brush above is never used on a GLFW window: clear the surface on every
	-- WM_PAINT instead (what GLFW PR #2815 / demo 06 do). GLFW reports WM_PAINT as the "refresh" event; hide + show, restore and resizes all repaint.
	if keepClear[window] == nil then
		keepClear[window] = window:connect("refresh", function()
			windowtheme.wipe(window)
		end)
	end
	refreshFrame(hwnd)
	if hr ~= 0 then
		return false, "windowtheme: DwmEnableBlurBehindWindow failed"
	end
	return true, nil
end

-- apply() now and again whenever the user's theme changes. Returns tick(dt): call it every frame (it checks the registry once per second).
function windowtheme.follow(window: any, options: Options): (number) -> ()
	const function signature(): string
		const t = windowtheme.getTheme()
		if t == nil then
			return ""
		end
		const accent = t.accent
		return `{tostring(t.appsDark)}|{tostring(t.systemDark)}|{tostring(t.accentOnTitleBars)}|{if accent then colorref(accent) else 0}`
	end
	local last = signature()
	windowtheme.apply(window, options)
	local elapsed = 0
	return function(dt: number)
		elapsed += dt
		if elapsed < 1 then
			return
		end
		elapsed = 0
		const now = signature()
		if now ~= last then
			last = now
			windowtheme.apply(window, options)
		end
	end
end

return windowtheme
