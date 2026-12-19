-- LuaJIT side of the threading comparison; compare.c mirrors these workloads.
-- A spawned function cannot capture Lua functions, so worker bodies inline the small
-- helper their workload needs.
local ffi = require("ffi")
local threading = require("threading")

ffi.cdef [[
	typedef struct {
		long tv_sec;
		long tv_nsec;
	} compare_timespec;
	int clock_gettime(int clock, compare_timespec* out);
]]

local MONOTONIC = jit.os == "OSX" and 6 or 1
local clock = ffi.new("compare_timespec")

---@return number
local function now()
	ffi.C.clock_gettime(MONOTONIC, clock)
	return tonumber(clock.tv_sec) + tonumber(clock.tv_nsec) * 1e-9
end

local PRIME_LIMIT = 5000000
local TASK_COUNT = 100000
local TASK_ROUNDS = 100
local TASK_BATCH_SIZE = 100
local MESSAGE_INT_COUNT = 1000000
local MESSAGE_STRING_COUNT = 200000
local SPAWN_COUNT = 2000
local LARGE_BYTES = 16 * 1024 * 1024
local LARGE_COUNT = LARGE_BYTES / 8

-- ── 1. CPU-bound prime counting ───────────────────────────────────────────────

---@param threads integer
---@return number, number
local function run_primes(threads)
	local started = now()
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local low = math.floor(PRIME_LIMIT * index / threads)
		local high = math.floor(PRIME_LIMIT * (index + 1) / threads)
		if low < 2 then
			low = 2
		end
		handles[index + 1] = threading.spawn(function()
			---@param n integer
			---@return boolean
			local function is_prime(n)
				if n < 2 then
					return false
				end
				if n % 2 == 0 then
					return n == 2
				end
				local d = 3
				while d * d <= n do
					if n % d == 0 then
						return false
					end
					d = d + 2
				end
				return true
			end
			---@param first integer
			---@param last integer
			---@return integer
			local function count_primes(first, last)
				local count = 0
				for n = first, last - 1 do
					if is_prime(n) then
						count = count + 1
					end
				end
				return count
			end
			return count_primes(low, high)
		end)
	end
	local total = 0
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing prime handle")
		end
		total = total + handle:join()
	end
	return total, now() - started
end

-- ── 2. Fine-grained tasks ─────────────────────────────────────────────────────

---@param seed integer
---@return integer
local function tiny_task(seed)
	local total = 0
	for i = 1, TASK_ROUNDS do
		total = total + i * i + seed
	end
	return total
end

---@param threads integer
---@return number, number
local function run_fine_tasks_pool(threads)
	local started = now()
	local pool = threading.pool(threads, tiny_task)
	local active = 0
	local next_seed = 0
	local total = 0
	while next_seed < TASK_COUNT or active > 0 do
		while next_seed < TASK_COUNT do
			local handle = pool:run(next_seed)
			if handle == nil then
				break
			end
			active = active + 1
			next_seed = next_seed + 1
		end
		if active > 0 then
			local handle = pool:wait()
			if handle == nil then
				error("missing pool handle")
			end
			total = total + handle:join()
			active = active - 1
		end
	end
	pool:close()
	return total, now() - started
end

