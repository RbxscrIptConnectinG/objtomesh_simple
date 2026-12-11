const promise = require("@pkgs/Promise")
promise
	.try(function(...): ...unknown
		const scene = require("@self/scene")
		zune.dialog.alert("it worked?, i guess?", "...")
	end)
	:catch(function(err)
		zune.dialog.alert(tostring(err), "it fucked up, damn.", "warning")
		const make_or_not = zune.dialog.confirm("make LOG?", "request")
		if make_or_not then
			const realPath = zune.fs.realPath("pisun.log")
			zune.fs.writeFileSync(realPath, tostring(err))
			const close = zune.dialog.alert(`written log at\n{realPath}`, "info", "info")
		end
	end)
