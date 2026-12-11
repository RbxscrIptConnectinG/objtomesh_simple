--!strict
--[[
	scene/bakeworker.luau - one worker thread of the lightmap bake (scene/bakepool.luau starts it with zune.thread.fromModule). Not meant to be required.

	It lives for the whole bake. Start arguments:  prefix, worker
	  prefix     the names of the shared memory regions of this bake start with it (zune.mem.shared)
	  worker     1 .. workers: the number of this worker
	At the start it reads the data that does not change (the parameters, the triangles, the BVH, the luxel map, the colours, the sky) once, builds the kernel (scene/bakekernel.luau: the same
	code the bake runs on its own thread, so both give the same light) and then waits for tasks. A task is a message:  kind, chunks, n1, n2, n3
	  kind       "pass" (n1 = rows per chunk, n2 = the pass), "gather" (n1 = rows per chunk, n2 = rays per luxel, n3 = patches) or "transfers" (n1 = patches, n2 = the chunks asked for)
	  chunks     the pieces of work of the task: a chunk is a few whole rows of the atlas (or a range of patch rows)
	The workers take the chunks one by one from a counter in the `ctl` region (atomicAddU32), so a fast worker simply does more of them. `ctl` holds
	  [0 .. 3]  the next chunk to take      [4 .. 7]  the chunks that are done (the progress)      [8 .. 8 + chunks)  one byte per chunk: 0 = not done, else the number of the worker that did it
	The data of a task (`previous`, the patches, ...) is read from shared memory and the results of the luxel passes are written into it. The answer to the task is a message: `true` (for the
	"transfers": true, records (buffer), pairs, row sums (buffer)). An error ends the thread (status "failed", Thread:error()); the bake does the chunks that nobody finished itself.
]]

const mem = zune.mem
const thread = zune.thread
const Bvh = require("./bvh")
const SkySample = require("./skysample")
const Kernel = require("./bakekernel")

const VERTEX = Kernel.VERTEX
const CTL_BYTES = 8 + 4096 -- (as in bakepool.luau)

const prefix: string, worker: number = ...

-- the regions opened for the task that runs (closed when it is done)
const opened: { any } = {}

const function region(name: string, bytes: number): any
	const pointer = mem.shared.open(prefix .. name, math.max(bytes, 1), false)
	table.insert(opened, pointer)
	return pointer
end

-- a copy of a region in a buffer of our own
const function fetch(name: string, bytes: number): buffer
	const out = buffer.create(bytes)
	mem.copy(out, 0, region(name, bytes), 0, bytes)
	return out
end

const function release()
	for _, pointer in opened do
		pcall(mem.shared.close, pointer)
	end
	table.clear(opened)
end

const ctl = mem.shared.open(prefix .. "ctl", CTL_BYTES, false)

-- the data that stays the same all bake long
const params = Kernel.decode(fetch("params", Kernel.PARAM_BYTES))
const size = params.size
const sizeSq = size * size
const triCount = params.triCount
const wbuf = fetch("wbuf", triCount * 3 * VERTEX)
const bvh = Bvh.deserialize(fetch("bvh", params.bvhBytes))
const triAt = fetch("tri", sizeSq * 4)
const rhoTri = fetch("rho", triCount * 12)
local faces: SkySample.Faces? = nil
if params.useSkybox ~= 0 then
	faces = SkySample.unpack(fetch("sky", 6 * params.skySize * params.skySize * 12), params.skySize)
end
release()
const kernel = Kernel.new({ params = params, wbuf = wbuf, triAt = triAt, rhoTri = rhoTri, bvh = bvh, faces = faces })

-- the next chunk (0 .. chunks - 1), or nil when they are all taken
const function take(chunks: number): number?
	const c = ctl:atomicAddU32(0, 1)
	if c >= chunks then
		return nil
	end
	return c
end

-- a chunk is done: its byte says by whom, the counter is the progress
const function finished(c: number)
	ctl:atomicStoreU8(8 + c, worker)
	ctl:atomicAddU32(4, 1)
end

const function passTask(chunks: number, rowsPer: number, passIndex: number)
	const bounced = passIndex > 0
	const previous = if bounced then fetch("prev", sizeSq * 12) else buffer.create(0)
	const directPtr = region("direct", sizeSq * 12)
	const openPtr = region("open", sizeSq * 4)
	const curPtr = region("cur", sizeSq * 12)
	while true do
		const c = take(chunks)
		if c == nil then
			break
		end
		const y0 = c * rowsPer
		const y1 = math.min(size, y0 + rowsPer)
		const luxels = (y1 - y0) * size
		const direct = buffer.create(luxels * 12)
		const sunOpen = buffer.create(luxels * 4)
		const current = buffer.create(luxels * 12)
		if bounced then
			mem.copy(direct, 0, directPtr, y0 * size * 12, luxels * 12) -- (the sun's light, made by pass 0)
		end
		kernel.pass(passIndex, y0, y1, y0 * size, direct, sunOpen, current, previous, nil)
		if not bounced then
			mem.copy(directPtr, y0 * size * 12, direct, 0, luxels * 12)
			mem.copy(openPtr, y0 * size * 4, sunOpen, 0, luxels * 4)
		end
		mem.copy(curPtr, y0 * size * 12, current, 0, luxels * 12)
		finished(c)
	end
end

const function gatherTask(chunks: number, rowsPer: number, rays: number, patches: number)
	const patchOf = fetch("patchOf", sizeSq * 4)
	const emit = fetch("emit", patches * 12)
	const finalPtr = region("final", sizeSq * 12)
	while true do
		const c = take(chunks)
		if c == nil then
			break
		end
		const y0 = c * rowsPer
		const y1 = math.min(size, y0 + rowsPer)
		const luxels = (y1 - y0) * size
		const final = buffer.create(luxels * 12)
		mem.copy(final, 0, finalPtr, y0 * size * 12, luxels * 12)
		kernel.gather(y0, y1, y0 * size, patchOf, emit, final, rays, nil)
		mem.copy(finalPtr, y0 * size * 12, final, 0, luxels * 12)
		finished(c)
	end
end

const function transfersTask(chunks: number, count: number, requested: number): (buffer, number, buffer)
	const patches = fetch("patches", count * 56)
	const firsts, lasts = Kernel.splitTransfers(count, requested)
	const sink = Kernel.newSink(count)
	while true do
		const c = take(chunks)
		if c == nil then
			break
		end
		kernel.transfers(firsts[c + 1], lasts[c + 1], count, patches, sink, nil)
		finished(c)
	end
	const sums = buffer.create(count * 8)
	for i = 1, count do
		buffer.writef64(sums, (i - 1) * 8, sink.rowSum[i])
	end
	return mem.slice(sink.coo, 0, sink.pairs * 16), sink.pairs, sums
end

-- the tasks, one after the other, until the bake stops this thread
while true do
	const task: { any } = { thread.receive() }
	const kind: string = task[1]
	const chunks: number = task[2]
	const n1: number, n2: number, n3: number = task[3], task[4], task[5]
	if kind == "pass" then
		passTask(chunks, n1, n2)
		release()
		thread.send(true)
	elseif kind == "gather" then
		gatherTask(chunks, n1, n2, n3)
		release()
		thread.send(true)
	elseif kind == "transfers" then
		const records, pairs, sums = transfersTask(chunks, n1, n2)
		release()
		thread.send(true, records, pairs, sums)
	else
		error(`bakeworker: unknown task {tostring(kind)}`, 0)
	end
end
