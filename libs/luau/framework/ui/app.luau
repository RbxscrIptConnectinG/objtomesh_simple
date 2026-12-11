--[[
	ui/app.luau - ui.createApp: window + renderer + gui + main loop.
]]

const glfw = require("./window/glfw")
const Renderer = require("../renderer")
const windowtheme = require("./window/theme")
const livetimer = require("./window/livetimer")
const WINDOW = require("../configs/window")

const newGui = require("./gui").new

--------------------------------------------------------------------------
-- App helper: window + renderer + gui + main loop
--------------------------------------------------------------------------

const App = {}
App.__index = App

export type AppOptions = {
	width: number?,
	height: number?,
	title: string?,
	resizable: boolean?,
	glfwPath: string?,
	renderer: any?,
	renderAPI: ("vulkan" | "openGL")?, -- the graphics API, default "vulkan". "openGL" = the OpenGL backend (renderer/gl) for machines without Vulkan: needs OpenGL 3.3 core, GLSL shaders (no shaderc), see renderer/gl/init.luau
	glVersion: { number }?, -- renderAPI = "openGL": the context version { major, minor } to ask for (default { 3, 3 }); a newer one changes only the GLSL version the shaders are compiled with
	font: any?, -- default font: path to a .ttf/.otf file, a buffer holding one, or a font object
	-- shaders: "folder"                                  folder with ui.vert ui.frag model.vert model.frag model_dither.frag
	--          { libraryPath = "shaderc_shared.dll",     where the shaderc library is (optional, searched automatically otherwise)
	--            shaders = "folder" | { modelFrag = "my/water.frag", ... } }   (optional; default: "libs/luau/framework/renderer/shaders")
	shaders: any?,
	embedMode: boolean?, -- true = shaders are embedded in the executable: nothing is read from a shader folder and no .spv file is written; give every shader as a buffer in `shadersBuffers`
	shadersBuffers: { [string]: any }?, -- embedMode: { uiVert = fs.EmbedFile("ui.vert"), ..., ["material.glsl"] = fs.EmbedFile("material.glsl") } (see renderer/core.luau for the full list); each buffer is GLSL text or SPIR-V
	effectDir: string?, -- extra folder searched for effect shader files (`shaders` / `viewShaders` props); "libs/luau/framework/renderer/shaders/effects" is always searched
	ZIndexBehavior: string?, -- "Sibling" (default) or "Global"; can be changed later via app.root.ZIndexBehavior
	transparent: boolean?, -- see-through window where nothing is drawn (alpha 0 clear colour, premultiplied present); falls back to opaque with a warning when the driver can't (app.renderer.transparentActive tells)
	debug: any?, -- true | { library = "vkui_imgui.dll", key = 292 (F3), visible = false, fontPath = ..., fontSize = ..., iniFile = ..., scale = ... }: Dear ImGui debugging overlay, see imgui/debug.luau; app.debug
	decorated: boolean?, -- false = no title bar / border
	floating: boolean?, -- always on top
	mousePassthrough: boolean?, -- clicks fall through the window
	constantUpdate: boolean?, -- true = keep drawing (and calling the step function) while the window is being resized or dragged; see App:run. Default false. Can be changed later with app.constantUpdate
	windowTheme: any?, -- colours of the native window frame, see ui/window/theme.luau: { dark = "auto", caption = "accent", ... }; it follows the user's Windows theme while the app runs (Windows only)
}

