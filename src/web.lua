-- Waiting in a browser, where every thread takes turns on the only one there is: see "Turns" in
-- src/native/threading.c. A C function cannot give a turn away, so what waits does it here, and the
-- functions of the library find what they wait for already there.
local ffi = require("ffi")
local web = {}

ffi.cdef [[
	void threading_run(double milliseconds);
	int threading_wait_begin(int kind, void *what, double milliseconds, int is_yieldable);
	int threading_is_thread(void);
	int threading_channel_push_rest(threading_channel *channel, const void *data, int from, int count);
	double threading_next(void);
	threading_channel *threading_linked(int instance, int link);
	int threading_link(threading_channel *channel, int instance);
	int threading_is_linked(const threading_channel *channel);
	threading_job *threading_start_apart(int instance, const void *runner, size_t runner_len, const void *input, size_t input_len);
	void threading_receive(void);
	int threading_serve(void);
]]

local MESSAGE, ROOM, JOB, TIME = 1, 2, 3, 4
local YIELD, FOREVER = 1, 2

-- A frame's time is for the program first, and threads have what it leaves of it, but never nothing.
local FRAME, LEAST = 14, 4

---@param lib ffi.namespace*
---@return table<string, function> # The functions of the library that wait
function web.functions(lib)
	local begin = lib.threading_wait_begin
	local running, isyieldable, yield = coroutine.running, coroutine.isyieldable, coroutine.yield
	local registry = debug.getregistry()

	---@param kind integer
	---@param what ffi.cdata*?
	---@param milliseconds number # Below 0 for as long as it takes
	local function wait(kind, what, milliseconds)
		-- Only the coroutine that a job was started in goes back to the others.
		local canYield = running() == registry["threading.thread"] and running() ~= nil and isyieldable()
		local outcome = begin(kind, what, milliseconds, canYield and 1 or 0)
		if outcome == YIELD then
			yield()
		elseif outcome == FOREVER then
			error("threading: every thread waits for another one", 3)
		end
	end

	local functions = {}
	function functions.join(job)
		wait(JOB, job, -1)
	end

	---@param milliseconds number
	function functions.sleep(milliseconds)
		wait(TIME, nil, milliseconds)
	end

	function functions.wait(channel, milliseconds)
		wait(MESSAGE, channel, tonumber(milliseconds))
		return lib.threading_channel_wait(channel, 0)
	end

	function functions.popWait(channel, milliseconds)
		wait(MESSAGE, channel, tonumber(milliseconds))
		return lib.threading_channel_pop(channel)
	end

	function functions.popWaitSlot(channel, out, milliseconds)
		wait(MESSAGE, channel, tonumber(milliseconds))
		return lib.threading_channel_pop_slot(channel, out)
	end

	function functions.pushSlot(channel, data)
		wait(ROOM, channel, -1)
		return lib.threading_channel_push_slot(channel, data)
	end

	function functions.pushString(channel, data, length)
		wait(ROOM, channel, -1)
		return lib.threading_channel_push_string(channel, data, length)
	end

	function functions.pushMany(channel, data, count)
		local pushed = 0
		repeat
			wait(ROOM, channel, -1)
			local more = lib.threading_channel_push_rest(channel, data, pushed, count)
			pushed = pushed + more
		until more == 0 or pushed == count
		return pushed
	end

	return functions
end

--- Gives the threads a part of every frame, which is where the program lets go of the browser.
---@param lib ffi.namespace*
function web.runBetweenFrames(lib)
	if lib.threading_is_thread() ~= 0 then return end
	local host = require("web")
	local poll, now = host.poll, host.now
	local started = now()
	function host.poll()
		lib.threading_receive()
		lib.threading_run(math.max(LEAST, FRAME - (now() - started)))
		poll()
		started = now()
	end
end

-- What an instance for one thread runs: it serves that until it is over.
local SERVE = [[
local C = require("ffi").C
local web = require("web")
local lib = require("threading.native").lib
local poll = web.poll
require("threading")
while lib.threading_serve() ~= 0 do
	C.web_sleep(lib.threading_next())
	poll()
end
]]

--- Another instance of the app, for a thread of its own.
---@return integer? instance # None if this browser or host has no such thing
function web.instance()
	require("web")
	local ok, instance = pcall(function() return ffi.C.web_worker(SERVE, #SERVE) end)
	return ok and instance ~= 0 and instance or nil
end

---@return boolean
function web.isInstance()
	require("web")
	local ok, is = pcall(function() return ffi.C.web_isworker() end)
	return ok and is ~= 0
end

--- Lets an instance read a file here.
---@param instance integer
---@param path string
---@return boolean
function web.giveFile(instance, path)
	return ffi.C.web_worker_file(instance, path) ~= 0
end

return web
