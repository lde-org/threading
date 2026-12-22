local test = require("lde-test")
local ffi = require("ffi")
local threading = require("threading")

---@param value integer
---@return integer
local function double(value)
	return value * 2
end

---@param value integer
---@return integer
local function slow(value)
	require("threading").sleep(60)
	return value
end

---@param fail boolean
---@return string
local function maybeFail(fail)
	if fail then
		error("job failed")
	end
	return "ok"
end

test.it("spawns and joins an empty thread", function()
	threading.spawn(function() end):join()
	test.equal(select("#", threading.spawn(function() end):join()), 0)
end)

test.it("copies primitive and table upvalues and returns nils in place", function()
	local x = 10
	local s = "hi"
	local b = true
	local input = { 1, 2, 3 }
	local label = "list"
	local sum, name, a, mid, c = threading.spawn(function()
		local total = 0
		for _, value in ipairs(input) do
			total = total + value
		end
		return total, label, x, nil, s
	end):join()
	test.equal(sum, 6)
	test.equal(name, "list")
	test.equal(a, 10)
	test.equal(mid, nil)
	test.equal(c, "hi")
	test.equal(b, true)
end)

test.it("rejects an upvalue that cannot be copied", function()
	local function helper() end
	local ok, err = pcall(threading.spawn, function() return helper() end)
	test.falsy(ok)
	test.truthy(tostring(err):find("helper", 1, true), tostring(err))
end)

test.it("raises a thread's error on join and answers the same when joined again", function()
	local good = threading.spawn(function() return 7 end)
	test.equal(good:join(), 7)
	test.equal(good:join(), 7)
	local bad = threading.spawn(function() error("something went wrong") end)
	local ok, err = pcall(bad.join, bad)
	test.falsy(ok)
	test.truthy(tostring(err):find("something went wrong", 1, true), tostring(err))
	local again, err2 = pcall(bad.join, bad)
	test.falsy(again)
	test.truthy(tostring(err2):find("something went wrong", 1, true), tostring(err2))
end)

test.it("polls done without waiting", function()
	local handle = threading.spawn(function()
		require("threading").sleep(80)
		return "slept"
	end)
	test.falsy(handle:done())
	while not handle:done() do
		threading.sleep(5)
	end
	test.equal(handle:join(), "slept")
	test.truthy(handle:done())
end)

test.it("sleeps the calling thread", function()
	local started = os.clock()
	threading.sleep(30)
	test.truthy(os.clock() - started < 5, "sleep returned promptly")
end)

test.it("runs threads at the same time and requires modules inside", function()
	---@type threading.Handle[]
	local handles = {}
	for index = 1, 8 do
		handles[index] = threading.spawn(function()
			require("threading").sleep(80)
			return index * index
		end)
	end
	for index = 1, 8 do
		test.equal(assert(handles[index]):join(), index * index)
	end
end)

test.it("runs many jobs on one pool worker and keeps its state", function()
	local pool = threading.pool(1, double)
	for index = 1, 5 do
		local handle = assert(pool:run(index))
		test.equal(handle:join(), index * 2)
	end
	pool:close()
end)

test.it("closes a pool straight after making it, before its workers have attached", function()
	-- A worker attaches to its inbox and the pool's outbox after `pool` returns; a close that
	-- comes first must not free either from under it.
	for _ = 1, 200 do
		threading.pool(2, double):close()
	end
	local pool = threading.pool(1, double)
	test.equal(assert(pool:run(21)):join(), 42)
	pool:close()
end)

test.it("keeps pool worker upvalues and state", function()
	local seen = 0
	---@param delta number
	---@return number
	local function add(delta)
		seen += delta
		return seen
	end
	local pool = threading.pool(1, add)
	test.equal(assert(pool:run(1)):join(), 1)
	test.equal(assert(pool:run(2)):join(), 3)
	pool:close()
end)

