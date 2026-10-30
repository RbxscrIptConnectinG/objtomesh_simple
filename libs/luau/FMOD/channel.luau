--!strict
--[[
	fmod/channel.luau - FMOD Channel (one playing voice) and ChannelGroup (a bus: volume / pitch / mute / pause for everything routed into it).
	Both have the same control methods; the few that only exist on one of them say so.

	local channel = system:play(sound, { volume = 0.8 })
	channel:setVolume(0.5)
	channel:setPaused(true)
	channel:stop()

	A Channel handle becomes invalid when its sound ends or the voice is stolen. The methods then do nothing (setters) or return nil
	(getters) instead of raising, `channel:isPlaying()` is false and `channel:valid()` is false.

	local music = system:createGroup("music")       -- ChannelGroup
	system:play(song, { group = music })
	music:setVolume(0.4)
]]

local CFrame = require("@applibs/cframe")
local native = require("./native")
local util = require("./util")

local ChannelClass = {}
ChannelClass.__index = ChannelClass

export type ChannelData = {
	handle: any,
	kind: string, -- "Channel" | "ChannelGroup"
	prefix: string, -- "Channel_" | "ChannelGroup_"
	system: any,
	sound: any?, -- the Sound a Channel plays
}

export type Channel = typeof(setmetatable({} :: ChannelData, ChannelClass))

function ChannelClass.new(system: any, handle: any, kind: string, sound: any?): Channel
	local data: ChannelData = {
		handle = handle,
		kind = kind,
		prefix = kind .. "_",
		system = system,
		sound = sound,
	}
	return setmetatable(data, ChannelClass)
end

local STALE_CODES = { [native.RESULT.INVALID_HANDLE] = true, [native.RESULT.CHANNEL_STOLEN] = true }

-- Calls FMOD_<Channel|ChannelGroup>_<name>(handle, ...). A stale handle returns false; any other error is raised.
local function call(self: Channel, name: string, ...: any): boolean
	local code = native.call(self.prefix .. name, self.handle, ...)
	if code == 0 then
		return true
	end
	if STALE_CODES[code] then
		return false
	end
	error(`fmod: {self.prefix}{name} failed: {native.errorMessage(code)}`, 3)
end

local function readOut(self: Channel, name: string): boolean
	return call(self, name, util.scratch())
end

local function requireChannel(self: Channel, what: string)
	if self.kind ~= "Channel" then
		error(`fmod: {what} only exists for a Channel, not a ChannelGroup`, 3)
	end
end

-- True while the handle still refers to a live voice / group.
function ChannelClass.valid(self: Channel): boolean
	if self.kind == "Channel" then
		return self:isPlaying()
	end
	return true
end

-- Channel only. A paused channel counts as playing.
function ChannelClass.isPlaying(self: Channel): boolean
	requireChannel(self, "isPlaying")
	local s = util.scratch()
	s:writei32(util.OUT, 0)
	if not call(self, "IsPlaying", s) then
		return false
	end
	return s:readi32(util.OUT) ~= 0
end

function ChannelClass.stop(self: Channel)
	call(self, "Stop")
end

function ChannelClass.setVolume(self: Channel, volume: number)
	call(self, "SetVolume", volume)
end

function ChannelClass.getVolume(self: Channel): number?
	local s = util.scratch()
	if readOut(self, "GetVolume") then
		return s:readf32(util.OUT)
	end
	return nil
end

function ChannelClass.setPitch(self: Channel, pitch: number)
	call(self, "SetPitch", pitch)
end

function ChannelClass.getPitch(self: Channel): number?
	local s = util.scratch()
	if readOut(self, "GetPitch") then
		return s:readf32(util.OUT)
	end
	return nil
end

function ChannelClass.setPaused(self: Channel, paused: boolean)
	call(self, "SetPaused", if paused then 1 else 0)
end

function ChannelClass.getPaused(self: Channel): boolean?
	local s = util.scratch()
	if readOut(self, "GetPaused") then
		return s:readi32(util.OUT) ~= 0
	end
	return nil