---@param threads integer
---@return number, number
local function run_fine_tasks_pool_poll(threads)
	local started = now()
	local pool = threading.pool(threads, tiny_task)
	---@type threading.PoolHandle[]
	local active = {}
	local next_seed = 0
	local total = 0
	while next_seed < TASK_COUNT or #active > 0 do
		while next_seed < TASK_COUNT do
			local handle = pool:run(next_seed)
			if handle == nil then
				break
			end
			active[#active + 1] = handle
			next_seed = next_seed + 1
		end
		local index = 1
		while index <= #active do
			local handle = active[index]
			if handle == nil then
				error("missing active pool handle")
			elseif handle:done() then
				total = total + handle:join()
				table.remove(active, index)
			else
				index = index + 1
			end
		end
	end
	pool:close()
	return total, now() - started
end

---@param threads integer
---@return number, number
local function run_fine_tasks_pool_map(threads)
	local pool = threading.pool(threads, tiny_task)
	pool:map(0, threads - 1)
	local started = now()
	local total = pool:map(0, TASK_COUNT - 1)
	local seconds = now() - started
	pool:close()
	return total, seconds
end

---@param threads integer
---@return number, number
local function run_fine_tasks_channels(threads)
	local started = now()
	---@type threading.Channel<integer[]>[]
	local inboxes = {}
	---@type threading.Channel<integer>[]
	local outboxes = {}
	---@type threading.Handle[]
	local handles = {}
	for index = 1, threads do
		---@type threading.Channel<integer[]>
		local inbox = threading.channel()
		---@type threading.Channel<integer>
		local outbox = threading.channel()
		inboxes[index] = inbox
		outboxes[index] = outbox
		handles[index] = threading.spawn(function()
			---@param seed integer
			---@return integer
			local function tiny_task(seed)
				local total = 0
				for i = 1, TASK_ROUNDS do
					total = total + i * i + seed
				end
				return total
			end
			while inbox:wait(math.huge) do
				local popped = inbox:pop()
				if type(popped) == "table" then
					---@type integer[]
					local batch = popped
					if #batch == 0 then
						break
					end
					local subtotal = 0
					for item = 1, #batch do
						subtotal = subtotal + tiny_task(batch[item])
					end
					outbox:push(subtotal)
				end
			end
			outbox:close()
		end)
	end
	local batch_count = math.floor(TASK_COUNT / TASK_BATCH_SIZE)
	for batch_index = 0, batch_count - 1 do
		---@type integer[]
		local batch = {}
		local base = batch_index * TASK_BATCH_SIZE
		for item = 1, TASK_BATCH_SIZE do
			batch[item] = base + item - 1
		end
		local inbox = inboxes[(batch_index % threads) + 1]
		if inbox == nil then
			error("missing worker inbox")
		end
		inbox:push(batch)
	end
	---@type integer[]
	local stop = {}
	for index = 1, threads do
		local inbox = inboxes[index]
		if inbox == nil then
			error("missing worker inbox")
		end
		inbox:push(stop)
	end
	local total = 0
	for index = 1, threads do
		local outbox = outboxes[index]
		if outbox == nil then
			error("missing worker outbox")
		end
		while outbox:wait(math.huge) do
			local value = outbox:pop()
			if value ~= nil then
				total = total + value
			end
		end
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing worker handle")
		end
		handle:join()
		local outbox = outboxes[index]
		if outbox == nil then
			error("missing worker outbox")
		end
		outbox:close()
		local inbox = inboxes[index]
		if inbox == nil then
			error("missing worker inbox")
		end
		inbox:close()
	end
	return total, now() - started
end

-- ── 3. Message passing ────────────────────────────────────────────────────────

---@param threads integer
---@return number, number
local function run_messages_int(threads)
	local started = now()
	---@type threading.Channel<integer>
	local channel = threading.channel()
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local base = math.floor(MESSAGE_INT_COUNT * index / threads)
		local limit = math.floor(MESSAGE_INT_COUNT * (index + 1) / threads)
		handles[index + 1] = threading.spawn(function()
			for value = base + 1, limit do
				channel:push(value)
			end
		end)
	end
	local received = 0
	local checksum = 0
	while received < MESSAGE_INT_COUNT do
		local value = channel:take()
		if value ~= nil then
			checksum = checksum + value
			received = received + 1
		end
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing producer handle")
		end
		handle:join()
	end
	channel:close()
	return checksum, now() - started
end

---@param threads integer
---@return number, number
local function run_messages_int_typed(threads)
	local started = now()
	local channel = threading.channel({ type = "int64_t", capacity = MESSAGE_INT_COUNT })
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local base = math.floor(MESSAGE_INT_COUNT * index / threads)
		local limit = math.floor(MESSAGE_INT_COUNT * (index + 1) / threads)
		handles[index + 1] = threading.spawn(function()
			for value = base + 1, limit do
				channel:push(value)
			end
		end)
	end
	local received = 0
	local checksum = 0
	while received < MESSAGE_INT_COUNT do
		local value = channel:take()
		if value ~= nil then
			checksum = checksum + value
			received = received + 1
		end
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing producer handle")
		end
		handle:join()
	end
	channel:close()
	return checksum, now() - started
end

local INT_BATCH = 1024

---@param threads integer
---@return number, number
local function run_messages_int_typed_bulk(threads)
	---@type threading.Handle[]
	local warm = {}
	for index = 1, threads do
		warm[index] = threading.spawn(function() require("threading") end)
	end
	for index = 1, threads do
		local handle = warm[index]
		if handle ~= nil then handle:join() end
	end
	local started = now()
	local channel = threading.channel({ type = "int64_t", capacity = MESSAGE_INT_COUNT })
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local base = math.floor(MESSAGE_INT_COUNT * index / threads)
		local limit = math.floor(MESSAGE_INT_COUNT * (index + 1) / threads)
		handles[index + 1] = threading.spawn(function()
			local lib = require("ffi")
			local batch = lib.new("int64_t[?]", INT_BATCH)
			local value = base + 1
			while value <= limit do
				local count = math.min(INT_BATCH, limit - value + 1)
				for item = 0, count - 1 do
					batch[item] = value + item
				end
				assert(channel:pushMany(batch, count) == count)
				value = value + count
			end
		end)
	end
	local batch = ffi.new("int64_t[?]", INT_BATCH)
	local received = 0
	local checksum = 0
	while received < MESSAGE_INT_COUNT do
		local count = channel:popMany(batch, INT_BATCH)
		if count == 0 then
			channel:wait(math.huge)
			count = channel:popMany(batch, INT_BATCH)
		end
		for item = 0, count - 1 do
			checksum = checksum + batch[item]
		end
		received = received + count
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing producer handle")
		end
		handle:join()
	end
	channel:close()
	return tonumber(checksum), now() - started
end

---@param threads integer
---@return number, number
local function run_messages_int_poll(threads)
	local started = now()
	---@type threading.Channel<integer>
	local channel = threading.channel()
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local base = math.floor(MESSAGE_INT_COUNT * index / threads)
		local limit = math.floor(MESSAGE_INT_COUNT * (index + 1) / threads)
		handles[index + 1] = threading.spawn(function()
			for value = base + 1, limit do
				channel:push(value)
			end
		end)
	end
	local received = 0
	local checksum = 0
	while received < MESSAGE_INT_COUNT do
		channel:wait(math.huge)
		local value = channel:pop()
		if value ~= nil then
			checksum = checksum + value
			received = received + 1
		end
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing producer handle")
		end
		handle:join()
	end
	channel:close()
	return checksum, now() - started
end

---@param threads integer
---@return number, number
local function run_messages_string(threads)
	local started = now()
	---@type threading.Channel<string>
	local channel = threading.channel()
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local base = math.floor(MESSAGE_STRING_COUNT * index / threads)
		local limit = math.floor(MESSAGE_STRING_COUNT * (index + 1) / threads)
		handles[index + 1] = threading.spawn(function()
			for value = base + 1, limit do
				channel:push(string.format("item%012d", value))
			end
		end)
	end
	local received = 0
	local checksum = 0
	while received < MESSAGE_STRING_COUNT do
		local value = channel:take()
		if type(value) == "string" then
			for index = 1, #value do
				checksum = checksum + string.byte(value, index)
			end
			received = received + 1
		end
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing producer handle")
		end
		handle:join()
	end
	channel:close()
	return checksum, now() - started
end

---@param threads integer
---@return number, number
local function run_messages_string_typed(threads)
	local started = now()
	local channel = threading.channel({ type = "string", length = 16, capacity = MESSAGE_STRING_COUNT })
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local base = math.floor(MESSAGE_STRING_COUNT * index / threads)
		local limit = math.floor(MESSAGE_STRING_COUNT * (index + 1) / threads)
		handles[index + 1] = threading.spawn(function()
			for value = base + 1, limit do
				channel:push(string.format("item%012d", value))
			end
		end)
	end
	local received = 0
	local checksum = 0
	while received < MESSAGE_STRING_COUNT do
		local value = channel:take()
		if type(value) == "string" then
			for index = 1, #value do
				checksum = checksum + string.byte(value, index)
			end
			received = received + 1
		end
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing producer handle")
		end
		handle:join()
	end
	channel:close()
	return checksum, now() - started
end

---@param threads integer
---@return number, number
local function run_messages_string_poll(threads)
	local started = now()
	---@type threading.Channel<string>
	local channel = threading.channel()
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local base = math.floor(MESSAGE_STRING_COUNT * index / threads)
		local limit = math.floor(MESSAGE_STRING_COUNT * (index + 1) / threads)
		handles[index + 1] = threading.spawn(function()
			for value = base + 1, limit do
				channel:push(string.format("item%012d", value))
			end
		end)
	end
	local received = 0
	local checksum = 0
	while received < MESSAGE_STRING_COUNT do
		channel:wait(math.huge)
		local value = channel:pop()
		if type(value) == "string" then
			for index = 1, #value do
				checksum = checksum + string.byte(value, index)
			end
			received = received + 1
		end
	end
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing producer handle")
		end
		handle:join()
	end
	channel:close()
	return checksum, now() - started
end

-- ── 4. Spawn latency ──────────────────────────────────────────────────────────

---@param threads integer
---@return number, number
local function run_spawn_latency(threads)
	local started = now()
	local total = 0
	local batches = math.floor(SPAWN_COUNT / threads)
	for _ = 1, batches do
		---@type threading.Handle[]
		local handles = {}
		for index = 1, threads do
			handles[index] = threading.spawn(function() end)
		end
		for index = 1, threads do
			local handle = handles[index]
			if handle == nil then
				error("missing spawn handle")
			end
			handle:join()
			total = total + 1
		end
	end
	return total, now() - started
end

-- ── 5. Shared data / large input ──────────────────────────────────────────────

---@param threads integer
---@return number, number
local function run_large_copy(threads)
	local data = ffi.new("double[?]", LARGE_COUNT)
	for index = 0, LARGE_COUNT - 1 do
		data[index] = index
	end
	local bytes = ffi.string(data, LARGE_BYTES)
	local started = now()
	local per = math.floor(LARGE_COUNT / threads)
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local low = index * per
		local high = math.min((index + 1) * per, LARGE_COUNT)
		local chunk = string.sub(bytes, low * 8 + 1, high * 8)
		local count = high - low
		handles[index + 1] = threading.spawn(function()
			local lib = require("ffi")
			local pointer = lib.cast("const double*", chunk)
			local sum = 0.0
			for item = 0, count - 1 do
				sum = sum + pointer[item]
			end
			return sum
		end)
	end
	local total = 0.0
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing large handle")
		end
		total = total + handle:join()
	end
	return total, now() - started
end

---@param threads integer
---@return number, number
local function run_large_zero(threads)
	local data = ffi.new("double[?]", LARGE_COUNT)
	for index = 0, LARGE_COUNT - 1 do
		data[index] = index
	end
	local started = now()
	local per = math.floor(LARGE_COUNT / threads)
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local low = index * per
		local high = math.min((index + 1) * per, LARGE_COUNT)
		local count = high - low
		local address = ffi.cast("uintptr_t", data + low)
		handles[index + 1] = threading.spawn(function()
			local lib = require("ffi")
			local pointer = lib.cast("const double*", address)
			local sum = 0.0
			for item = 0, count - 1 do
				sum = sum + pointer[item]
			end
			return sum
		end)
	end
	local total = 0.0
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing large handle")
		end
		total = total + handle:join()
	end
	return total, now() - started
end

---@param threads integer
---@return number, number
local function run_large_parallel(threads)
	local data = ffi.new("double[?]", LARGE_COUNT)
	for index = 0, LARGE_COUNT - 1 do
		data[index] = index
	end
	local shared = threading.share(data)
	local started = now()
	---@param low integer
	---@param high integer
	---@param view threading.Shared
	---@return number
	local function sumChunk(low, high, view)
		local lib = require("ffi")
		local pointer = lib.cast("const double*", view:pointer())
		local sum = 0.0
		for item = low, high - 1 do
			sum = sum + pointer[item]
		end
		return sum
	end
	local total = threading.parallelFor(LARGE_COUNT, threads, sumChunk, shared)
	shared:release()
	return total, now() - started
end

---@param threads integer
---@return number, number
local function run_large_shared(threads)
	local data = ffi.new("double[?]", LARGE_COUNT)
	for index = 0, LARGE_COUNT - 1 do
		data[index] = index
	end
	local shared = threading.share(data)
	local started = now()
	local per = math.floor(LARGE_COUNT / threads)
	---@type threading.Handle[]
	local handles = {}
	for index = 0, threads - 1 do
		local low = index * per
		local high = math.min((index + 1) * per, LARGE_COUNT)
		local count = high - low
		handles[index + 1] = threading.spawn(function()
			local lib = require("ffi")
			local pointer = lib.cast("const double*", shared:pointer())
			local sum = 0.0
			for item = 0, count - 1 do
				sum = sum + pointer[low + item]
			end
			return sum
		end)
	end
	local total = 0.0
	for index = 1, threads do
		local handle = handles[index]
		if handle == nil then
			error("missing large handle")
		end
		total = total + handle:join()
	end
	shared:release()
	return total, now() - started
end

local workload = assert(arg[1])
local threads = tonumber(arg[2] or "1")
assert(threads ~= nil)
local value = 0
local seconds = 0
if workload == "primes" then
	value, seconds = run_primes(threads)
elseif workload == "tasks_pool" then
	value, seconds = run_fine_tasks_pool(threads)
elseif workload == "tasks_pool_poll" then
	value, seconds = run_fine_tasks_pool_poll(threads)
elseif workload == "tasks_pool_map" then
	value, seconds = run_fine_tasks_pool_map(threads)
elseif workload == "tasks_channels" then
	value, seconds = run_fine_tasks_channels(threads)
elseif workload == "messages_int" then
	value, seconds = run_messages_int(threads)
elseif workload == "messages_int_poll" then
	value, seconds = run_messages_int_poll(threads)
elseif workload == "messages_int_typed" then
	value, seconds = run_messages_int_typed(threads)
elseif workload == "messages_int_typed_bulk" then
	value, seconds = run_messages_int_typed_bulk(threads)
elseif workload == "messages_string" then
	value, seconds = run_messages_string(threads)
elseif workload == "messages_string_poll" then
	value, seconds = run_messages_string_poll(threads)
elseif workload == "messages_string_typed" then
	value, seconds = run_messages_string_typed(threads)
elseif workload == "spawn" then
	value, seconds = run_spawn_latency(threads)
elseif workload == "large_copy" then
	value, seconds = run_large_copy(threads)
elseif workload == "large_shared" then
	value, seconds = run_large_shared(threads)
elseif workload == "large_parallel" then
	value, seconds = run_large_parallel(threads)
elseif workload == "large_zero" then
	value, seconds = run_large_zero(threads)
else
	error("unknown workload: " .. workload)
end
print(string.format("result %.0f time %.9f", value, seconds))