test.it("reports busy workers and frees a worker on join", function()
	local pool = threading.pool(2, slow)
	local first = assert(pool:run(1))
	local second = assert(pool:run(2))
	test.equal(pool:run(3), nil)
	test.equal(first:join(), 1)
	local third = assert(pool:run(3))
	test.equal(second:join(), 2)
	test.equal(third:join(), 3)
	pool:close()
	test.equal(pool:run(4), nil, "a closed pool runs nothing")
end)

test.it("propagates a pool job's error without stopping the pool", function()
	local pool = threading.pool(1, maybeFail)
	local bad = assert(pool:run(true))
	local ok, err = pcall(bad.join, bad)
	test.falsy(ok)
	test.truthy(tostring(err):find("job failed", 1, true), tostring(err))
	test.equal(assert(pool:run(false)):join(), "ok")
	pool:close()
end)

---@class threading_test.Message
---@field kind string
---@field value integer

test.it("queues messages in order and counts them", function()
	---@type threading.Channel<threading_test.Message>
	local channel = threading.channel()
	test.truthy(channel:push({ kind = "one", value = 1 }))
	test.truthy(channel:push({ kind = "two", value = 2 }))
	test.equal(channel:count(), 2)

	local first = assert(channel:pop())
	test.equal(first.kind, "one")
	test.equal(first.value, 1)

	local second = assert(channel:pop())
	test.equal(second.kind, "two")
	test.equal(second.value, 2)
	test.equal(channel:pop(), nil)
	test.equal(channel:count(), 0)
	channel:close()
end)

test.it("keeps multiple arguments and nils in a message", function()
	---@type threading.Channel<unknown>
	local channel = threading.channel()
	test.truthy(channel:push("two", true, nil, 3))
	local text, flag, nothing, number = channel:pop()
	test.equal(text, "two")
	test.equal(flag, true)
	test.equal(nothing, nil)
	test.equal(number, 3)
	channel:close()
end)

test.it("waits for a message or the timeout", function()
	local channel = threading.channel()
	test.falsy(channel:wait(10))
	channel:push("ready")
	test.truthy(channel:wait(10))
	test.equal(channel:pop(), "ready")
	channel:close()
end)

test.it("wakes a wait without timeout when a message arrives or the channel closes", function()
	local channel = threading.channel()
	local address = channel:address()
	local ready = threading.channel()
	local readyAddress = ready:address()
	local handle = threading.spawn(function()
		local lib = require("threading")
		local inbox = lib.channelFromAddress(address)
		local signal = lib.channelFromAddress(readyAddress)
		signal:push(true)
		lib.sleep(80)
		inbox:close()
	end)
	test.truthy(ready:wait(2000))
	test.falsy(channel:wait(math.huge))
	handle:join()
	ready:close()
	channel:close()
end)

test.it("passes messages between threads by address", function()
	---@type threading.Channel<{ value: integer }>
	local commands = threading.channel()
	---@type threading.Channel<threading_test.Message>
	local events = threading.channel()
	local commandAddress = commands:address()
	local eventAddress = events:address()
	local handle = threading.spawn(function()
		local lib = require("threading")
		local inbox = lib.channelFromAddress(commandAddress)
		local outbox = lib.channelFromAddress(eventAddress)
		local command = assert(inbox:pop())
		outbox:push({ kind = "answer", value = command.value + 1 })
		inbox:close()
		outbox:close()
	end)
	commands:push({ value = 41 })
	test.truthy(events:wait(2000))
	local answer = assert(events:pop())
	test.equal(answer.kind, "answer")
	test.equal(answer.value, 42)
	handle:join()
	commands:close()
	events:close()
end)

test.it("passes a channel into a thread as an upvalue", function()
	local events = threading.channel()
	threading.spawn(function() events:push("hi", 2) end):join()
	local text, number = events:pop()
	test.equal(text, "hi")
	test.equal(number, 2)
	events:close()
end)

