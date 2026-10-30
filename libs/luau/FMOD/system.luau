--!strict
--[[
	fmod/system.luau - the FMOD System: the audio engine of the app.

	local fmod = require("./fmod")
	local system = fmod.new({ maxChannels = 128 })       -- loads fmod.dll / libfmod.so, creates + initialises the system
	system:attach(app)                                    -- calls system:update() every frame (GUI:onRender); returns a disconnect function

	local click = system:loadSound("click.wav")
	system:play(click, { volume = 0.7 })
	system:play("music.ogg", { loop = true })             -- a path: loaded once, cached (as a stream when options.stream)

	system:close()                                        -- releases every sound and the engine (call it when the app ends)

	Options of fmod.new (all optional):
		library       path of fmod.dll / libfmod.so / libfmod.dylib (default: next to your script, or $FMOD_LIBRARY)
		logging       true = load the "L" library (fmodL.dll ...), which prints FMOD's debug log
		version       the FMOD header version the library must match: "2.04.01", or the number 0x00020401. Default: tries 2.04.00 .. 2.04.1F,
		              so any 2.04 library works. (FMOD refuses a library whose version differs from the one the caller was built with.)
		maxChannels   virtual channels (default 128)
		flags         FMOD_INITFLAGS (default INIT._3D_RIGHTHANDED: +X right, +Y up, -Z forward, like CFrame / scene)
		leftHanded    true = FMOD's default left-handed 3D system instead (no _3D_RIGHTHANDED flag)
		sampleRate, speakerMode, softwareChannels, dspBufferLength + dspBufferCount, output (native.OUTPUT.*), driver   (applied before init)
		distanceFactor (units per metre, default 1), dopplerScale (1), rolloffScale (1)
		listeners     number of 3D listeners (default 1)
		debugLevel    native.DEBUG flags for FMOD's log (only with logging = true), e.g. native.DEBUG.ERROR + native.DEBUG.WARNING

	3D sound: create the sound with { spatial = true }, then
		system:setListener(camera.cframe)                         -- once, or every frame
		system:followListener(world)                              -- a scene World / Camera / Model / function: updated for you in update() incl. doppler velocity
		system:play(boom, { position = vector.create(4, 0, -2) })
		system:play(engine, { track = shipModel, loop = true })   -- the channel follows shipModel.cframe until it stops
]]

local CFrame = require("@applibs/cframe")
local Channel = require("./channel")
local Sound = require("./sound")
local native = require("./native")
local util = require("./util")

local SystemClass = {}
SystemClass.__index = SystemClass

export type Trackable = any -- a scene Model / any table with `.cframe`, a CFrame, a vector, or a function returning one of them

type TrackEntry = {
	channel: Channel.Channel,
	source: Trackable,
	last: vector?,
}

type ListenerEntry = {
	source: Trackable,
	index: number,
	last: vector?,
}

export type SystemData = {
	handle: any,
	master: Channel.Channel,
	version: number, -- FMOD_VERSION of the library, e.g. 0x00020400
	versionText: string, -- "2.04.00"
	libraryPath: string,
	closed: boolean,
	_sounds: { Sound.Sound },
	_cache: { [string]: Sound.Sound },
	_tracked: { TrackEntry },
	_listeners: { ListenerEntry },
	_detach: (() -> ())?,
	_clock: number,
}

export type System = typeof(setmetatable({} :: SystemData, SystemClass))

export type SystemOptions = {
	library: string?,
	logging: boolean?,
	version: (string | number)?,
	maxChannels: number?,
	flags: number?,
	leftHanded: boolean?,
	sampleRate: number?,
	speakerMode: number?,
	softwareChannels: number?,
	dspBufferLength: number?,
	dspBufferCount: number?,
	output: number?,
	driver: number?,
	distanceFactor: number?,
	dopplerScale: number?,
	rolloffScale: number?,
	listeners: number?,
	debugLevel: number?,
}

export type SoundOptions = {
	stream: boolean?, -- read from disk while playing (music); default: decode into memory (effects)
	loop: (boolean | number)?,
	spatial: boolean?, -- a 3D sound (position, distance attenuation, doppler); default 2D
	minDistance: number?,
	maxDistance: number?,
	mode: number?, -- extra FMOD_MODE flags OR-ed in
	name: string?,
}

