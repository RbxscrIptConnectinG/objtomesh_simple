--!strict
--[[
	imgui/native.luau - binding of the vkui_imgui wrapper library (ui/imgui/wrapper/vkui_imgui.cpp, Dear ImGui 1.91.2 or newer, written for 1.92 / 1.93)
	through zune.ffi. Build instructions: ui/imgui/BUILD.md.

	The wrapper has a flat C API (integers, floats and pointers only: no structs by value, no struct layouts to guess), so this file is just a table of
	signatures. Where the library is looked for: { library = "path" } passed to imgui.new, the VKUI_IMGUI_LIBRARY environment variable, then
	vkui_imgui.dll / ./vkui_imgui.dll (libvkui_imgui.so, libvkui_imgui.dylib) in the working directory / the library search path.

	native.open() checks the wrapper's API version and that every function used here exists in the library, so a stale DLL gives one clear error.
]]

const ffi = zune.ffi
const T = ffi.types

const native = {}

native.API_VERSION = 1 -- vk_api_version() of vkui_imgui.cpp this file was written for

type Definition = { returns: any, args: { any } }
type Entry = { symbol: string, definition: Definition }

const ptr, i32, u32, f32, void = T.pointer, T.i32, T.u32, T.float, T.void

-- name -> { C symbol, definition }
const FUNCTIONS: { [string]: Entry } = {}
const function def(name: string, symbol: string, returns: any, args: { any })
	FUNCTIONS[name] = { symbol = symbol, definition = { returns = returns, args = args } }
end