test.it("refuses a push on a closed channel and lets another handle drain it", function()
	local channel = threading.channel()
	local other = threading.channelFromAddress(channel:address())
	channel:push("last")
	channel:close()
	test.falsy(channel:push("after"))
	test.equal(other:pop(), "last")
	test.equal(other:pop(), nil)
	test.falsy(other:wait(10))
	other:close()
end)

test.it("shares 64-bit integers through string.buffer", function()
	---@type ffi.int64_t
	local big = ffi.new("int64_t", 2 ^ 40)
	local value = threading.spawn(function() return big end):join()
	test.truthy(value == big)
end)

test.it("isolates globals and keeps modules cached across reused spawn workers", function()
	local first, marker = threading.spawn(function()
		leaked_reuse_global = 99
		local lib = require("threading")
		lib._reuse_marker = (lib._reuse_marker or 0) + 1
		return rawget(_G, "leaked_reuse_global"), lib._reuse_marker
	end):join()
	test.equal(first, 99)
	test.equal(marker, 1)
	local raw, leaked, cached = threading.spawn(function()
		local lib = require("threading")
		local count = lib._reuse_marker or 0
		lib._reuse_marker = nil
		return rawget(_G, "leaked_reuse_global"), leaked_reuse_global, count
	end):join()
	test.equal(raw, nil, "raw global write did not leak")
	test.equal(leaked, nil, "global lookup did not leak")
	test.equal(cached, 1, "module state stayed loaded on the reused state")
end)

test.it("keeps a worker usable after an errored job and allows nested spawn", function()
	local bad = threading.spawn(function() error("worker poison check") end)
	local ok, err = pcall(bad.join, bad)
	test.falsy(ok)
	test.truthy(tostring(err):find("worker poison check", 1, true), tostring(err))
	test.equal(threading.spawn(function() return "still alive" end):join(), "still alive")
	local nested = threading.spawn(function()
		local lib = require("threading")
		local inner = lib.spawn(function() return 21 * 2 end)
		return inner:join()
	end):join()
	test.equal(nested, 42)
end)

test.it("lazily opens standard libraries and bundled modules in a worker", function()
	local result = threading.spawn(function()
		local lib = require("ffi")
		return table.concat({
			tostring(math.floor(3.9)),
			string.upper("ok"),
			table.concat({ "a", "b" }, "-"),
			tostring(bit.band(7, 3)),
			tostring(jit ~= nil),
			type(debug.getinfo),
			type(io.open),
			type(os.time),
			tostring(lib.sizeof("double")),
			tostring(require("math").floor(4.2)),
			tostring(require("string.buffer") ~= nil),
			tostring(pcall(require, "lde-test")),
		}, ",")
	end):join()
	test.equal(result, "3,OK,a-b,3,true,function,function,function,8,4,true,true")
end)

test.it("blocks in take until a message, timeout, or close", function()
	local channel = threading.channel()
	test.equal(channel:take(5), nil)
	test.equal(channel:pop(), nil)
	channel:push("first")
	test.equal(channel:pop(), "first")
	local producer = threading.spawn(function()
		require("threading").sleep(30)
		channel:push("late")
	end)
	test.equal(channel:take(1000), "late")
	producer:join()
	local waiter = threading.spawn(function()
		return channel:take()
	end)
	threading.sleep(20)
	channel:close()
	test.equal(waiter:join(), nil)
end)

