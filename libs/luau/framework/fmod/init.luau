--!strict
--[[
	fmod (folder, init.luau) - FMOD Core API 2.04 for vkui, through zune.ffi.

	const fmod = require("@libs/luau/framework/fmod")

	const app = ui.createApp({ ... })
	const system = fmod.new()                           -- see fmod/system.luau for the options
	system:attach(app)                                  -- update every frame; disconnects on system:close()

	const click = system:loadSound("click.wav")
	ui.Button({ text = "Play", onClick = function() click:play({ volume = 0.8 }) end })

	app:run(...)
	system:close()

	With React: require("@libs/luau/framework/fmod/react") -> FmodProvider, useFmod, useSound (see fmod/react.luau).

	Modules (children of this folder; this file requires them with "@self/..."):
		native.luau   raw C API: library loading, function table, constants (MODE, INIT, TIMEUNIT, ...), error names
		system.luau   System: new / update / attach / loadSound / play / listener / groups / close
		sound.luau    Sound: play / release / getLength / setLoop / set3DMinMaxDistance
		channel.luau  Channel + ChannelGroup: volume, pitch, pause, mute, pan, 3D attributes, loop, position
		util.luau     scratch memory + FFI helpers
		react.luau    React hooks (separate: it needs ../react)

	FMOD itself is not included (download the SDK from fmod.com): put fmod.dll / libfmod.so / libfmod.dylib next to your script.
	Written from the FMOD Engine 2.04 manual; untested against the real library.
]]

const Channel = require("@self/channel")
const Sound = require("@self/sound")
const System = require("@self/system")
const native = require("@self/native")

export type System = System.System
export type SystemOptions = System.SystemOptions
export type SoundOptions = System.SoundOptions
export type PlayOptions = System.PlayOptions
export type Sound = Sound.Sound
export type Channel = Channel.Channel

const module = {
	new = System.new,
	System = System,
	Sound = Sound,
	Channel = Channel,
	native = native,
	MODE = native.MODE,
	INIT = native.INIT,
	TIMEUNIT = native.TIMEUNIT,
	SPEAKERMODE = native.SPEAKERMODE,
	OUTPUT = native.OUTPUT,
	DEBUG = native.DEBUG,
}

return module
