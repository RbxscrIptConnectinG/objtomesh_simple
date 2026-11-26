--!strict
--[[
	fmod/sound.luau - a loaded FMOD Sound (a sample held in memory, or a stream read from disk while it plays).

	const click = system:loadSound("click.wav")                          -- sample
	const music = system:loadSound("song.ogg", { stream = true, loop = true })
	const boom  = system:loadSound("boom.wav", { spatial = true, minDistance = 1, maxDistance = 40 })
	click:play()                                                         -- = system:play(click)
	click:release()                                                      -- optional: system:close() releases everything

	Sounds can also come from memory: system:loadSound(buffer, ...) (a whole file's bytes, e.g. from zune.fs.readFileSync(path, true)).
]]

const native = require("./native")
const util = require("./util")

const SoundClass = {}
SoundClass.__index = SoundClass

export type SoundData = {
	handle: any,
	system: any,
	name: string,
	stream: boolean,
	released: boolean,
	memory: any?, -- native copy of the file for sounds loaded from a buffer (kept alive for streams)
}

export type Sound = typeof(setmetatable({} :: SoundData, SoundClass))

function SoundClass.new(system: any, handle: any, name: string, stream: boolean, memory: any?): Sound
	const data: SoundData = {
		handle = handle,
		system = system,
		name = name,
		stream = stream,
		released = false,
		memory = memory,
	}
	return setmetatable(data, SoundClass)
end

-- Frees the sound. Channels still playing it stop.
function SoundClass.release(self: Sound)
	if self.released then
		return
	end
	self.released = true
	native.call("Sound_Release", self.handle)
	if self.memory ~= nil then
		zune.ffi.free(self.memory)
		self.memory = nil
	end
	self.system:_forgetSound(self)
end

-- Plays it: see System:play for the options. Returns the Channel.
function SoundClass.play(self: Sound, options: any?): any
	return self.system:play(self, options)
end

-- Length in milliseconds (or another native.TIMEUNIT).
function SoundClass.getLength(self: Sound, unit: number?): number
	const s = util.scratch()
	native.check("Sound_GetLength", self.handle, s, unit or native.TIMEUNIT.MS)
	return s:readu32(util.OUT)
end

-- true / false = loop forever / once; a number = that many extra repeats. Affects the channels played after this call.
function SoundClass.setLoop(self: Sound, loop: boolean | number)
	const count = if type(loop) == "number" then loop elseif loop then -1 else 0
	const s = util.scratch()
	native.check("Sound_GetMode", self.handle, s)
	local mode = bit32.band(s:readu32(util.OUT), bit32.bnot(7))
	mode = bit32.bor(mode, if count == 0 then native.MODE.LOOP_OFF else native.MODE.LOOP_NORMAL)
	native.check("Sound_SetMode", self.handle, mode)
	native.check("Sound_SetLoopCount", self.handle, count)
end

-- Distances for a spatial sound: full volume inside `minDistance`, silent beyond `maxDistance` (with linear rolloff).
function SoundClass.set3DMinMaxDistance(self: Sound, minDistance: number, maxDistance: number)
	native.check("Sound_Set3DMinMaxDistance", self.handle, minDistance, maxDistance)
end

-- FMOD_MODE flags of the sound.
function SoundClass.getMode(self: Sound): number
	const s = util.scratch()
	native.check("Sound_GetMode", self.handle, s)
	return s:readu32(util.OUT)
end

-- channels, bits per sample (0 for compressed formats)
function SoundClass.getFormat(self: Sound): (number?, number?)
	const s = util.scratch()
	native.check("Sound_GetFormat", self.handle, s:offset(util.OUT), s:offset(util.OUT2), s:offset(util.OUT3), s:offset(util.OUT4))
	return s:readi32(util.OUT3), s:readi32(util.OUT4)
end

return SoundClass