end

function ChannelClass.pause(self: Channel)
	self:setPaused(true)
end

function ChannelClass.resume(self: Channel)
	self:setPaused(false)
end

function ChannelClass.setMute(self: Channel, mute: boolean)
	call(self, "SetMute", if mute then 1 else 0)
end

function ChannelClass.getMute(self: Channel): boolean?
	local s = util.scratch()
	if readOut(self, "GetMute") then
		return s:readi32(util.OUT) ~= 0
	end
	return nil
end

-- -1 (left) .. 1 (right) for 2D sounds.
function ChannelClass.setPan(self: Channel, pan: number)
	call(self, "SetPan", pan)
end

-- Position and velocity in world units (the units of System's distanceFactor). Needs a sound created with `spatial = true`.
function ChannelClass.set3DAttributes(self: Channel, position: vector, velocity: vector?)
	local s = util.scratch()
	util.writeVector(s, util.POS, position)
	util.writeVector(s, util.VEL, velocity or vector.zero)
	call(self, "Set3DAttributes", s:offset(util.POS), s:offset(util.VEL))
end

-- Same with a CFrame (only its Position is used).
function ChannelClass.setCFrame(self: Channel, cframe: CFrame.CFrame, velocity: vector?)
	self:set3DAttributes(cframe.Position, velocity)
end

function ChannelClass.set3DMinMaxDistance(self: Channel, minDistance: number, maxDistance: number)
	call(self, "Set3DMinMaxDistance", minDistance, maxDistance)
end

-- 0..1: how much of the sound is spatialised (1 = fully 3D).
function ChannelClass.set3DLevel(self: Channel, level: number)
	call(self, "Set3DLevel", level)
end

-- Channel only. true = loop forever, false = play once, a number = that many extra repeats.
function ChannelClass.setLoop(self: Channel, loop: boolean | number)
	requireChannel(self, "setLoop")
	local count = if type(loop) == "number" then loop elseif loop then -1 else 0
	local s = util.scratch()
	local modeBits = if count == 0 then native.MODE.LOOP_OFF else native.MODE.LOOP_NORMAL
	if call(self, "GetMode", s) then
		local mode = bit32.band(s:readu32(util.OUT), bit32.bnot(7))
		call(self, "SetMode", bit32.bor(mode, modeBits))
		call(self, "SetLoopCount", count)
	end
end

-- Channel only, in milliseconds.
function ChannelClass.setPosition(self: Channel, milliseconds: number)
	requireChannel(self, "setPosition")
	call(self, "SetPosition", math.max(0, math.floor(milliseconds)), native.TIMEUNIT.MS)
end

function ChannelClass.getPosition(self: Channel): number?
	requireChannel(self, "getPosition")
	local s = util.scratch()
	if call(self, "GetPosition", s, native.TIMEUNIT.MS) then
		return s:readu32(util.OUT)
	end
	return nil
end

-- Channel only: 0 = most important .. 256 = least (which voices survive when there are more sounds than channels).
function ChannelClass.setPriority(self: Channel, priority: number)
	requireChannel(self, "setPriority")
	call(self, "SetPriority", priority)
end

-- Channel only: route this voice into another group.
function ChannelClass.setGroup(self: Channel, group: Channel)
	requireChannel(self, "setGroup")
	call(self, "SetChannelGroup", group.handle)
end

-- ChannelGroup only: `child` (a group) feeds into this one.
function ChannelClass.addGroup(self: Channel, child: Channel)
	if self.kind ~= "ChannelGroup" then
		error("fmod: addGroup only exists for a ChannelGroup", 2)
	end
	local s = util.scratch()
	native.check("ChannelGroup_AddGroup", self.handle, child.handle, 1, s)
end

-- ChannelGroup only. The master group cannot be released.
function ChannelClass.release(self: Channel)
	if self.kind ~= "ChannelGroup" then
		error("fmod: release only exists for a ChannelGroup", 2)
	end
	call(self, "Release")
end

return ChannelClass
