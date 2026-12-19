-- Wall-clock benchmarks for threading, read from the monotonic clock.
local ffi = require("ffi")
local threading = require("threading")

---@type fun(): number
local now
if jit.os == "Windows" then
	ffi.cdef[[
		int QueryPerformanceCounter(int64_t* count);
		int QueryPerformanceFrequency(int64_t* frequency);
	]]
	local count = ffi.new("int64_t[1]")
	local frequency = ffi.new("int64_t[1]")
	ffi.C.QueryPerformanceFrequency(frequency)
	local hz = assert(tonumber(frequency[0]))
	now = function()
		ffi.C.QueryPerformanceCounter(count)
		return assert(tonumber(count[0])) / hz
	end
else
	ffi.cdef[[
		typedef struct {
			long tv_sec;
			long tv_nsec;
		} bench_timespec;
		int clock_gettime(int clock, bench_timespec* out);
	]]
	local MONOTONIC = jit.os == "OSX" and 6 or 1
	local spec = ffi.new("bench_timespec")
	now = function()
		ffi.C.clock_gettime(MONOTONIC, spec)
		return tonumber(spec.tv_sec) + tonumber(spec.tv_nsec) * 1e-9
	end
end

---@param name string
---@param n integer
---@param elapsed number
local function report(name, n, elapsed)
	local us = elapsed / n * 1e6
	local unit = "us"
	local value = us
	if us < 1 then
		unit = "ns"
		value = us * 1000
	end
	io.write(string.format("%-46s %9d  %10.2f %s/op  %12.0f ops/s\n", name, n, value, unit, n / elapsed))
end

---@param name string
---@param n integer
---@param fn fun()
local function bench(name, n, fn)
	-- Warm up: traces, allocator, thread stacks.
	for _ = 1, math.min(n, 20) do
		fn()
	end
	local started = now()
	for _ = 1, n do
		fn()
	end
	report(name, n, now() - started)
end

---@param value unknown
---@return unknown
local function identity(value)
	return value
end

io.write("== threads ==\n")
bench("spawn+join, empty function", 500, function()
	threading.spawn(function() end):join()
end)

local x = 42
bench("spawn+join, one primitive upvalue", 500, function()
	assert(threading.spawn(|| -> x):join() == 42)
end)

do
	local pool = threading.pool(1, identity)
	bench("pool:run+join round trip (warm worker)", 20000, function()
		assert(assert(pool:run(1)):join() == 1)
	end)
	pool:close()
end

io.write("\n== done() polling ==\n")
do
	local handle = threading.spawn(function()
		require("threading").sleep(400)
	end)
	local started = now()
	local N = 200000
	for _ = 1, N do
		handle:done()
	end
	report("done() while the thread is running", N, now() - started)
	handle:join()
end

io.write("\n== channels ==\n")
do
	local channel = threading.channel()
	bench("push+pop same thread, number", 1000000, function()
		channel:push(1)
		channel:pop()
	end)
	bench("push+pop same thread, short string", 200000, function()
		channel:push("hello")
		channel:pop()
	end)
	local message = { kind = "add", value = 41 }
	bench("push+pop same thread, small table", 200000, function()
		channel:push(message)
		channel:pop()
	end)
	channel:close()
end

do
	local requests = threading.channel()
	local replies = threading.channel()
	local requestAddress = requests:address()
	local replyAddress = replies:address()
	local echo = threading.spawn(function()
		local lib = require("threading")
		local inbox = lib.channelFromAddress(requestAddress)
		local outbox = lib.channelFromAddress(replyAddress)
		while inbox:wait(math.huge) do
			local value = inbox:pop()
			if value == nil then
				break
			end
			outbox:push(value)
		end
		outbox:close()
	end)
	bench("ping-pong round trip across threads", 20000, function()
		requests:push(1)
		replies:wait(math.huge)
		replies:pop()
	end)
	requests:push(nil)
	echo:join()
	requests:close()
	replies:close()
end

do
	-- Producer pushes N short strings; main drains them.
	local N = 200000
	local channel = threading.channel()
	local address = channel:address()
	local started = now()
	local producer = threading.spawn(function()
		local outbox = require("threading").channelFromAddress(address)
		for index = 1, N do
			outbox:push("item" .. (index % 100))
		end
		outbox:close()
	end)
	local received = 0
	while received < N do
		if channel:wait(math.huge) then
			while channel:pop() ~= nil do
				received = received + 1
			end
		end
	end
	report("producer->consumer stream, short strings", N, now() - started)
	producer:join()
	channel:close()
end