-- `framework` is the ui module (see init.luau): the renderer proxy hands it out as `renderer.UIFW`.
const function createApp(framework: any, opts: AppOptions?)
	const o: AppOptions = opts or {}
	const renderAPI: string = o.renderAPI or (if o.renderer ~= nil then o.renderer.renderAPI else nil) or "vulkan"
	if renderAPI ~= "vulkan" and renderAPI ~= "openGL" then
		error(`createApp: renderAPI must be "vulkan" or "openGL" (got {tostring(renderAPI)})`, 2)
	end
	glfw.init(o.glfwPath)
	const window, err = glfw.createWindow(o.width or WINDOW.width, o.height or WINDOW.height, o.title or WINDOW.title, {
		noApi = renderAPI ~= "openGL",
		glVersion = if renderAPI == "openGL" then (o.glVersion or { 3, 3 }) else nil,
		resizable = o.resizable,
		visible = if o.transparent then false else nil,
		transparent = o.transparent,
		decorated = o.decorated,
		floating = o.floating,
		mousePassthrough = o.mousePassthrough,
	})
	if not window then
		glfw.terminate()
		error(err)
	end
	if o.transparent then
		-- set up while the window is still hidden: DWM keeps a surface behind the swapchain, and anything shown before the transparency
		-- was configured stays there as a white background until the window is resized
		windowtheme.makeTransparent(window)
	end
	-- the shaders option is handed to the renderer as is (it sets up the shader loader itself)
	const rendererOptions: { [string]: any } = {}
	if o.renderer then
		for k, v in o.renderer do
			rendererOptions[k] = v
		end
	end
	if o.shaders ~= nil then
		rendererOptions.shaders = o.shaders
	end
	if o.effectDir ~= nil then
		rendererOptions.effectDir = o.effectDir
	end
	if o.embedMode ~= nil then
		rendererOptions.embedMode = o.embedMode
	end
	if o.shadersBuffers ~= nil then
		rendererOptions.shadersBuffers = o.shadersBuffers
	end
	if o.transparent then
		rendererOptions.transparent = true
	end
	rendererOptions.renderAPI = renderAPI
	if renderAPI == "openGL" then
		rendererOptions.glVersion = o.glVersion or rendererOptions.glVersion or { 3, 3 }
	end
	const ok, renderer = pcall(Renderer.new, glfw, window, rendererOptions)
	if not ok then
		window:destroy()
		glfw.terminate()
		error(renderer, 0)
	end
	-- The app hands out a thin proxy of the renderer: everything is forwarded to the real renderer (reads and writes), and
	-- `UIFW` is the ui module, so code that only has the renderer (React components, helpers in other modules) can create widgets
	-- without requiring ui itself: renderer.UIFW.Frame({ ... }), and ReactVkui looks element kinds up there.
	const proxy: any = setmetatable({}, {
		__index = function(_, key)
			if key == "UIFW" then
				return framework
			end
			return renderer[key]
		end,
		__newindex = function(_, key, value)
			renderer[key] = value
		end,
	})
	const gui = newGui(window, proxy)
	if o.transparent then
		window:show()
	end
	if o.ZIndexBehavior then
		gui.root.ZIndexBehavior = o.ZIndexBehavior
	end
	if o.windowTheme ~= nil then
		const tick = windowtheme.follow(window, o.windowTheme)
		gui:onRender(function(dt)
			tick(dt)
		end)
	end
	if o.font then
		const okFont, fontErr = pcall(gui.setDefaultFont, gui, o.font)
		if not okFont then
			proxy:destroy()
			window:destroy()
			glfw.terminate()
			error(fontErr, 0)
		end
	end
	const app = setmetatable({
		glfw = glfw,
		window = window,
		renderer = proxy,
		gui = gui,
		root = gui.root,
		constantUpdate = o.constantUpdate == true,
	}, App)
	if o.debug ~= nil and o.debug ~= false then
		-- Dear ImGui debugging overlay (F3), see ui/imgui/debug.luau; needs the vkui_imgui library (ui/imgui/BUILD.md). A failure is reported, the app keeps running.
		const okDebug, debugOrErr = pcall(function()
			const debugOverlay = require("./imgui/debug")
			return debugOverlay.attach(gui, window, proxy, if type(o.debug) == "table" then o.debug else {})
		end)
		if okDebug then
			app.debug = debugOrErr
		else
			warn("vkui: the debug overlay could not start: " .. tostring(debugOrErr))
		end
	end
	return app
end

