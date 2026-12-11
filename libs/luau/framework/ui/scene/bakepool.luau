--!strict
--[[
	scene/bakepool.luau - the worker threads of the lightmap bake (scene/lightmap.luau): shared memory for the big data and a few threads (scene/bakeworker.luau) that live for the whole bake.
	Uses zune.thread and zune.mem.shared (the shared regions are `temporary`, they do not stay in /dev/shm when the program ends); `Pool.create` returns nil (and the reason) when they are not
	there, and the bake runs on its own thread.

	const pool, why = Pool.create(threads, limit)    -- threads: nil = automatic: `limit` (0 .. 1, default 0.5) of the physical cores, at least 1; 0 = none (nil is returned); n = n workers
	pool:put("wbuf", buf, bytes)                     -- (makes the region when it is missing or another size) copies a buffer into it
	pool:put(...)                                    -- ... the regions the workers read at the start: params, wbuf, bvh, tri, rho (and sky)
	const alive = pool:launch()                      -- starts the workers (low priority): each reads those regions once and waits for tasks. Returns how many started
	const failed, results = pool:run("pass", chunks, n1, n2, n3, progress)
	pool:get("cur", buf, bytes)                      -- copies a region into a buffer
	pool:destroy()                                   -- stops the workers (Thread:stop), closes and removes every region

	A task is `chunks` pieces of work; the workers take them one by one from an atomic counter in shared memory (a fast worker does more of them). `progress(done)` is called all the time while
	the workers run, with the number of pieces that are done (it is where the bake updates its progress and gives the time back); `failed` lists the pieces (counted from 0) that nobody finished
	(a worker failed: Thread:status() == "failed", Thread:error()), for the bake to do itself; `results` has what the workers of the "transfers" task answered. See bakeworker.luau.
]]

export type Answer = { records: buffer, pairs: number, sums: buffer }

type Region = { pointer: any, name: string, bytes: number }

export type Pool = {
	workers: number,
	prefix: string,
	regions: { [string]: Region },
	threads: { any }, -- the workers, `false` for one that could not be started
	failures: number,
	put: (Pool, string, buffer, number) -> (),
	get: (Pool, string, buffer, number) -> (),
	launch: (Pool) -> number,
	run: (Pool, string, number, number, number, number, ((number) -> ())?) -> ({ number }, { Answer }),
	drop: (Pool, string) -> (),
	destroy: (Pool) -> (),
}

const mem = zune.mem
const thread = zune.thread

-- the `ctl` region: [0 .. 3] the next chunk, [4 .. 7] the chunks done, then one byte per chunk (0 = not done, else the number of the worker that did it)
const MAX_CHUNKS = 4096
const CTL_BYTES = 8 + MAX_CHUNKS

-- threads that were told to stop but have not ended yet (kept so that they are not collected while they run)
const lingering: { any } = {}

const PoolClass = {}
PoolClass.__index = PoolClass

local counter = 0

-- the shared region `name` of exactly `bytes` bytes (made new when it is missing or has another size)
const function ensure(self: Pool, name: string, bytes: number): any
	const found = self.regions[name]
	if found ~= nil then
		if found.bytes == bytes then
			return found.pointer
		end
		self:drop(name)
	end
	const full = self.prefix .. name
	const pointer = mem.shared.open(full, math.max(bytes, 1), true, { temporary = true }) -- (temporary: the name does not stay in /dev/shm when the program ends)
	self.regions[name] = { pointer = pointer, name = full, bytes = bytes }
	return pointer
end

function PoolClass.drop(self: Pool, name: string)
	const found = self.regions[name]
	if found == nil then
		return
	end
	self.regions[name] = nil
	pcall(mem.shared.close, found.pointer)
	pcall(mem.shared.remove, found.name)
end

function PoolClass.put(self: Pool, name: string, source: buffer, bytes: number)
	const pointer = ensure(self, name, bytes)
	mem.copy(pointer, 0, source, 0, bytes)
end

function PoolClass.get(self: Pool, name: string, dest: buffer, bytes: number)
	const found = self.regions[name]
	if found == nil then
		error(`bakepool: the region {name} does not exist`, 2)
	end
	mem.copy(dest, 0, found.pointer, 0, bytes)
end

const function prune()
	for i = #lingering, 1, -1 do
		if lingering[i]:status() ~= "running" then
			table.remove(lingering, i)
		end
	end
end

