--!nonstrict
--[[
	fmod/react.luau - React hooks for the fmod addon (kept apart from fmod/init.luau because it needs the React renderer).

	const fmodReact = require("@libs/luau/framework/fmod/react")
	const reactvkui = require("@libs/luau/framework/react")
	const React, e = reactvkui.React, reactvkui.e

	const system = fmod.new(); system:attach(app)
	reactvkui.run(app, e(fmodReact.FmodProvider, { system = system }, e(Menu)))

	const function Menu()
		const click = fmodReact.useSound("click.wav")                       -- loaded once, released on unmount
		const play = fmodReact.usePlay("hover.wav", { volume = 0.4 })       -- function(overrides?) -> Channel
		return e("Button", { text = "Play", onClick = function() click:play() end, onHover = function() play() end })
	end

	FmodProvider   <FmodProvider system=...> makes the system available to the tree below it
	useFmod()      the fmod System (raises a clear error outside a FmodProvider)
	useSound(source, options)   a Sound for a file path (or buffer); loaded on the first render, released when the component unmounts
	usePlay(source, playOptions) a function that plays the sound (loaded with useSound); returns the Channel
]]

const React = require("@pkgs/React")

const M = {}

const FmodContext = React.createContext(nil)
M.FmodContext = FmodContext

function M.FmodProvider(props: any)
	return React.createElement(FmodContext.Provider, { value = props.system }, props.children)
end

function M.useFmod(): any
	const system = React.useContext(FmodContext)
	if system == nil then
		error("fmod/react: no FMOD system in this tree - wrap it in <FmodProvider system=fmod.new()>", 2)
	end
	return system
end

-- options: fmod SoundOptions (stream, loop, spatial, ...). The sound is reloaded when `source` changes.
function M.useSound(source: any, options: any?): any
	const system = M.useFmod()
	const sound = React.useMemo(function()
		return system:loadSound(source, options)
	end, { system, source })
	React.useEffect(function()
		return function()
			sound:release()
		end
	end, { sound })
	return sound
end

-- Returns play(overrides?) -> Channel. `playOptions` are the defaults, `overrides` are merged over them for that call.
function M.usePlay(source: any, playOptions: any?, soundOptions: any?): (any?) -> any
	const system = M.useFmod()
	const sound = M.useSound(source, soundOptions)
	const defaults = React.useRef(playOptions)
	defaults.current = playOptions
	return React.useCallback(function(overrides: any?)
		const merged = table.clone(defaults.current or {})
		if overrides then
			for key, value in overrides do
				merged[key] = value
			end
		end
		return system:play(sound, merged)
	end, { system, sound })
end

return M