-- step(dt) runs once per frame before the UI is laid out; use it to mutate widgets.
-- By default each frame yields to Zune's scheduler with zune.task.wait() so timers/network keep running;
-- pass { yield = false } to disable or { yield = fn } to use your own.
-- constantUpdate (createApp option / app.constantUpdate): on Windows the OS runs its own loop while the user holds the title bar or a
-- border (moving / resizing), and glfw.pollEvents() does not return until it is released, so the main loop would freeze. With
-- constantUpdate frames are also drawn from inside that loop: from the resize / repaint events and from a short Windows timer
-- (ui/window/livetimer.luau) that keeps ticking while the mouse is held still or the window is dragged. step is called for those
-- frames too, and it (like anything the frame runs) must not yield; the scheduler (timers, network, task.wait) is paused until
-- the mouse is released.
function App:run(step: ((dt: number) -> ())?, opts: { yield: any? }?)
	const yieldFn = if opts and opts.yield ~= nil then opts.yield else zune.task.wait
	local last = glfw.getTime()
	local lastDraw = -1.0
	local inFrame = false
	local pendingError: any = nil -- error thrown by a frame inside pollEvents (callbacks must not throw), rethrown from the loop

	-- One frame: step -> beginFrame -> update + draw -> endFrame. false = nothing was drawn (minimized / swapchain being rebuilt).
	const function frame(): boolean
		inFrame = true
		const now = glfw.getTime()
		const dt = now - last
		last = now
		if step then
			step(dt)
		end
		-- beginFrame can answer false because the swapchain was out of date at that moment (the size changed again); with nothing
		-- drawn the window would keep showing a stale or empty picture until the next event, so try again right away
		local drawn = self.renderer:beginFrame()
		local tries = 1
		while not drawn and tries < 3 and (self.window:getFramebufferSize() or 0) > 0 do
			drawn = self.renderer:beginFrame()
			tries += 1
		end
		if drawn then
			self.gui:update(dt)
			self.gui:draw()
			self.renderer:endFrame()
		end
		inFrame = false
		lastDraw = glfw.getTime()
		return drawn
	end

	-- Frames drawn from inside glfw.pollEvents() (the OS move / resize loop). "size" always draws; a repaint or a timer tick is skipped
	-- when a frame was drawn a moment ago (a size change is followed by a repaint; in the normal loop the main frames are the fresh ones).
	const function live(kind: string)
		if not self.constantUpdate or inFrame then
			return
		end
		const since = glfw.getTime() - lastDraw
		if (kind == "repaint" and since < 0.02) or (kind == "timer" and since < 0.012) then
			return
		end
		const ok, err = pcall(frame)
		if not ok then
			inFrame = false
			if pendingError == nil then
				pendingError = err
			end
		end
	end
	const unlisten: { () -> () } = {
		self.window:connect("framebufferSize", function()
			live("size")
		end),
		self.window:connect("refresh", function()
			live("repaint")
		end),
	}
	const stopTimer = livetimer.start(self.window, 8, function()
		live("timer")
	end)
	if stopTimer then
		table.insert(unlisten, stopTimer)
	end

	const function cleanup()
		for _, off in unlisten do
			off()
		end
	end

	while not self.window:shouldClose() do
		glfw.pollEvents()
		if pendingError ~= nil then
			cleanup()
			error(pendingError, 0)
		end
		if not frame() then
			glfw.waitEvents(0.05) -- minimized or swapchain being rebuilt
		end
		if yieldFn then
			yieldFn()
		end
	end
	cleanup()
end

-- Mouse position in the window as a vector, (0, 0) = top-left (see GUI:getMousePosition).
function App:getMousePosition(): vector
	return self.gui:getMousePosition()
end

-- Window drawing-area size as a vector in pixels (see GUI:getSize); getWindowSize is the OS size in screen coordinates.
function App:getSize(): vector
	return self.gui:getSize()
end

function App:getWindowSize(): vector
	return self.gui:getWindowSize()
end

function App:isMouseInWindow(): boolean
	return self.gui:isMouseInWindow()
end

function App:destroy()
	self.renderer:destroy()
	self.window:destroy()
	glfw.terminate()
end

return {
	App = App,
	createApp = createApp,
}