export type PlayOptions = {
	paused: boolean?,
	volume: number?,
	pitch: number?,
	mute: boolean?,
	loop: (boolean | number)?,
	group: Channel.Channel?, -- a ChannelGroup
	position: vector?,
	velocity: vector?,
	cframe: CFrame.CFrame?, -- shortcut for position
	track: Trackable?,
	minDistance: number?,
	maxDistance: number?,
	stream: boolean?, -- only when playing a path that is not loaded yet
	spatial: boolean?, -- same
}

--------------------------------------------------------------------------
-- Creation
--------------------------------------------------------------------------

local function parseVersion(version: string | number): number
	if type(version) == "number" then
		return version
	end
	local a, b, c = string.match(version, "^(%d+)%.(%d+)%.?(%d*)$")
	if a == nil or b == nil then
		error(`fmod: bad version "{version}" (expected "2.04.00")`, 3)
	end
	local patch = if c == nil or c == "" then 0 else tonumber(c, 16) or 0
	return bit32.bor(bit32.lshift(tonumber(a) or 2, 16), bit32.lshift(tonumber(b, 16) or 0, 8), patch)
end

local function formatVersion(n: number): string
	return string.format("%d.%02x.%02x", bit32.rshift(n, 16), bit32.band(bit32.rshift(n, 8), 0xFF), bit32.band(n, 0xFF))
end

local function createHandle(version: (string | number)?): (any, number)
	local s = util.scratch()
	local candidates: { number } = {}
	if version ~= nil then
		table.insert(candidates, parseVersion(version))
	else
		for patch = 0, 0x1F do
			table.insert(candidates, 0x00020400 + patch)
		end
	end
	local lastCode = 0
	for _, header in candidates do
		s:writeu64(util.OUT, buffer.create(8))
		local code = native.call("System_Create", s, header)
		if code == 0 then
			return s:readptr(util.OUT), header
		end
		lastCode = code
		if code ~= native.RESULT.HEADER_MISMATCH and code ~= native.RESULT.VERSION then
			break
		end
	end
	error(
		`fmod: FMOD_System_Create failed: {native.errorMessage(lastCode)}\n`
			.. `Tried header versions {formatVersion(candidates[1] or 0)}..{formatVersion(candidates[#candidates] or 0)}. `
			.. 'Pass the exact version of your SDK, e.g. fmod.new({ version = "2.04.00" }).',
		3
	)
end

function SystemClass.new(options: SystemOptions?): System
	local o: SystemOptions = options or {}
	native.open({ library = o.library, logging = o.logging })
	local s = util.scratch()

	if o.logging and o.debugLevel ~= nil then
		native.call("Debug_Initialize", o.debugLevel, native.DEBUG_MODE.TTY, zune.ffi.null, zune.ffi.null) -- only logs with the L library
	end

	local handle, header = createHandle(o.version)
	local function check(name: string, ...: any)
		local code = native.call(name, ...)
		if code ~= 0 then
			native.call("System_Release", handle)
			error(`fmod: {name} failed: {native.errorMessage(code)}`, 3)
		end
	end

	-- setup calls that must come before init
	if o.output ~= nil then
		check("System_SetOutput", handle, o.output)
	end
	if o.driver ~= nil then
		check("System_SetDriver", handle, o.driver)
	end
	if o.softwareChannels ~= nil then
		check("System_SetSoftwareChannels", handle, o.softwareChannels)
	end
	if o.sampleRate ~= nil or o.speakerMode ~= nil then
		check("System_SetSoftwareFormat", handle, o.sampleRate or 48000, o.speakerMode or native.SPEAKERMODE.DEFAULT, 0)
	end
	if o.dspBufferLength ~= nil then
		check("System_SetDSPBufferSize", handle, o.dspBufferLength, o.dspBufferCount or 4)
	end

	local flags = o.flags or (if o.leftHanded then native.INIT.NORMAL else native.INIT._3D_RIGHTHANDED)
	check("System_Init", handle, o.maxChannels or 128, flags, zune.ffi.null)

	if o.distanceFactor ~= nil or o.dopplerScale ~= nil or o.rolloffScale ~= nil then
		check("System_Set3DSettings", handle, o.dopplerScale or 1, o.distanceFactor or 1, o.rolloffScale or 1)
	end
	if o.listeners ~= nil and o.listeners > 1 then
		check("System_Set3DNumListeners", handle, o.listeners)
	end

	-- the real version of the library (the header number only has to match it)
	local version = header
	if native.call("System_GetVersion", handle, s:offset(util.OUT), s:offset(util.OUT2)) == 0 then
		version = s:readu32(util.OUT)
	end

	check("System_GetMasterChannelGroup", handle, s)
	local masterHandle = s:readptr(util.OUT)

	local data: SystemData = {
		handle = handle,
		master = nil :: any,
		version = version,
		versionText = formatVersion(version),
		libraryPath = native.libraryPath() or "",
		closed = false,
		_sounds = {},
		_cache = {},
		_tracked = {},
		_listeners = {},
		_detach = nil,
		_clock = os.clock(),
	}
	local self = setmetatable(data, SystemClass)
	self.master = Channel.new(self, masterHandle, "ChannelGroup", nil)
	return self