-- library info
def("apiVersion", "vk_api_version", i32, {})
def("versionNum", "vk_imgui_version_num", i32, {})
def("version", "vk_imgui_version", ptr, {})
def("errorCount", "vk_error_count", i32, {})
def("lastError", "vk_last_error", ptr, {})
def("constantCount", "vk_constant_count", i32, {})
def("constantName", "vk_constant_name", ptr, { i32 })
def("constantValue", "vk_constant_value", i32, { i32 })
-- lifecycle
def("init", "vk_init", i32, { ptr, f32, ptr })
def("shutdown", "vk_shutdown", void, {})
def("setScale", "vk_set_scale", void, { f32 })
def("styleDark", "vk_style_dark", void, {})
def("styleLight", "vk_style_light", void, {})
def("styleClassic", "vk_style_classic", void, {})
-- input
def("mouseButton", "vk_mouse_button", void, { i32, i32 })
def("mouseWheel", "vk_mouse_wheel", void, { f32, f32 })
def("char", "vk_char", void, { u32 })
def("focus", "vk_focus", void, { i32 })
def("key", "vk_key", void, { i32, i32 })
-- frame
def("newFrame", "vk_new_frame", void, { f32, f32, f32, f32, f32 })
def("wantMouse", "vk_want_mouse", i32, {})
def("wantKeyboard", "vk_want_keyboard", i32, {})
def("wantTextInput", "vk_want_text_input", i32, {})
def("framerate", "vk_framerate", f32, {})
def("render", "vk_render", i32, {})
-- textures + geometry
def("textureInfo", "vk_texture_info", i32, { i32, ptr })
def("texturePixels", "vk_texture_pixels", ptr, { i32, i32, i32, i32, i32 })
def("textureDone", "vk_texture_done", void, { i32, u32 })
def("build", "vk_build", i32, {})
def("vertices", "vk_vertices", ptr, {})
def("vertexCount", "vk_vertex_count", i32, {})
def("commands", "vk_commands", ptr, {})
-- windows
def("begin", "vk_begin", i32, { ptr, ptr, i32 })
def("end", "vk_end", void, {})
def("beginChild", "vk_begin_child", i32, { ptr, f32, f32, i32, i32 })
def("endChild", "vk_end_child", void, {})
def("setNextWindowPos", "vk_set_next_window_pos", void, { f32, f32, i32 })
def("setNextWindowSize", "vk_set_next_window_size", void, { f32, f32, i32 })
def("setNextWindowBgAlpha", "vk_set_next_window_bg_alpha", void, { f32 })
def("setNextItemWidth", "vk_set_next_item_width", void, { f32 })
def("scrollY", "vk_scroll_y", f32, {})
def("scrollMaxY", "vk_scroll_max_y", f32, {})
def("setScrollHereY", "vk_set_scroll_here_y", void, { f32 })
-- layout, text
def("text", "vk_text", void, { ptr })
def("textColored", "vk_text_colored", void, { ptr, f32, f32, f32, f32 })
def("textDisabled", "vk_text_disabled", void, { ptr })
def("textWrapped", "vk_text_wrapped", void, { ptr })
def("bulletText", "vk_bullet_text", void, { ptr })
def("separator", "vk_separator", void, {})
def("separatorText", "vk_separator_text", void, { ptr })
def("sameLine", "vk_same_line", void, { f32, f32 })
def("newLine", "vk_new_line", void, {})
def("spacing", "vk_spacing", void, {})
def("indent", "vk_indent", void, { f32 })
def("unindent", "vk_unindent", void, { f32 })
def("dummy", "vk_dummy", void, { f32, f32 })
def("beginGroup", "vk_begin_group", void, {})
def("endGroup", "vk_end_group", void, {})
-- widgets
def("button", "vk_button", i32, { ptr, f32, f32 })
def("smallButton", "vk_small_button", i32, { ptr })
def("checkbox", "vk_checkbox", i32, { ptr, ptr })
def("radioButton", "vk_radio_button", i32, { ptr, ptr, i32 })
def("sliderFloat", "vk_slider_float", i32, { ptr, ptr, f32, f32, ptr })
def("sliderInt", "vk_slider_int", i32, { ptr, ptr, i32, i32 })
def("dragFloat", "vk_drag_float", i32, { ptr, ptr, f32, f32, f32, ptr })
def("inputText", "vk_input_text", i32, { ptr, ptr, i32, i32 })
def("inputFloat", "vk_input_float", i32, { ptr, ptr, f32, f32 })
def("colorEdit4", "vk_color_edit4", i32, { ptr, ptr, i32 })
def("combo", "vk_combo", i32, { ptr, ptr, ptr })
def("collapsingHeader", "vk_collapsing_header", i32, { ptr, i32 })
def("treeNodeEx", "vk_tree_node_ex", i32, { ptr, i32 })
def("treePop", "vk_tree_pop", void, {})
def("selectable", "vk_selectable", i32, { ptr, i32, i32, f32, f32 })
def("plotLines", "vk_plot_lines", void, { ptr, ptr, i32, ptr, f32, f32, f32, f32 })
def("plotHistogram", "vk_plot_histogram", void, { ptr, ptr, i32, ptr, f32, f32, f32, f32 })
def("progressBar", "vk_progress_bar", void, { f32, f32, f32, ptr })
def("image", "vk_image", void, { u32, f32, f32, f32, f32, f32, f32 })
-- ids, style stack, tables, tooltips, queries
def("pushIdStr", "vk_push_id_str", void, { ptr })
def("pushIdInt", "vk_push_id_int", void, { i32 })
def("popId", "vk_pop_id", void, {})
def("pushStyleColor", "vk_push_style_color", void, { i32, f32, f32, f32, f32 })
def("popStyleColor", "vk_pop_style_color", void, { i32 })
def("beginTable", "vk_begin_table", i32, { ptr, i32, i32, f32, f32 })
def("endTable", "vk_end_table", void, {})
def("tableSetupColumn", "vk_table_setup_column", void, { ptr, i32, f32 })
def("tableSetupScrollFreeze", "vk_table_setup_scroll_freeze", void, { i32, i32 })
def("tableHeadersRow", "vk_table_headers_row", void, {})
def("tableNextRow", "vk_table_next_row", void, {})
def("tableNextColumn", "vk_table_next_column", i32, {})
def("tableSetColumnIndex", "vk_table_set_column_index", i32, { i32 })
def("setTooltip", "vk_set_tooltip", void, { ptr })
def("setItemTooltip", "vk_set_item_tooltip", void, { ptr })
def("isItemClicked", "vk_is_item_clicked", i32, { i32 })
def("isItemHovered", "vk_is_item_hovered", i32, {})
def("isItemActive", "vk_is_item_active", i32, {})
def("isAnyItemActive", "vk_is_any_item_active", i32, {})
def("isAnyWindowHovered", "vk_is_any_window_hovered", i32, {})
def("isWindowFocused", "vk_is_window_focused", i32, {})
def("contentAvailX", "vk_content_avail_x", f32, {})
def("contentAvailY", "vk_content_avail_y", f32, {})
def("showMetrics", "vk_show_metrics", void, { ptr })
def("showDemo", "vk_show_demo", void, { ptr })

local lib: any = nil
local libPath = ""
local bound: { [string]: (...any) -> any } = {}

export type OpenOptions = { library: string? }

