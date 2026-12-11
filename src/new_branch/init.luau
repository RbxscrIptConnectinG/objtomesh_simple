const serde = zune.serde
const fs = zune.fs
const process = zune.process
const net = zune.net

const sift = require("@pkgs/Sift")
const environment = require("@core/environment")
const types = require("@self/types")
const promise = require("@pkgs/Promise")

const app = {}
app.mesh = require("@core/mesh")
app.utils = require("@self/utils")(app)

const cur_date = zune.time.date.now()
const cur_uni_time = cur_date:toUniversalTime()

const IsSpooky = cur_uni_time.month == 10 and cur_uni_time.day == 31

promise
	.try(function()
		app.utils.filesystem:init()
		app.utils.filesystem:unpack():bin()
		app.utils.filesystem:unpack():settings()

		app.settings = app.utils.filesystem:read():settings()
		app.handlers = {}
	end)
	:andThen(function()
		app.handlers.RPC = require("@self/handlers/RPC").new()
	end)
	:andThen(function()
		app.handlers.NET = require("@self/handlers/NET").new()
		do
			app.handlers.RPC:getHandle():setActivity({
				details = "main",
				state = "in menu",
				startTimestamp = app.handlers.RPC.discord.now(),
				type = "Playing",
				largeImage = "icon",
				buttons = {
					{
						label = `Github Page [★{app.handlers.NET.repo.stars}]`,
						url = "https://github.com/RbxscrIptConnectinG/objtomesh_simple",
					},
				},
			})
		end
	end)
	:andThen(function()
		app.handlers.CLI = require("@self/handlers/CLI")
		--local result = app.handlers.CLI(app, process.args)
		app.handlers.FMOD = require("@self/handlers/FMOD").new()
		app.handlers.UI = require("@self/handlers/UI").new(app)
		app.handlers.RPC:run()
		app.handlers.UI:run()

		app.handlers.FMOD.system:close()

		app.handlers.RPC:close()
	end)
	:catch(function(err)
		print(not IsSpooky and "bro, i fucked up." or "BOOO!... collect my errors. happy halloween btw.")
		print(err)
		pcall(function(...)
			if app then
				if app.handlers then
					if app.handlers.FMOD then
						app.handlers.FMOD.system:close()
					end
				end
			end
		end)
		pcall(function(...)
			if app then
				if app.handlers then
					if app.handlers.RPC then
						app.handlers.RPC:close()
					end
				end
			end
		end)

		zune.dialog.alert(tostring(err), "it fucked up, damn it!.", "warning")
		const make_or_not = zune.dialog.confirm("make error log file?", "request")
		if make_or_not then
			const cur_date = zune.time.date.now()
			const UNI = cur_date:toUniversalTime()

			const LOG_NAME =
				`[{UNI.day}.{UNI.month}.{UNI.year}] ({UNI.hour}H, {UNI.minute}M, {UNI.second}S, {UNI.millisecond}MS).log`

			--const realPath = zune.fs.realPath("pisun.log")
			zune.fs.writeFileSync(LOG_NAME, tostring(err))

			const realPath = zune.fs.realPath(LOG_NAME)

			const close = zune.dialog.alert(`written log at\n{realPath}`, "info", "info")
		end
		process.exit(0)
	end)