end

local function alive(self: System)
	if self.closed then
		error("fmod: the system was closed", 3)
	end
end

--------------------------------------------------------------------------
-- Frame update
--------------------------------------------------------------------------

local function resolveCFrame(source: any): CFrame.CFrame?
	local value = source
	if type(value) == "function" then
		value = value()
	end
	if CFrame.isCFrame(value) then
		return value :: CFrame.CFrame
	elseif typeof(value) == "vector" then
		return CFrame.new(value :: vector)
	elseif type(value) == "table" then
		local t = value :: { [string]: any }
		if t.camera ~= nil then
			return resolveCFrame((t.camera :: any).cframe) -- a scene World
		elseif t.cframe ~= nil then
			return resolveCFrame(t.cframe) -- a Camera / Model / anything with a cframe
		end
	end
	return nil
end

local function velocityOf(position: vector, last: vector?, dt: number): vector
	if last == nil or dt <= 1e-5 then
		return vector.zero
	end
	return (position - last) / dt
end

-- Call once per frame (system:attach(app) does it for you). dt is optional (measured with os.clock when omitted).
-- Moves tracked channels and followed listeners, then runs FMOD_System_Update.
function SystemClass.update(self: System, dt: number?)
	if self.closed then
		return
	end
	local now = os.clock()
	local step = dt or (now - self._clock)
	self._clock = now

	for _, entry in self._listeners do
		local cf = resolveCFrame(entry.source)
		if cf ~= nil then
			local velocity = velocityOf(cf.Position, entry.last, step)
			entry.last = cf.Position
			self:setListener(cf, velocity, entry.index)
		end
	end

	local tracked = self._tracked
	local i = 1
	while i <= #tracked do
		local entry = tracked[i]
		local cf = resolveCFrame(entry.source)
		if cf ~= nil and entry.channel:isPlaying() then
			local velocity = velocityOf(cf.Position, entry.last, step)
			entry.last = cf.Position
			entry.channel:set3DAttributes(cf.Position, velocity)
			i += 1
		else
			table.remove(tracked, i) -- finished (or the source is gone)
		end
	end

	native.check("System_Update", self.handle)
end

-- Runs update() every frame of an app / GUI (through GUI:onRender). Returns the disconnect function; close() calls it too.
function SystemClass.attach(self: System, target: any): () -> ()
	local gui: any = if target.onRender ~= nil then target elseif target.gui ~= nil then target.gui else nil
	if gui == nil then
		error("fmod: system:attach(app | gui) needs an app from ui.createApp or a GUI", 2)
	end
	if self._detach ~= nil then
		self._detach()
	end
	local disconnect = gui:onRender(function(dt: number)
		self:update(dt)
	end) :: () -> ()
	self._detach = disconnect
	return disconnect
end