const function candidates(options: OpenOptions): { string }
	const list: { string } = {}
	if options.library then
		table.insert(list, options.library)
		return list
	end
	const ok, fromEnv = pcall(function()
		return zune.process.env.VKUI_IMGUI_LIBRARY
	end)
	if ok and type(fromEnv) == "string" and fromEnv ~= "" then
		table.insert(list, fromEnv)
	end
	const os = string.lower(zune.platform.os)
	if os == "windows" then
		table.insert(list, "vkui_imgui.dll")
		table.insert(list, "./vkui_imgui.dll")
	elseif os == "macos" then
		table.insert(list, "libvkui_imgui.dylib")
		table.insert(list, "./libvkui_imgui.dylib")
	else
		table.insert(list, "libvkui_imgui.so")
		table.insert(list, "./libvkui_imgui.so")
	end
	return list
end

function native.isWindows(): boolean
	return string.lower(zune.platform.os) == "windows"
end

const function bind(entry: Entry): (...any) -> any
	const symbol = lib:getSymbol(entry.symbol)
	const bindFn: (Definition, any) -> (...any) -> any = ffi.fn :: any
	return bindFn(entry.definition, symbol) :: (...any) -> any
end

-- Loads the wrapper library (once) and checks it. Raises an error that lists what was tried / what is missing. Returns the path that was loaded.
function native.open(options: OpenOptions?): string
	if lib ~= nil then
		return libPath
	end
	const tried = candidates(options or {})
	local lastError: any = nil
	local opened: any = nil
	local openedPath = ""
	for _, path in tried do
		const ok, result = pcall(ffi.dlopen, path, {})
		if ok then
			opened = result
			openedPath = path
			break
		end
		lastError = result
	end
	if opened == nil then
		error(
			"imgui: could not load the vkui_imgui library. Tried: " .. table.concat(tried, ", ") .. "\nLast error: " .. tostring(lastError)
				.. "\nBuild it (ui/imgui/BUILD.md) and put vkui_imgui.dll / libvkui_imgui.so / libvkui_imgui.dylib next to your script, "
				.. "or pass { library = 'path' } / set the VKUI_IMGUI_LIBRARY environment variable.",
			3
		)
	end
	lib = opened
	libPath = openedPath

	const missing: { string } = {}
	for _, entry in FUNCTIONS do
		if lib:getSymbol(entry.symbol) == nil then
			table.insert(missing, entry.symbol)
		end
	end
	if #missing > 0 then
		table.sort(missing)
		lib = nil
		const shown = table.concat(missing, ", ", 1, math.min(#missing, 8))
		const more = if #missing > 8 then `, and {#missing - 8} more` else ""
		error(`imgui: {openedPath} is not the wrapper this Luau code needs (missing: {shown}{more}). Rebuild it from ui/imgui/wrapper/vkui_imgui.cpp.`, 3)
	end
	const version = bind(FUNCTIONS.apiVersion)() :: number
	if version ~= native.API_VERSION then
		lib = nil
		bound = {}
		error(`imgui: {openedPath} has wrapper API version {version}, this Luau code needs {native.API_VERSION}. Rebuild it from ui/imgui/wrapper/vkui_imgui.cpp.`, 3)
	end
	return openedPath
end

function native.libraryPath(): string?
	return if lib ~= nil then libPath else nil
end

-- The bound C function (see the table above).
function native.fn(name: string): (...any) -> any
	const f = bound[name]
	if f ~= nil then
		return f
	end
	if lib == nil then
		error("imgui: the library is not loaded", 2)
	end
	const entry = FUNCTIONS[name]
	if entry == nil then
		error(`imgui: no signature known for {name}`, 2)
	end
	const fnValue = bind(entry)
	bound[name] = fnValue
	return fnValue
end

-- A NUL-terminated C string at a native pointer (at most `limit` bytes, default 64)
function native.readCString(p: any, limit: number?): string
	if p == nil then
		return ""
	end
	const bytes: { string } = {}
	const max = limit or 64
	local i = 0
	while i < max do
		const b = p:readu8(i)
		if b == 0 then
			break
		end
		table.insert(bytes, string.char(b))
		i += 1
	end
	return table.concat(bytes)
end

-- The flag / enum values the library was compiled with, grouped: constants.WindowFlags.NoTitleBar, constants.Cond.FirstUseEver, ...
function native.constants(): { [string]: { [string]: number } }
	const out: { [string]: { [string]: number } } = {}
	const count = native.fn("constantCount")() :: number
	for i = 0, count - 1 do
		const full = native.readCString(native.fn("constantName")(i), 96)
		const value = native.fn("constantValue")(i) :: number
		const group, name = string.match(full, "^(%w+)%.(%w+)$")
		if group ~= nil and name ~= nil then
			local g = out[group]
			if g == nil then
				g = {}
				out[group] = g
			end
			g[name] = value
		end
	end
	return out
end

return native