-- Starts the workers: each reads the regions made so far (the triangles, the BVH, ...) and waits for tasks. Returns the number of workers that started.
function PoolClass.launch(self: Pool): number
	local started = 0
	for w = 1, self.workers do
		const made, worker = pcall(function(): any
			const created = thread.fromModule("./bakeworker", { priority = "low" })
			created:start(self.prefix, w)
			return created
		end)
		self.threads[w] = if made then worker else false
		if made then
			started += 1
		else
			warn(`vkui lightmap: a bake thread could not be started ({tostring(worker)})`)
		end
	end
	return started
end

function PoolClass.destroy(self: Pool)
	-- the workers wait for tasks (or, when the bake was cancelled, still compute): Thread:stop ends them at once / at their next safe point
	for _, worker in self.threads do
		if worker ~= false then
			pcall(function()
				worker:stop()
			end)
			table.insert(lingering, worker)
		end
	end
	self.threads = {}
	prune()
	const names: { string } = {}
	for name in self.regions do
		table.insert(names, name)
	end
	for _, name in names do
		self:drop(name)
	end
end

-- One task for all the workers that are alive; returns when they have answered (`progress` gets called meanwhile).
function PoolClass.run(self: Pool, kind: string, chunks: number, n1: number, n2: number, n3: number, progress: ((number) -> ())?): ({ number }, { Answer })
	const ctl = ensure(self, "ctl", CTL_BYTES)
	mem.set(ctl, 0, 0, 8 + chunks)
	-- the workers that are alive get the task
	const waiting: { [number]: boolean } = {}
	local pending = 0
	for w, worker in self.threads do
		if worker ~= false and worker:status() == "running" then
			worker:send(kind, chunks, n1, n2, n3)
			waiting[w] = true
			pending += 1
		end
	end
	const answers: { Answer } = {}
	const lost: { [number]: boolean } = {} -- the workers whose answer is gone (their chunks of a "transfers" task have to be done again)
	while pending > 0 do
		for w in waiting do
			const worker = self.threads[w]
			const got, _, records, pairs, sums = worker:tryReceive() -- (the answer is: true, then for the transfers the records, their number and the row sums)
			if got then
				waiting[w] = nil
				pending -= 1
				if records ~= nil and kind == "transfers" then
					table.insert(answers, { records = records, pairs = pairs, sums = sums })
				end
			elseif worker:status() ~= "running" then
				-- (it may have answered just before it ended)
				const late, _, lateRecords, latePairs, lateSums = worker:tryReceive()
				waiting[w] = nil
				pending -= 1
				if late then
					if lateRecords ~= nil and kind == "transfers" then
						table.insert(answers, { records = lateRecords, pairs = latePairs, sums = lateSums })
					end
				else
					self.failures += 1
					lost[w] = true
					warn(`vkui lightmap: a bake thread failed ({tostring(worker:error())}); the others (or the main thread) do its share`)
				end
			end
		end
		if progress ~= nil then
			progress(ctl:atomicLoadU32(4))
		end
	end
	-- the chunks nobody finished (a worker failed while it did them, or none was alive), and for the transfers also those of failed workers: their records are gone
	const failed: { number } = {}
	for c = 0, chunks - 1 do
		const by = ctl:atomicLoadU8(8 + c)
		if by == 0 or (kind == "transfers" and lost[by] == true) then
			table.insert(failed, c)
		end
	end
	return failed, answers
end

-- A pool of `threads` workers (nil = automatic), or nil and the reason.
const function create(threads: number?, limit: number?): (Pool?, string?)
	if threads ~= nil and threads <= 0 then
		return nil, "threads = 0"
	end
	if zune.thread == nil or zune.mem == nil or zune.mem.shared == nil then
		return nil, "this Zune has no zune.thread / zune.mem.shared"
	end
	local workers = 0
	if threads ~= nil then
		workers = math.floor(threads)
	else
		workers = math.max(1, math.floor(thread.getPhysicalCpuCount() * math.clamp(limit or 0.5, 0.05, 1)))
	end
	workers = math.clamp(workers, 1, 255) -- (the byte of a chunk in `ctl` holds the number of the worker, and a task has up to 8 chunks per worker: 2040 of the 4096)
	counter += 1
	const self = setmetatable({
		workers = workers,
		prefix = string.format("vkui_lm_%x_%x_%x_", os.time(), math.floor(os.clock() * 1000000) % 0x7fffffff, counter),
		regions = {},
		threads = {},
		failures = 0,
	}, PoolClass) :: any
	prune()
	const ok, err = pcall(function()
		ensure(self, "ctl", CTL_BYTES) -- (a try, and the workers need it at the start)
	end)
	if not ok then
		self:destroy()
		return nil, `shared memory does not work ({tostring(err)})`
	end
	return self :: Pool, nil
end

return {
	create = create,
}