--------------------------------------------------------------------------
-- Listener
--------------------------------------------------------------------------

-- Places the listener (the "ears": normally the camera). Forward = LookVector, up = UpVector of the CFrame.
function SystemClass.setListener(self: System, cframe: CFrame.CFrame, velocity: vector?, index: number?)
	alive(self)
	local s = util.scratch()
	util.writeVector(s, util.POS, cframe.Position)
	util.writeVector(s, util.VEL, velocity or vector.zero)
	util.writeVector(s, util.FWD, cframe.LookVector)
	util.writeVector(s, util.UP, cframe.UpVector)
	native.check(
		"System_Set3DListenerAttributes",
		self.handle,
		index or 0,
		s:offset(util.POS),
		s:offset(util.VEL),
		s:offset(util.FWD),
		s:offset(util.UP)
	)
end

-- The listener follows `source` every update(): a scene World (its camera), a Camera, a Model, a CFrame, or a function returning a CFrame.
-- Doppler velocity is derived from the movement. Pass nil to stop following. Returns nothing.
function SystemClass.followListener(self: System, source: Trackable?, index: number?)
	alive(self)
	local slot = index or 0
	for i = #self._listeners, 1, -1 do
		if self._listeners[i].index == slot then
			table.remove(self._listeners, i)
		end
	end
	if source ~= nil then
		table.insert(self._listeners, { source = source, index = slot, last = nil })
	end
end

-- units per metre (for doppler / rolloff), doppler scale, rolloff scale
function SystemClass.set3DSettings(self: System, distanceFactor: number?, dopplerScale: number?, rolloffScale: number?)
	alive(self)
	native.check("System_Set3DSettings", self.handle, dopplerScale or 1, distanceFactor or 1, rolloffScale or 1)
end

--------------------------------------------------------------------------
-- Sounds
--------------------------------------------------------------------------

local function modeFor(options: SoundOptions, extra: number): number
	local mode = if options.spatial then native.MODE._3D else native.MODE._2D
	mode = bit32.bor(mode, if options.stream then native.MODE.CREATESTREAM else native.MODE.CREATESAMPLE)
	local loop = options.loop
	if loop == true or (type(loop) == "number" and loop ~= 0) then
		mode = bit32.bor(mode, native.MODE.LOOP_NORMAL)
	else
		mode = bit32.bor(mode, native.MODE.LOOP_OFF)
	end
	if options.spatial then
		mode = bit32.bor(mode, native.MODE._3D_LINEARROLLOFF)
	end
	return bit32.bor(mode, options.mode or 0, extra)
end

-- FMOD_CREATESOUNDEXINFO (2.04): only cbsize and length are filled in, everything else is zero
local exInfoType: any = nil
local function exInfo(length: number): any
	if exInfoType == nil then
		local T = zune.ffi.types
		local build: (any) -> any = zune.ffi.struct :: any
		local fields: { { [string]: any } } = {
			{ cbsize = T.i32 },
			{ length = T.u32 },
			{ fileoffset = T.u32 },
			{ numchannels = T.i32 },
			{ defaultfrequency = T.i32 },
			{ format = T.i32 },
			{ decodebuffersize = T.u32 },
			{ initialsubsound = T.i32 },
			{ numsubsounds = T.i32 },
			{ inclusionlist = T.pointer },
			{ inclusionlistnum = T.i32 },
			{ pcmreadcallback = T.pointer },
			{ pcmsetposcallback = T.pointer },
			{ nonblockcallback = T.pointer },
			{ dlsname = T.pointer },
			{ encryptionkey = T.pointer },
			{ maxpolyphony = T.i32 },
			{ userdata = T.pointer },
			{ suggestedsoundtype = T.i32 },
			{ fileuseropen = T.pointer },
			{ fileuserclose = T.pointer },
			{ fileuserread = T.pointer },
			{ fileuserseek = T.pointer },
			{ fileuserasyncread = T.pointer },
			{ fileuserasynccancel = T.pointer },
			{ fileuserdata = T.pointer },
			{ filebuffersize = T.i32 },
			{ channelorder = T.i32 },
			{ initialsoundgroup = T.pointer },
			{ initialseekposition = T.u32 },
			{ initialseekpostype = T.u32 },
			{ ignoresetfilesystem = T.i32 },
			{ audioqueuepolicy = T.u32 },
			{ minmidigranularity = T.u32 },
			{ nonblockthreadid = T.i32 },
			{ fsbguid = T.pointer },
			{ resamplermethod = T.i32 },
		}
		exInfoType = build(fields)
	end
	local size: number = exInfoType:size()
	return zune.ffi.dupe(exInfoType:new({ cbsize = size, length = length }))
