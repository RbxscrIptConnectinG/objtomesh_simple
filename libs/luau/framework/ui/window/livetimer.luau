--!strict
--[[
	ui/window/livetimer.luau - a timer that keeps ticking while Windows runs its own modal loop (the user holds the title bar or a
	border: moving or resizing the window). glfw.pollEvents() does not return during that time and GLFW reports nothing while the
	mouse is held still, but the OS still dispatches WM_TIMER, and a timer with a callback (SetTimer with a TIMERPROC) calls it
	straight from DispatchMessage. That is what lets constantUpdate (ui/app.luau) keep drawing.

	const livetimer = require("@libs/luau/framework/ui/window/livetimer")
	const stop = livetimer.start(window, 8, function() ... end)    -- nil when not on Windows (nothing to do there)
	stop()

	The callback runs inside glfw.pollEvents(): it must not yield, and an error in it is not propagated by this module (pcall it
	yourself). Windows rounds the interval up to its timer resolution (about 15.6 ms). Untested.
]]

const ffi = zune.ffi
ffi.int64AsNumber(true) -- UINT_PTR results are numbers
const T = ffi.types

const livetimer = {}

local user32: any = nil
local loaded = false
const function load(): any
	if loaded then
		return user32
	end
	loaded = true
	if string.lower(zune.platform.os) ~= "windows" then
		return nil
	end
	const ok, lib = pcall(ffi.dlopen, "user32.dll", {
		-- UINT_PTR SetTimer(HWND, UINT_PTR id, UINT ms, TIMERPROC); BOOL KillTimer(HWND, UINT_PTR id)
		SetTimer = { returns = T.u64, args = { T.pointer, T.u64, T.u32, T.pointer } },
		KillTimer = { returns = T.i32, args = { T.pointer, T.u64 } },
	})
	if ok then
		user32 = lib
	end
	return user32
end

local nextId = 0x56554C54

function livetimer.start(window: any, intervalMs: number, callback: () -> ()): (() -> ())?
	const l = load()
	if not l then
		return nil
	end
	const hwnd = window:getWin32Window()
	if hwnd == nil then
		return nil
	end
	-- void CALLBACK TimerProc(HWND, UINT msg, UINT_PTR id, DWORD time)
	local closure: any = ffi.closure({ returns = T.void, args = { T.pointer, T.u32, T.u64, T.u32 } }, function(_)
		callback()
		return nil
	end)
	nextId += 1
	const id = nextId
	if l.SetTimer(hwnd, id, math.max(10, math.floor(intervalMs)), closure) == 0 then
		closure = nil
		return nil
	end
	local stopped = false
	return function()
		if stopped then
			return
		end
		stopped = true
		l.KillTimer(hwnd, id)
		closure = nil -- the closure has to stay referenced until here
	end
end

return livetimer