test.it("drains a channel under one lock and decodes outside it", function()
	local channel = threading.channel()
	channel:push(1, 2)
	channel:push(3)
	channel:push("x")
	local seen = {}
	---@param a unknown
	---@param b unknown
	local function collect(a, b)
		if b ~= nil then
			seen[#seen + 1] = tostring(a) .. "," .. tostring(b)
		else
			seen[#seen + 1] = tostring(a)
		end
		if #seen == 1 then
			channel:push("from-drain")
		end
	end
	local count = channel:drain(collect)
	test.equal(count, 3)
	test.equal(seen[1], "1,2")
	test.equal(seen[2], "3")
	test.equal(seen[3], "x")
	test.equal(channel:count(), 1)
	test.equal(channel:take(0), "from-drain")
	test.equal(channel:count(), 0)
	channel:close()
end)

test.it("waits for any finished pool job without polling", function()
	---@param delay number
	---@param value integer
	---@return integer
	local function delayed(delay, value)
		require("threading").sleep(delay)
		return value
	end
	local pool = threading.pool(2, delayed)
	test.equal(pool:wait(5), nil)
	local first = assert(pool:run(80, 1))
	local second = assert(pool:run(5, 2))
	local finished = assert(pool:wait(1000))
	test.equal(finished:join(), 2)
	local rest = assert(pool:wait(1000))
	test.equal(rest:join(), 1)
	test.truthy(first:done())
	test.truthy(second:done())
	pool:close()
end)

test.it("reports a pool job error through wait", function()
	local pool = threading.pool(1, maybeFail)
	local bad = assert(pool:run(true))
	local finished = assert(pool:wait(1000))
	local ok, err = pcall(finished.join, finished)
	test.falsy(ok)
	test.truthy(tostring(err):find("job failed", 1, true), tostring(err))
	local good = assert(pool:run(false))
	test.equal(assert(pool:wait(1000)):join(), "ok")
	test.equal(good:done(), true)
	pool:close()
end)

test.it("shares cdata and strings across states and channels", function()
	local data = ffi.new("double[?]", 4)
	for index = 0, 3 do
		data[index] = index + 1
	end
	local shared = threading.share(data)
	test.equal(shared:size(), ffi.sizeof(data))
	local text = threading.share("hello")
	test.equal(text:size(), 5)
	test.equal(text:string(), "hello")

	---@type threading.Channel<threading.Shared>
	local channel = threading.channel()
	channel:push(shared)
	local received = assert(channel:take(0))
	local total, size = threading.spawn(function()
		local lib = require("ffi")
		local pointer = lib.cast("const double*", received:pointer())
		local sum = 0.0
		for index = 0, 3 do
			sum = sum + pointer[index]
		end
		return sum, received:size()
	end):join()
	test.equal(total, 10)
	test.equal(size, ffi.sizeof(data))
	received:release()
	shared:release()
	text:release()
	test.falsy(pcall(received.pointer, received), "released shared memory refuses pointer()")
	test.falsy(pcall(channel.push, channel, shared), "released shared memory cannot be pushed")
	channel:close()
end)

test.it("passes shared memory through a channel to a worker", function()
	---@type threading.Channel<threading.Shared>
	local channel = threading.channel()
	local shared = threading.share("through channel")
	channel:push(shared)
	local worker = threading.spawn(function()
		local value = channel:take()
		return value:string(), value:size()
	end)
	local text, size = worker:join()
	test.equal(text, "through channel")
	test.equal(size, 15)
	shared:release()
	threading.collect()
	channel:close()
end)

test.it("keeps shared memory pinned while a thread uses it after the owner releases", function()
	local finalized = 0
	---@type threading.Shared?
	local shared
	do
		local data = ffi.gc(ffi.new("char[?]", 8), function()
			finalized = finalized + 1
		end)
		ffi.copy(data, "abcdefgh", 8)
		shared = threading.share(data)
	end
	local started = threading.channel()
	local proceed = threading.channel()
	local handle = threading.spawn(function()
		local lib = require("ffi")
		started:push(true)
		proceed:take()
		local view = assert(shared)
		return lib.string(view:pointer(), 8)
	end)
	test.truthy(started:take(1000))
	-- The owner drops its own view and collects twice while the worker still holds the record.
	shared = nil
	collectgarbage()
	collectgarbage()
	test.equal(finalized, 0, "the owner's pin keeps the memory alive while shared")
	test.truthy(proceed:push(true))
	test.equal(handle:join(), "abcdefgh")
	test.equal(finalized, 0, "the pin remains until the owner sweeps")
	threading.collect()
	collectgarbage()
	collectgarbage()
	test.equal(finalized, 1, "released memory was unpinned")
	started:close()
	proceed:close()
end)

--- Collects until `finalized()` reaches `count`, for at most a few seconds: a detached thread gives
--- its references back on its own worker, after the job returns.
---@param finalized fun(): integer
---@param count integer
local function collectUntil(finalized, count)
	for _ = 1, 500 do
		threading.collect()
		collectgarbage()
		collectgarbage()
		if finalized() >= count then
			return
		end
		threading.sleep(5)
	end
end

test.it("runs a detached thread to the end and gives back the shared memory it was handed", function()
	local finalized = 0
	---@type threading.Shared?
	local shared
	do
		local data = ffi.gc(ffi.new("char[?]", 8), function()
			finalized = finalized + 1
		end)
		ffi.copy(data, "abcdefgh", 8)
		shared = threading.share(data)
	end
	local proceed = threading.channel()
	local out = threading.channel()
	local handle = threading.spawn(function()
		local lib = require("ffi")
		proceed:take()
		out:push(lib.string(assert(shared):pointer(), 8))
	end)
	handle:detach()
	test.errors(function() handle:join() end, nil, "a detached thread cannot be joined")
	handle:detach()
	shared = nil
	test.truthy(proceed:push(true))
	test.equal(out:take(1000), "abcdefgh", "the detached thread ran on")
	collectUntil(function() return finalized end, 1)
	test.equal(finalized, 1, "its finish gave the shared memory back")
	proceed:close()
	out:close()
end)

test.it("frees a thread detached after it finished", function()
	local finalized = 0
	---@type threading.Shared?
	local shared
	do
		local data = ffi.gc(ffi.new("char[?]", 8), function()
			finalized = finalized + 1
		end)
		shared = threading.share(data)
	end
	local handle = threading.spawn(function() return assert(shared):size() end)
	shared = nil
	for _ = 1, 1000 do
		if handle:done() then
			break
		end
		threading.sleep(1)
	end
	test.truthy(handle:done())
	handle:detach()
	collectUntil(function() return finalized end, 1)
	test.equal(finalized, 1, "detaching a finished thread gave its references back at once")
end)

test.it("gives every reference back when detach races the thread's end", function()
	local count = 300
	local finalized = 0
	local function onFree()
		finalized = finalized + 1
	end
	for index = 1, count do
		local data = ffi.gc(ffi.new("char[?]", 4), onFree)
		local shared = threading.share(data)
		local channel = threading.channel()
		local handle = threading.spawn(function()
			channel:push(index)
			return assert(shared):size()
		end)
		-- Half detach at once, half after a moment: both sides of the race with the worker's end.
		if index % 2 == 0 then
			threading.sleep(0)
		end
		handle:detach()
		channel:close()
	end
	collectUntil(function() return finalized end, count)
	test.equal(finalized, count, "every detached thread's shared memory came back")
end)

test.it("passes typed scalar, string, and struct values through ring channels", function()
	local numbers = threading.channel({ type = "double", capacity = 4 })
	test.truthy(numbers:push(1.5))
	test.truthy(numbers:push(2.5))
	test.equal(numbers:count(), 2)
	test.equal(numbers:pop(), 1.5)
	test.equal(numbers:pop(), 2.5)
	test.equal(numbers:pop(), nil)
	test.truthy(numbers:push(-3.25))
	test.equal(numbers:take(100), -3.25)
	numbers:close()
	test.falsy(numbers:push(1))

	local text = threading.channel({ type = "string", length = 5, capacity = 4 })
	test.truthy(text:push("hi"))
	test.truthy(text:push("hello"))
	test.equal(text:pop(), "hi")
	test.equal(text:pop(), "hello")
	test.falsy(pcall(text.push, text, "too long"))
	local attachedText = threading.channelFromAddress(text:address())
	test.truthy(attachedText:push("abc"))
	test.equal(text:pop(), "abc")
	text:close()

	ffi.cdef [[
		typedef struct {
			int id;
			double weight;
		} threading_test_item;
	]]
	---@type threading.Channel<ffi.cdata>
	local items = threading.channel({ type = ffi.typeof("threading_test_item"), capacity = 2 })
	local item = ffi.new("threading_test_item", { id = 7, weight = 2.5 })
	test.truthy(items:push(item))
	local received = items:pop()
	test.equal(received.id, 7)
	test.equal(received.weight, 2.5)
	items:close()
end)

test.it("shares typed channels across threads by upvalue and address", function()
	local channel = threading.channel({ type = "int64_t", capacity = 8 })
	local address = channel:address()
	local worker = threading.spawn(function()
		local lib = require("threading")
		channel:push(11)
		local attached = lib.channelFromAddress(address)
		attached:push(22)
	end)
	worker:join()
	test.equal(channel:take(1000), 11)
	test.equal(channel:take(1000), 22)
	channel:close()
end)

test.it("blocks a typed push while full and wakes it on pop", function()
	local channel = threading.channel({ type = "int64_t", capacity = 1 })
	test.truthy(channel:push(1))
	local handle = threading.spawn(function()
		channel:push(2)
	end)
	threading.sleep(20)
	test.equal(channel:take(1000), 1)
	test.equal(channel:take(1000), 2)
	handle:join()
	channel:close()
end)

test.it("moves typed slots in bulk across ring wrap and blocking", function()
	local channel = threading.channel({ type = "int64_t", capacity = 4 })
	local input = ffi.new("int64_t[3]", 1, 2, 3)
	test.equal(channel:pushMany(input, 3), 3)
	local output = ffi.new("int64_t[2]")
	test.equal(channel:popMany(output, 2), 2)
	test.equal(tonumber(output[0]), 1)
	test.equal(tonumber(output[1]), 2)
	test.equal(channel:pushMany(input, 3), 3)
	local rest = ffi.new("int64_t[4]")
	test.equal(channel:popMany(rest, 4), 4)
	test.equal(tonumber(rest[0]), 3)
	test.equal(tonumber(rest[1]), 1)
	test.equal(tonumber(rest[2]), 2)
	test.equal(tonumber(rest[3]), 3)

	local bounded = threading.channel({ type = "int64_t", capacity = 2 })
	local handle = threading.spawn(function()
		local lib = require("ffi")
		local many = lib.new("int64_t[5]", 10, 20, 30, 40, 50)
		bounded:pushMany(many, 5)
	end)
	local batch = ffi.new("int64_t[2]")
	local total = 0
	for _ = 1, 3 do
		test.truthy(bounded:wait(1000))
		local count = bounded:popMany(batch, 2)
		for item = 0, count - 1 do
			total = total + tonumber(batch[item])
		end
	end
	handle:join()
	test.equal(total, 150)
	bounded:close()
	channel:close()

	local empty = threading.channel({ type = "int64_t", capacity = 2 })
	local other = threading.channelFromAddress(empty:address())
	test.truthy(empty:push(1))
	empty:close()
	test.equal(other:pop(), 1)
	test.equal(other:pop(), nil)
	other:close()
end)

test.it("passes arguments to spawn and parallelFor", function()
	---@param a integer
	---@param b integer
	---@param c integer
	---@return integer
	local function add(a, b, c)
		return a + b + c
	end
	local sum = threading.spawn(add, 10, 20, 12):join()
	test.equal(sum, 42)

	local shared = threading.share("parallel")
	---@param low integer
	---@param high integer
	---@param text threading.Shared
	---@return integer
	local function sumRange(low, high, text)
		if text:string() ~= "parallel" then
			return 0
		end
		local total = 0
		for index = low, high - 1 do
			total = total + index
		end
		return total
	end
	local seen = threading.parallelFor(100, 4, sumRange, shared)
	shared:release()
	test.equal(seen, 4950)
	---@return integer
	local function one()
		return 1
	end
	test.equal(threading.parallelFor(0, 4, one), 0)
	---@param low integer
	---@param high integer
	---@return integer
	local function span(low, high)
		return high - low
	end
	test.equal(threading.parallelFor(3, 8, span), 3)
end)

test.it("maps a range over a pool in chunks and recovers from errors", function()
	---@param value integer
	---@return integer
	local function twice(value)
		return value * 2
	end
	local pool = threading.pool(2, twice)
	test.equal(pool:map(0, 99), 9900)
	test.equal(pool:map(5, 4), 0)
	test.equal(select(1, assert(pool:run(7)):join()), 14)
	pool:close()

	---@param value integer
	---@return integer
	local function failAtTwo(value)
		if value == 2 then
			error("map failed")
		end
		return value
	end
	local failing = threading.pool(1, failAtTwo)
	local ok, err = pcall(failing.map, failing, 0, 5)
	test.falsy(ok)
	test.truthy(tostring(err):find("map failed", 1, true), tostring(err))
	test.equal(select(1, assert(failing:run(3)):join()), 3)
	failing:close()
end)

test.it("keeps a channel alive while a worker takes from it after close", function()
	local jobs = threading.channel()
	local worker = threading.spawn(function()
		local total = 0
		while true do
			local value = jobs:take()
			if value == nil then
				break
			end
			total = total + value
		end
		return total
	end)
	jobs:push(1)
	jobs:push(2)
	jobs:close()
	test.equal(worker:join(), 3)
end)

test.it("drains a closed channel when the worker starts taking afterwards", function()
	local jobs = threading.channel()
	local gate = threading.channel()
	local worker = threading.spawn(function()
		gate:take()
		local total = 0
		while true do
			local value = jobs:take()
			if value == nil then
				break
			end
			total = total + value
		end
		return total
	end)
	jobs:push(10)
	jobs:push(20)
	jobs:close()
	gate:push(true)
	test.equal(worker:join(), 30)
end)

--- Whether no more than `count` threads are left within `milliseconds`.
---@param count integer
---@param milliseconds integer
---@return boolean
local function settlesTo(count, milliseconds)
	for _ = 1, milliseconds / 5 do
		if threading.workers() <= count then return true end
		threading.sleep(5)
	end
	return threading.workers() <= count
end

test.it("gives an idle thread and its state back, and runs a later job on a new one", function()
	-- Threads the tests before this one left idle are taken by these jobs, so that every thread
	-- counted below starts waiting with the short idle time.
	threading.idleAfter(50)
	local taken = {}
	for index = 1, threading.workers() + 1 do taken[index] = threading.spawn(slow, index) end
	for index = 1, #taken do test.equal(assert(taken[index]):join(), index) end
	test.truthy(settlesTo(0, 5000), "idle threads were kept")

	test.equal(threading.spawn(double, 21):join(), 42)
	local pool = threading.pool(2, double)
	test.equal(pool:map(1, 10), 110)
	pool:close()
	test.truthy(settlesTo(0, 5000), "a closed pool's threads were kept")
	threading.idleAfter(10000)
end)

test.it("keeps a thread's state for work that comes before its idle time is over", function()
	threading.idleAfter(10000)
	---@return number
	local function calls()
		local loaded = package.loaded --[[@as table<string, number>]]
		local seen = loaded["threading.test.calls"] or 0
		loaded["threading.test.calls"] = seen + 1
		return seen + 1
	end
	test.equal(threading.spawn(calls):join(), 1)
	threading.sleep(100)
	test.equal(threading.spawn(calls):join(), 2)
	test.equal(threading.workers(), 1)
end)

test.it("runs every job handed over as its thread's idle time runs out", function()
	threading.idleAfter(1)
	local total = 0
	for index = 1, 400 do
		total = total + threading.spawn(double, index):join()
		if index % 2 == 0 then threading.sleep(1) end
	end
	test.equal(total, 400 * 401)
	test.truthy(settlesTo(0, 5000), "threads were left behind")
	threading.idleAfter(10000)
end)