end

-- Loads a sound from a file path (string) or from the bytes of a file (buffer). See SoundOptions.
function SystemClass.loadSound(self: System, source: string | buffer, options: SoundOptions?): Sound.Sound
	alive(self)
	local o: SoundOptions = options or {}
	local s = util.scratch()
	local createName = if o.stream then "System_CreateStream" else "System_CreateSound"
	s:writeu64(util.OUT, buffer.create(8))

	local sound: Sound.Sound
	if type(source) == "string" then
		local path = util.cstr(source)
		local code = native.call(createName, self.handle, path, modeFor(o, 0), zune.ffi.null, s)
		zune.ffi.free(path)
		if code ~= 0 then
			error(`fmod: could not load "{source}": {native.errorMessage(code)}`, 2)
		end
		sound = Sound.new(self, s:readptr(util.OUT), o.name or source, o.stream == true, nil)
	else
		local length = buffer.len(source)
		local memory = zune.ffi.dupe(source)
		local info = exInfo(length)
		local code = native.call(createName, self.handle, memory, modeFor(o, native.MODE.OPENMEMORY), info, s)
		zune.ffi.free(info)
		if code ~= 0 then
			zune.ffi.free(memory)
			error(`fmod: could not load the sound from memory: {native.errorMessage(code)}`, 2)
		end
		local keep = if o.stream then memory else nil
		if keep == nil then
			zune.ffi.free(memory) -- samples are copied by FMOD; streams keep reading from the memory
		end
		sound = Sound.new(self, s:readptr(util.OUT), o.name or "memory", o.stream == true, keep)
	end

	table.insert(self._sounds, sound)
	if o.minDistance ~= nil or o.maxDistance ~= nil then
		sound:set3DMinMaxDistance(o.minDistance or 1, o.maxDistance or 10000)
	end
	local loop = o.loop
	if type(loop) == "number" then
		sound:setLoop(loop)
	end
	return sound
end

function SystemClass._forgetSound(self: System, sound: Sound.Sound)
	local index = table.find(self._sounds, sound)
	if index then
		table.remove(self._sounds, index)
	end
	for key, cached in self._cache do
		if cached == sound then
			self._cache[key] = nil
		end
	end
end

--------------------------------------------------------------------------
-- Playing
--------------------------------------------------------------------------

