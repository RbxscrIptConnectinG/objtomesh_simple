--!nonstrict
--[[
	ReactVkuiContext - gives components access to the app's renderer / gui, like reflex's ReflexProvider + useProducer.

	local renderer = ReactVkui.useRenderer()          -- inside any component
	local model = React.useMemo(function() return renderer:createModel(...) end, { renderer })

	mount() / run() wrap your element in <RendererProvider> for you. For a root you create yourself:
	ReactVkui.createRoot(widget):render(e(ReactVkui.RendererProvider, { renderer = renderer, gui = gui }, tree))
]]

local React = require("@pkgs/React")

local VkuiContext = React.createContext(nil)

-- props: renderer, gui (optional), children
local function RendererProvider(props)
	-- one stable value per renderer / gui pair, so consumers only re-render when those change
	local value = React.useMemo(function()
		return { app = props.app }
	end, { props.app })
	return React.createElement(VkuiContext.Provider, { value = value }, props.children)
end

-- The Renderer of the app this component tree was mounted into.
local function useRenderer()
	local value = React.useContext(VkuiContext)
	if value == nil or value.app.renderer == nil then
		error(
			"ReactVkui.useRenderer(): no renderer in this tree - mount it with ReactVkui.mount / ReactVkui.run "
				.. "(for a plain widget target pass { renderer = app.renderer }), or wrap it in <RendererProvider renderer=...>",
			2
		)
	end
	return value.app.renderer
end

-- The GUI object of the app (nil if none was provided).
local function useGui()
	local value = React.useContext(VkuiContext)
	if value == nil then
		error(
			"ReactVkui.useGui(): no GUI in this tree - mount it with ReactVkui.mount / ReactVkui.run or wrap it in <RendererProvider>",
			2
		)
	end
	return value.app.gui
end

local function useApp()
	local value = React.useContext(VkuiContext)
	if value == nil then
		error(
			"ReactVkui.useGui(): no GUI in this tree - mount it with ReactVkui.mount / ReactVkui.run or wrap it in <RendererProvider>",
			2
		)
	end
	return value.app
end

-- Runs `callback(dt, time)` once per rendered frame and returns what it returned last (`initial` until the first frame, so the first
-- render of the component sees `initial`). The component re-renders only on frames where the returned value changed (compared
-- with ==), so return numbers / strings / booleans (or a table you reuse) - a fresh table every frame re-renders every frame.
-- The callback may be a new closure on every render (the latest one is used), it is NOT restarted by re-renders; it is
-- disconnected when the component unmounts. For values that change every frame without re-rendering, write to a binding instead:
--   local yaw, setYaw = React.useBinding(0);  reactvkui.onRender(function(dt) setYaw(os.clock()) end);  e("ModelView", { yaw = yaw })
-- Needs a renderer/gui in the tree (like useRenderer): mount it with mount / run.
local function onRender(callback: (number, number) -> ...any, initial: any?): any
	useRenderer() -- required: raises the "no renderer in this tree" error outside a mounted tree
	local gui = useGui()
	if gui == nil or gui.onRender == nil then
		error(
			"ReactVkui.onRender(): no GUI in this tree - mount it with ReactVkui.mount / ReactVkui.run or pass { gui = app.gui }",
			2
		)
	end
	local latest = React.useRef(callback)
	latest.current = callback
	local last = React.useRef(initial)
	local value, setValue = React.useState(initial)
	React.useEffect(function()
		return gui:onRender(function(dt: number, time: number)
			local output = latest.current(dt, time)
			if output ~= last.current then
				last.current = output
				setValue(function()
					return output
				end)
			end
		end)
	end, { gui })
	return value
end

-- element -> element wrapped in the provider (unchanged when there is neither a renderer nor a gui)
local function wrap(element, app)
	if app == nil then
		return element
	end
	return React.createElement(RendererProvider, { app = app }, element)
end

return {
	VkuiContext = VkuiContext,
	RendererProvider = RendererProvider,
	useRenderer = useRenderer,
	useGui = useGui,
	useApp = useApp,
	onRender = onRender,
	wrap = wrap,
}
