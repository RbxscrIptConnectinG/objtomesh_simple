--!strict
--[[
	fmod/native.luau - the raw FMOD Core API (2.04) through zune.ffi: library loading, function table, constants, error names.

	Everything here is the C API as documented in the FMOD Engine 2.04 manual (https://www.fmod.com/docs/2.04/api/core-api.html).
	You normally use the classes in the other modules; this file is for calling a function that is not wrapped yet:

		const native = require("@libs/luau/framework/fmod/native")
		const code = native.fn("System_GetVersion")(system.handle, outPtr, outPtr2)

	Library names (from the 2.04 platform pages): Windows fmod.dll / fmodL.dll, Linux libfmod.so / libfmodL.so, macOS libfmod.dylib /
	libfmodL.dylib (the L variants log to FMOD's debug output). FMOD is not redistributable: download the SDK from fmod.com and put the
	library next to your script (or pass `library = "path"` / set the FMOD_LIBRARY environment variable).
]]

const ffi = zune.ffi
const T = ffi.types

const native = {}

export type Definition = { returns: any, args: { any } }

--------------------------------------------------------------------------
-- Constants (fmod_common.h)
--------------------------------------------------------------------------

native.OK = 0

-- FMOD_RESULT, in declaration order (0 = FMOD_OK) as listed by the 2.04 reference
const RESULT_NAMES = string.split(
	"OK BADCOMMAND CHANNEL_ALLOC CHANNEL_STOLEN DMA DSP_CONNECTION DSP_DONTPROCESS DSP_FORMAT DSP_INUSE DSP_NOTFOUND DSP_RESERVED "
		.. "DSP_SILENCE DSP_TYPE FILE_BAD FILE_COULDNOTSEEK FILE_DISKEJECTED FILE_EOF FILE_ENDOFDATA FILE_NOTFOUND FORMAT HEADER_MISMATCH "
		.. "HTTP HTTP_ACCESS HTTP_PROXY_AUTH HTTP_SERVER_ERROR HTTP_TIMEOUT INITIALIZATION INITIALIZED INTERNAL INVALID_FLOAT "
		.. "INVALID_HANDLE INVALID_PARAM INVALID_POSITION INVALID_SPEAKER INVALID_SYNCPOINT INVALID_THREAD INVALID_VECTOR MAXAUDIBLE "
		.. "MEMORY MEMORY_CANTPOINT NEEDS3D NEEDSHARDWARE NET_CONNECT NET_SOCKET_ERROR NET_URL NET_WOULD_BLOCK NOTREADY OUTPUT_ALLOCATED "
		.. "OUTPUT_CREATEBUFFER OUTPUT_DRIVERCALL OUTPUT_FORMAT OUTPUT_INIT OUTPUT_NODRIVERS PLUGIN PLUGIN_MISSING PLUGIN_RESOURCE "
		.. "PLUGIN_VERSION RECORD REVERB_CHANNELGROUP REVERB_INSTANCE SUBSOUNDS SUBSOUND_ALLOCATED SUBSOUND_CANTMOVE TAGNOTFOUND "
		.. "TOOMANYCHANNELS TRUNCATED UNIMPLEMENTED UNINITIALIZED UNSUPPORTED VERSION EVENT_ALREADY_LOADED EVENT_LIVEUPDATE_BUSY "
		.. "EVENT_LIVEUPDATE_MISMATCH EVENT_LIVEUPDATE_TIMEOUT EVENT_NOTFOUND STUDIO_UNINITIALIZED STUDIO_NOT_LOADED INVALID_STRING "
		.. "ALREADY_LOCKED NOT_LOCKED RECORD_DISCONNECTED TOOMANYSAMPLES",
	" "
)

native.RESULT = {
	HEADER_MISMATCH = 20,
	INVALID_HANDLE = 30,
	CHANNEL_STOLEN = 3,
	VERSION = 69,
	NOTREADY = 46,
} :: { [string]: number }

const HINTS: { [string]: string } = {
	HEADER_MISMATCH = "the header version passed to FMOD does not match the library (pass `version = \"2.04.xx\"` to fmod.new)",
	VERSION = "the library is older than the header version (pass `version = \"2.04.xx\"` of your SDK to fmod.new)",
	FILE_NOTFOUND = "the file was not found (relative paths are relative to the working directory)",
	PLUGIN_MISSING = "on Linux this usually means libasound.so.2 (ALSA) is missing",
	OUTPUT_INIT = "the audio device could not be initialised",
	OUTPUT_NODRIVERS = "there is no audio device",
	FORMAT = "the file format is not supported",
	UNINITIALIZED = "the system was not initialised or has been closed",
}

function native.errorName(code: number): string
	return RESULT_NAMES[code + 1] or `UNKNOWN({code})`
end

function native.errorMessage(code: number): string
	const name = native.errorName(code)
	const hint = HINTS[name]
	if hint then
		return `FMOD_{if code == 0 then "" else "ERR_"}{name} ({code}): {hint}`
	end
	return `FMOD_{if code == 0 then "" else "ERR_"}{name} ({code})`
end

-- FMOD_MODE
native.MODE = {
	DEFAULT = 0x00000000,
	LOOP_OFF = 0x00000001,
	LOOP_NORMAL = 0x00000002,
	LOOP_BIDI = 0x00000004,
	_2D = 0x00000008,
	_3D = 0x00000010,
	CREATESTREAM = 0x00000080,
	CREATESAMPLE = 0x00000100,
	CREATECOMPRESSEDSAMPLE = 0x00000200,
	OPENUSER = 0x00000400,
	OPENMEMORY = 0x00000800,
	OPENMEMORY_POINT = 0x10000000,
	OPENRAW = 0x00001000,
	OPENONLY = 0x00002000,
	ACCURATETIME = 0x00004000,
	MPEGSEARCH = 0x00008000,
	NONBLOCKING = 0x00010000,
	UNIQUE = 0x00020000,
	_3D_HEADRELATIVE = 0x00040000,
	_3D_WORLDRELATIVE = 0x00080000,
	_3D_INVERSEROLLOFF = 0x00100000,
	_3D_LINEARROLLOFF = 0x00200000,
	_3D_LINEARSQUAREROLLOFF = 0x00400000,
	_3D_INVERSETAPEREDROLLOFF = 0x00800000,
	_3D_CUSTOMROLLOFF = 0x04000000,
	_3D_IGNOREGEOMETRY = 0x40000000,
	IGNORETAGS = 0x02000000,
	LOWMEM = 0x08000000,
	VIRTUAL_PLAYFROMSTART = 0x80000000,
} :: { [string]: number }

-- FMOD_INITFLAGS (not listed in the 2.04 pages I could read - values from fmod_common.h of the 2.0x series; FMOD_INIT_MIX_FROM_UPDATE was removed in 2.04)
native.INIT = {
	NORMAL = 0x00000000,
	STREAM_FROM_UPDATE = 0x00000001,
	_3D_RIGHTHANDED = 0x00000004,
	CLIP_OUTPUT = 0x00000008,
	CHANNEL_LOWPASS = 0x00000100,
	CHANNEL_DISTANCEFILTER = 0x00000200,
	PROFILE_ENABLE = 0x00010000,
	VOL0_BECOMES_VIRTUAL = 0x00020000,
	GEOMETRY_USECLOSEST = 0x00040000,
	PREFER_DOLBY_DOWNMIX = 0x00080000,
	THREAD_UNSAFE = 0x00100000,
	PROFILE_METER_ALL = 0x00200000,
	MEMORY_TRACKING = 0x00400000,
} :: { [string]: number }

-- FMOD_TIMEUNIT
native.TIMEUNIT = { MS = 0x1, PCM = 0x2, PCMBYTES = 0x4, RAWBYTES = 0x8, PCMFRACTION = 0x10 } :: { [string]: number }

-- FMOD_SPEAKERMODE (declaration order)
native.SPEAKERMODE = { DEFAULT = 0, RAW = 1, MONO = 2, STEREO = 3, QUAD = 4, SURROUND = 5, ["5POINT1"] = 6, ["7POINT1"] = 7, ["7POINT1POINT4"] = 8 } :: { [string]: number }

-- FMOD_OUTPUTTYPE (declaration order; only the ones common on desktops)
native.OUTPUT = { AUTODETECT = 0, NOSOUND = 2, WAVWRITER = 3, NOSOUND_NRT = 4, WAVWRITER_NRT = 5, WASAPI = 6, ASIO = 7, PULSEAUDIO = 8, ALSA = 9, COREAUDIO = 10 } :: { [string]: number }

-- FMOD_DEBUG_FLAGS (the debug functions only log with the "L" library)
native.DEBUG = { NONE = 0, ERROR = 1, WARNING = 2, LOG = 4, TYPE_MEMORY = 0x100, TYPE_FILE = 0x200, TYPE_CODEC = 0x400, TYPE_TRACE = 0x800, DISPLAY_TIMESTAMPS = 0x10000 } :: { [string]: number }
native.DEBUG_MODE = { TTY = 0, FILE = 1 } :: { [string]: number }

--------------------------------------------------------------------------
-- Function table: name without the "FMOD_" prefix -> C signature (all return FMOD_RESULT, an int)
--------------------------------------------------------------------------

const ptr, i32, u32, f32 = T.pointer, T.i32, T.u32, T.float

const function def(args: { any }): Definition
	return { returns = i32, args = args }
end

const FUNCTIONS: { [string]: Definition } = {
	Debug_Initialize = def({ u32, u32, ptr, ptr }), -- flags, mode, callback, filename
	System_Create = def({ ptr, u32 }), -- FMOD_SYSTEM **system, unsigned int headerversion
	System_Release = def({ ptr }),
	System_Init = def({ ptr, i32, u32, ptr }), -- maxchannels, FMOD_INITFLAGS, extradriverdata
	System_Close = def({ ptr }),
	System_Update = def({ ptr }),
	System_MixerSuspend = def({ ptr }),
	System_MixerResume = def({ ptr }),
	System_SetOutput = def({ ptr, i32 }),
	System_GetNumDrivers = def({ ptr, ptr }),
	System_GetDriverInfo = def({ ptr, i32, ptr, i32, ptr, ptr, ptr, ptr }), -- id, name, namelen, guid, systemrate, speakermode, speakermodechannels
	System_SetDriver = def({ ptr, i32 }),
	System_SetSoftwareChannels = def({ ptr, i32 }),
	System_SetSoftwareFormat = def({ ptr, i32, i32, i32 }), -- samplerate, speakermode, numrawspeakers
	System_SetDSPBufferSize = def({ ptr, u32, i32 }),
	System_Set3DSettings = def({ ptr, f32, f32, f32 }), -- dopplerscale, distancefactor, rolloffscale
	System_Set3DNumListeners = def({ ptr, i32 }),
	System_Set3DListenerAttributes = def({ ptr, i32, ptr, ptr, ptr, ptr }), -- listener, pos, vel, forward, up
	System_GetVersion = def({ ptr, ptr, ptr }), -- version, buildnumber
	System_GetChannelsPlaying = def({ ptr, ptr, ptr }),
	System_GetCPUUsage = def({ ptr, ptr }), -- FMOD_CPU_USAGE: dsp, stream, geometry, update, convolution1, convolution2 (floats)
	System_CreateSound = def({ ptr, ptr, u32, ptr, ptr }), -- name_or_data, mode, exinfo, FMOD_SOUND **sound
	System_CreateStream = def({ ptr, ptr, u32, ptr, ptr }),
	System_CreateChannelGroup = def({ ptr, ptr, ptr }),
	System_PlaySound = def({ ptr, ptr, ptr, i32, ptr }), -- sound, channelgroup, paused, FMOD_CHANNEL **channel
	System_GetMasterChannelGroup = def({ ptr, ptr }),

	Sound_Release = def({ ptr }),
	Sound_GetLength = def({ ptr, ptr, u32 }), -- unsigned int *length, FMOD_TIMEUNIT
	Sound_GetName = def({ ptr, ptr, i32 }),
	Sound_GetMode = def({ ptr, ptr }),
	Sound_SetMode = def({ ptr, u32 }),
	Sound_SetLoopCount = def({ ptr, i32 }),
	Sound_Set3DMinMaxDistance = def({ ptr, f32, f32 }),
	Sound_GetFormat = def({ ptr, ptr, ptr, ptr, ptr }), -- type, format, channels, bits

	ChannelGroup_Release = def({ ptr }),
	ChannelGroup_AddGroup = def({ ptr, ptr, i32, ptr }), -- group, propagatedspclock, FMOD_DSPCONNECTION **connection

	Channel_IsPlaying = def({ ptr, ptr }),
	Channel_SetPosition = def({ ptr, u32, u32 }),
	Channel_GetPosition = def({ ptr, ptr, u32 }),
	Channel_SetLoopCount = def({ ptr, i32 }),
	Channel_SetChannelGroup = def({ ptr, ptr }),
	Channel_SetPriority = def({ ptr, i32 }),
}

-- the FMOD_Channel_X / FMOD_ChannelGroup_X pairs of ChannelControl
const PAIRED: { [string]: Definition } = {
	Stop = def({ ptr }),
	SetPaused = def({ ptr, i32 }),
	GetPaused = def({ ptr, ptr }),
	SetVolume = def({ ptr, f32 }),
	GetVolume = def({ ptr, ptr }),
	SetPitch = def({ ptr, f32 }),
	GetPitch = def({ ptr, ptr }),
	SetMute = def({ ptr, i32 }),
	GetMute = def({ ptr, ptr }),
	SetMode = def({ ptr, u32 }),
	GetMode = def({ ptr, ptr }),
	SetPan = def({ ptr, f32 }),
	Set3DAttributes = def({ ptr, ptr, ptr }), -- pos, vel
	Get3DAttributes = def({ ptr, ptr, ptr }),
	Set3DMinMaxDistance = def({ ptr, f32, f32 }),
	Set3DLevel = def({ ptr, f32 }),
}
for name, definition in PAIRED do
	FUNCTIONS["Channel_" .. name] = definition
	FUNCTIONS["ChannelGroup_" .. name] = definition
end

--------------------------------------------------------------------------
-- Library
--------------------------------------------------------------------------

export type OpenOptions = {
	library: string?, -- explicit path of fmod.dll / libfmod.so / libfmod.dylib
	logging: boolean?, -- load the "L" (logging) library instead of the release one
}

local lib: any = nil
local libPath: string = ""
const bound: { [string]: (...any) -> any } = {}

const function candidates(options: OpenOptions): { string }
	const list: { string } = {}
	if options.library then
		table.insert(list, options.library)
		return list
	end
	const ok, fromEnv = pcall(function()
		return zune.process.env.FMOD_LIBRARY
	end)
	if ok and type(fromEnv) == "string" and fromEnv ~= "" then
		table.insert(list, fromEnv)
	end
	const suffix = if options.logging then "L" else ""
	const os = zune.platform.os
	if os == "windows" then
		table.insert(list, `fmod{suffix}.dll`)
		table.insert(list, `./fmod{suffix}.dll`)
	elseif os == "macos" then
		table.insert(list, `libfmod{suffix}.dylib`)
		table.insert(list, `./libfmod{suffix}.dylib`)
	else
		table.insert(list, `libfmod{suffix}.so`)
		table.insert(list, `./libfmod{suffix}.so`)
		table.insert(list, `libfmod{suffix}.so.14`)
	end
	return list
end

-- Loads the FMOD library (once; later calls return the same path). Raises an error that lists what was tried.
function native.open(options: OpenOptions?): string
	if lib ~= nil then
		return libPath
	end
	const o: OpenOptions = options or {}
	const tried = candidates(o)
	local lastError: any = nil
	const signatures: { [string]: Definition } = {}
	for _, path in tried do
		const ok, result = pcall(ffi.dlopen, path, signatures)
		if ok then
			lib = result
			libPath = path
			return path
		end
		lastError = result
	end
	error(
		"fmod: could not load the FMOD library. Tried: "
			.. table.concat(tried, ", ")
			.. "\nLast error: "
			.. tostring(lastError)
			.. "\nDownload the FMOD Engine 2.04 SDK from fmod.com and put fmod.dll / libfmod.so / libfmod.dylib next to your script, "
			.. "or pass { library = 'path' } / set the FMOD_LIBRARY environment variable.",
		3
	)
end

function native.libraryPath(): string?
	return if lib ~= nil then libPath else nil
end

-- The bound C function `FMOD_<name>`; raises when it does not exist in the loaded library.
function native.fn(name: string): (...any) -> any
	local f = bound[name]
	if f ~= nil then
		return f
	end
	if lib == nil then
		error("fmod: the library is not loaded (call fmod.new first)", 2)
	end
	const definition = FUNCTIONS[name]
	if definition == nil then
		error(`fmod: no signature known for FMOD_{name}`, 2)
	end
	const symbol = lib:getSymbol("FMOD_" .. name)
	if symbol == nil then
		error(`fmod: FMOD_{name} is not exported by {libPath}`, 2)
	end
	const bindFn: (Definition, any) -> (...any) -> any = ffi.fn :: any
	f = bindFn(definition, symbol)
	bound[name] = f :: (...any) -> any
	return f :: (...any) -> any
end

-- Adds a signature for a function this module does not know yet: native.define("Channel_SetFrequency", { ptr, f32 })
function native.define(name: string, args: { any }, returns: any?)
	FUNCTIONS[name] = { returns = returns or i32, args = args }
	bound[name] = nil
end

-- Calls FMOD_<name> and returns its FMOD_RESULT.
function native.call(name: string, ...: any): number
	return native.fn(name)(...) :: number
end

-- Calls FMOD_<name>; raises "fmod: <what> failed: FMOD_ERR_..." for anything but FMOD_OK.
function native.check(name: string, ...: any)
	const code = native.fn(name)(...) :: number
	if code ~= 0 then
		error(`fmod: {name} failed: {native.errorMessage(code)}`, 3)
	end
end

return native