-- Plays a Sound, or a file path (loaded once and cached; `stream` / `spatial` / `loop` of the first call decide how it loads).
-- Returns the Channel (stop it, change its volume, ...). Options: see PlayOptions.
function SystemClass.play(self: System, sound: Sound.Sound | string, options: PlayOptions?): Channel.Channel
	alive(self)
	local o: PlayOptions = options or {}
	local target: Sound.Sound
	if type(sound) == "string" then
		local key = `{sound}|{o.stream == true}|{o.spatial == true}`
		local cached: Sound.Sound? = self._cache[key]
		if cached ~= nil then
			target = cached
		else
			local loaded = self:loadSound(
				sound,
				{ stream = o.stream, spatial = o.spatial or o.position ~= nil or o.track ~= nil or o.cframe ~= nil }
			)
			self._cache[key] = loaded
			target = loaded
		end
	else
		target = sound
	end

	local position = o.position or (if o.cframe then o.cframe.Position else nil)
	local needsSetup = o.volume ~= nil
		or o.pitch ~= nil
		or o.mute ~= nil
		or o.loop ~= nil
		or position ~= nil
		or o.track ~= nil
		or o.minDistance ~= nil
		or o.maxDistance ~= nil
	local s = util.scratch()
	s:writeu64(util.OUT, buffer.create(8))
	-- start paused when something has to be set first, so nothing is heard with the wrong volume / place
	local startPaused = o.paused == true or needsSetup
	local group = if o.group then o.group.handle else zune.ffi.null
	native.check("System_PlaySound", self.handle, target.handle, group, if startPaused then 1 else 0, s)
	local channel = Channel.new(self, s:readptr(util.OUT), "Channel", target)

	if o.volume ~= nil then
		channel:setVolume(o.volume)
	end
	if o.pitch ~= nil then
		channel:setPitch(o.pitch)
	end
	if o.mute ~= nil then
		channel:setMute(o.mute)
	end
	if o.loop ~= nil then
		channel:setLoop(o.loop)
	end
	if o.minDistance ~= nil or o.maxDistance ~= nil then
		channel:set3DMinMaxDistance(o.minDistance or 1, o.maxDistance or 10000)
	end
	if o.track ~= nil then
		local cf = resolveCFrame(o.track)
		if cf ~= nil then
			channel:set3DAttributes(cf.Position, o.velocity)
		end
		table.insert(self._tracked, { channel = channel, source = o.track, last = if cf then cf.Position else nil })
	elseif position ~= nil then
		channel:set3DAttributes(position, o.velocity)
	end
	if startPaused and o.paused ~= true then
		channel:setPaused(false)
	end
	return channel
end

-- Makes `channel` follow `source` (a Model / CFrame / function) every update() until it stops.
function SystemClass.track(self: System, channel: Channel.Channel, source: Trackable)
	local cf = resolveCFrame(source)
	table.insert(self._tracked, { channel = channel, source = source, last = if cf then cf.Position else nil })
end

--------------------------------------------------------------------------
-- Groups and information
--------------------------------------------------------------------------

-- A ChannelGroup: route sounds into it with play(..., { group = g }) and control them together. Routed into the master group.
function SystemClass.createGroup(self: System, name: string): Channel.Channel
	alive(self)
	local s = util.scratch()
	local cname = util.cstr(name)
	s:writeu64(util.OUT, buffer.create(8))
	local code = native.call("System_CreateChannelGroup", self.handle, cname, s)
	zune.ffi.free(cname)
	if code ~= 0 then
		error(`fmod: could not create the group "{name}": {native.errorMessage(code)}`, 2)
	end
	local group = Channel.new(self, s:readptr(util.OUT), "ChannelGroup", nil)
	return group
end

-- Volume / pause / mute of everything: system.master:setVolume(0.5)
function SystemClass.getMaster(self: System): Channel.Channel
	return self.master
end

-- channels playing, real (non virtual) channels playing
function SystemClass.getChannelsPlaying(self: System): (number?, number?)
	alive(self)
	local s = util.scratch()
	native.check("System_GetChannelsPlaying", self.handle, s:offset(util.OUT), s:offset(util.OUT2))
	return s:readi32(util.OUT), s:readi32(util.OUT2)
end

-- dsp, stream, geometry, update, convolution1, convolution2 (percent of one core)
function SystemClass.getCPUUsage(self: System): (number?, number?, number?, number?)
	alive(self)
	local s = util.scratch()
	native.check("System_GetCPUUsage", self.handle, s)
	return s:readf32(0), s:readf32(4), s:readf32(8), s:readf32(12)
end

-- Suspends / resumes the mixer thread (mobile style pause; useful when the window is minimised).
function SystemClass.suspend(self: System)
	alive(self)
	native.check("System_MixerSuspend", self.handle)
end

function SystemClass.resume(self: System)
	alive(self)
	native.check("System_MixerResume", self.handle)
end

-- Releases every sound and the engine. Safe to call twice.
function SystemClass.close(self: System)
	if self.closed then
		return
	end
	if self._detach ~= nil then
		self._detach()
		self._detach = nil
	end
	for _, sound in table.clone(self._sounds) do
		sound:release()
	end
	self.closed = true
	table.clear(self._tracked)
	table.clear(self._listeners)
	native.call("System_Release", self.handle)
end

return SystemClass
