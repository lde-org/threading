-- Threads for LuaJIT: functions in their own Lua states, channels, pools and pinned shared memory.
local ffi = require("ffi")
local buffer = require("string.buffer")
local native = require("threading.native")
local lib = native.lib
local api = native.api
local startJob = lib.threading_start
local doneJob = lib.threading_done
local joinJob = lib.threading_join
local freeJob = lib.threading_job_free
local detachJob = lib.threading_detach
local channelNew = lib.threading_channel_new
local channelTypedNew = lib.threading_channel_new_typed
local channelRef = lib.threading_channel_ref
local channelUnref = lib.threading_channel_unref
local channelClose = lib.threading_channel_close
local channelPush = lib.threading_channel_push
local channelPushSlot = lib.threading_channel_push_slot
local channelPushString = lib.threading_channel_push_string
local channelPushMany = lib.threading_channel_push_many
local channelPopSlot = lib.threading_channel_pop_slot
local channelPopWaitSlot = lib.threading_channel_pop_wait_slot
local channelPopMany = lib.threading_channel_pop_many
local channelPop = lib.threading_channel_pop
local channelPopWait = lib.threading_channel_pop_wait
local channelDrain = lib.threading_channel_drain
local messageFree = lib.threading_message_free
local channelWait = lib.threading_channel_wait
local channelCount = lib.threading_channel_count
local ownerNew = lib.threading_owner_new
local ownerFree = lib.threading_owner_free
local sharedNew = lib.threading_shared_new
local sharedRef = lib.threading_shared_ref
local sharedUnref = lib.threading_shared_unref
local sharedCollect = lib.threading_shared_collect
local sharedNext = lib.threading_shared_next
local sharedFree = lib.threading_shared_free
local sharedData = lib.threading_shared_data
local sharedSize = lib.threading_shared_size
local sleepMs = lib.threading_sleep
---@type { instance: (fun(): integer?), giveFile: fun(instance: integer, path: string): boolean, isInstance: fun(): boolean }?
local browser
if jit.arch == "wasm32" then
	local web = require("threading.web")
	browser = web
	local waiting = web.functions(lib)
	joinJob, sleepMs, channelWait = waiting.join, waiting.sleep, waiting.wait
	channelPopWait, channelPopWaitSlot = waiting.popWait, waiting.popWaitSlot
	channelPushSlot, channelPushString, channelPushMany = waiting.pushSlot, waiting.pushString, waiting.pushMany
	web.runBetweenFrames(lib)
end
local unpack = unpack
local floor = math.floor
local max = math.max
local huge = math.huge
local writer = buffer.new()
local reader = buffer.new()
local wReset = writer.reset
local wEncode = writer.encode
local wRef = writer.ref
local rSet = reader.set
local rDecode = reader.decode
local ChannelPointer = ffi.typeof("threading_channel*")
local SharedPointer = ffi.typeof("threading_shared*")
local sizeOfSizeT = ffi.sizeof("size_t")
local scalarTypes = {}
for _, name in ipairs({
	"int8_t", "uint8_t", "int16_t", "uint16_t", "int32_t", "uint32_t", "int64_t", "uint64_t",
	"float", "double", "int", "unsigned", "long", "short", "size_t", "intptr_t", "uintptr_t", "char",
}) do scalarTypes[name] = true end
---@class threading.ChannelTypes
---@field int8_t ffi.int8_t
---@field uint8_t ffi.uint8_t
---@field int16_t ffi.int16_t
---@field uint16_t ffi.uint16_t
---@field int32_t ffi.int32_t
---@field uint32_t ffi.uint32_t
---@field int64_t ffi.int64_t
---@field uint64_t ffi.uint64_t
---@field float ffi.float
---@field double ffi.double
---@field int ffi.int
---@field unsigned ffi.unsigned
---@field long ffi.long
---@field short ffi.short
---@field size_t ffi.size_t
---@field intptr_t ffi.intptr_t
---@field uintptr_t ffi.uintptr_t
---@field char ffi.char
---@field string string
---@class threading.Pack
---@field n integer
---@field [integer] unknown

local threading = {}
local addressScratch = ffi.new("void*[1]")
local pointerSize = ffi.sizeof("void*")
local drainCountScratch = ffi.new("int[1]")
---@param pointer ffi.ptr<threading_channel>|ffi.ptr<threading_shared>
local function addressOf(pointer)
	addressScratch[0] = pointer
	return ffi.string(addressScratch, pointerSize)
end

local owner = ownerNew()
assert(owner ~= nil, "threading: out of memory")
owner = ffi.gc(owner, ownerFree)
---@type table<string, unknown>
local pins = {}
local function collectPins()
	local record = sharedCollect(owner)
	while record ~= nil do
		local nextRecord = sharedNext(record)
		pins[addressOf(record)] = nil
		sharedFree(record)
		record = nextRecord
	end
end

---@class threading.Shared
---@field ptr ffi.ptr<threading_shared>?
---@field _size integer
local Shared = {}
Shared.__index = Shared
---@type threading.Shared[]
local jobShared = {}
---@param shared threading.Shared
local function trackShared(shared)
	if debug.getregistry()["threading.inJob"] == true then
		jobShared[#jobShared + 1] = shared
	end
end

local function releaseJobShared()
	for index = 1, #jobShared do
		jobShared[index]:release()
	end
	jobShared = {}
end

function threading._releaseJobShared()
	releaseJobShared()
end

---@param record ffi.ptr<threading_shared>
local function makeShared(record)
	local shared = setmetatable({ ptr = ffi.gc(record, sharedUnref), _size = tonumber(sharedSize(record)) }, Shared)
	trackShared(shared)
	return shared
end

---@param address string
local function sharedFromAddress(address)
	assert(#address == pointerSize, "threading: a shared address is the size of a pointer")
	ffi.copy(addressScratch, address, pointerSize)
	return makeShared(ffi.cast(SharedPointer, addressScratch[0]))
end

---@param address unknown
function threading._sharedFromAddress(address)
	assert(type(address) == "string", "threading: malformed message")
	return sharedFromAddress(address)
end

---@param value unknown
---@param length number?
function threading.share(value, length)
	collectPins()
	local pointer
	local size
	if type(value) == "string" then
		pointer = ffi.cast("void*", ffi.cast("const char*", value))
		size = #value
	else
		assert(type(value) == "cdata", "threading: share needs a string or cdata")
		pointer = ffi.cast("void*", value)
		if length ~= nil then
			size = floor(length)
		else
			local sized, bytes = pcall(ffi.sizeof, value)
			local computed = sized and tonumber(bytes) or nil
			assert(computed ~= nil, "threading: share needs a cdata value with a known size")
			size = floor(computed)
		end
	end
	local record = sharedNew(owner, pointer, size)
	assert(record ~= nil, "threading: out of memory")
	pins[addressOf(record)] = value
	local shared = setmetatable({ ptr = ffi.gc(record, sharedUnref), _size = size }, Shared)
	trackShared(shared)
	return shared
end

function threading.collect()
	collectPins()
end

---@param shared threading.Shared
local function sharedRecord(shared)
	local record = shared.ptr
	assert(record ~= nil, "threading: shared memory was released")
	return record
end

function Shared:pointer()
	return ffi.cast("const char*", sharedData(sharedRecord(self)))
end

function Shared:size()
	return self._size
end

function Shared:string()
	return ffi.string(sharedData(sharedRecord(self)), self._size)
end

function Shared:release()
	local record = self.ptr
	if record == nil then
		return
	end
	self.ptr = nil
	ffi.gc(record, nil)
	sharedUnref(record)
end

---@type ffi.ptr<threading_shared>[]
local pendingShared = {}
local pendingSharedCount = 0
local function clearPendingShared()
	for index = 1, pendingSharedCount do
		pendingShared[index] = nil
	end
	pendingSharedCount = 0
end

---@param record ffi.ptr<threading_shared>
local function notePendingShared(record)
	pendingSharedCount = pendingSharedCount + 1
	pendingShared[pendingSharedCount] = record
end

local function refPendingShared()
	for index = 1, pendingSharedCount do
		sharedRef(pendingShared[index])
	end
end

local function unrefPendingShared()
	for index = 1, pendingSharedCount do
		sharedUnref(pendingShared[index])
	end
end

---@type ffi.ptr<threading_channel>[]
local pendingChannels = {}
local pendingChannelCount = 0
-- The browser's instance the code being written is for: it is told a channel's link, as an address
-- means nothing there.
---@type integer?
local instanceFor
local function clearPendingChannels()
	for index = 1, pendingChannelCount do
		pendingChannels[index] = nil
	end
	pendingChannelCount = 0
end

---@param record ffi.ptr<threading_channel>
local function notePendingChannel(record)
	pendingChannelCount = pendingChannelCount + 1
	pendingChannels[pendingChannelCount] = record
end

local function refPendingChannels()
	for index = 1, pendingChannelCount do
		channelRef(pendingChannels[index])
	end
end

local function unrefPendingChannels()
	for index = 1, pendingChannelCount do
		channelUnref(pendingChannels[index])
	end
end

---@param value unknown
local function expectString(value)
	assert(type(value) == "string", "threading: malformed message")
	return value
end

---@class threading.Channel<T>
---@field ptr ffi.ptr<threading_channel>?
---@field addr string
---@field kind string?
---@field typeName string?
---@field elemSize integer?
---@field scratch ffi.array<ffi.uint64_t>?
---@field field ffi.dynamic*?
---@field lenField ffi.dynamic*?
---@field bytes ffi.ptr<ffi.char>?
---@field ctype ffi.ctype<ffi.dynamic*>?
local Channel = {}
Channel.__index = Channel
---@param value unknown
---@param label string
local function writeEntry(value, label)
	if type(value) == "table" then
		if getmetatable(value) == Channel then
			local record = value.ptr
			assert(record ~= nil, label .. " is a closed channel")
			if instanceFor ~= nil then
				local link = lib.threading_link(record, instanceFor) --[[@as integer]]
				assert(link ~= 0, label .. " is a channel that is typed, in use, or handed to another thread")
				wEncode(writer, 3)
				wEncode(writer, link)
				return
			end
			wEncode(writer, 1)
			wEncode(writer, expectString(value.addr))
			notePendingChannel(record)
			return
		end
		if getmetatable(value) == Shared then
			local record = value.ptr
			assert(record ~= nil, label .. " is released shared memory")
			assert(instanceFor == nil, label .. " is shared memory, and an isolated thread shares none")
			wEncode(writer, 2)
			wEncode(writer, addressOf(record))
			wEncode(writer, addressOf(ffi.cast("threading_shared*", value:pointer())))
			wEncode(writer, value:size())
			notePendingShared(record)
			return
		end
		wEncode(writer, 0)
		wEncode(writer, value)
	elseif type(value) == "cdata" then
		wEncode(writer, 0)
		local ok, err = pcall(wEncode, writer, value)
		if not ok then
			error(err, 0)
		end
	elseif type(value) == "nil" or type(value) == "boolean" or type(value) == "number" or type(value) == "string" then
		wEncode(writer, 0)
		wEncode(writer, value)
	else
		error(label .. " cannot be copied to a thread: it is a " .. type(value), 0)
	end
end

---@param value unknown
local function expectInteger(value)
	assert(type(value) == "number", "threading: malformed message")
	return floor(value)
end

---@param options unknown
---@return string, string?, integer, integer, string, ffi.ctype<ffi.dynamic*>?
local function typedSetup(options)
	assert(type(options) == "table", "threading: a channel spec is a table")
	local option = options.type
	local capacity = options.capacity
	if capacity == nil then
		capacity = 1024
	else
		assert(type(capacity) == "number" and capacity >= 1 and capacity % 1 == 0, "threading: a channel capacity is a positive whole number")
	end
	capacity = floor(capacity)
	if type(option) == "string" then
		if option == "string" then
			local length = options.length
			assert(type(length) == "number" and length >= 0 and length % 1 == 0, "threading: a string channel needs a whole length")
			length = floor(length)
			return "string", "string", sizeOfSizeT + length, capacity, "TCs" .. tostring(length) .. ":", nil
		end
		assert(scalarTypes[option], "threading: unknown channel type")
		return "scalar", option, ffi.sizeof(option), capacity, "TCn" .. option .. ":", nil
	end
	assert(type(option) == "cdata", "threading: unknown channel type")
	local name = tostring(option):match("^ctype<(.*)>$")
	if name ~= nil and scalarTypes[name] then
		return "scalar", name, ffi.sizeof(option), capacity, "TCn" .. name .. ":", nil
	end
	return "struct", nil, ffi.sizeof(option), capacity, "TCx" .. tostring(ffi.sizeof(option)) .. ":", option
end

---@param channel threading.Channel<unknown>
---@param kind string
---@param typeName string?
---@param elemSize integer
---@param ctype ffi.ctype<ffi.dynamic*>?
local function typedFields(channel, kind, typeName, elemSize, ctype)
	channel.kind = kind
	channel.typeName = typeName
	channel.elemSize = elemSize
	channel.ctype = ctype
	local scratch = ffi.new("uint64_t[?]", floor((elemSize + 7) / 8))
	channel.scratch = scratch
	if kind == "scalar" then
		channel.field = ffi.cast(assert(typeName) .. "*", scratch)
	elseif kind == "string" then
		channel.lenField = ffi.cast("size_t*", scratch)
		channel.bytes = ffi.cast("const char*", scratch) + sizeOfSizeT
	end
end

---@param channel threading.Channel<unknown>
local function takeTyped(channel)
	if channel.kind == "scalar" then
		return tonumber(assert(channel.field)[0])
	end
	if channel.kind == "string" then
		return ffi.string(assert(channel.bytes), assert(tonumber(assert(channel.lenField)[0])))
	end
	local value = ffi.new(assert(channel.ctype))
	ffi.copy(ffi.cast("void*", value), ffi.cast("void*", assert(channel.scratch)), assert(channel.elemSize))
	return value
end

--- A queue of string.buffer messages, or a typed ring buffer when given options.
---@overload fun(): threading.Channel<unknown>
---@overload fun<K: keyof threading.ChannelTypes>(options: { type: K, capacity: integer?, length: integer? }): threading.Channel<threading.ChannelTypes[K]>
---@overload fun<T>(options: { type: ffi.ctype<T>, capacity: integer? }): threading.Channel<T>
---@param options { type: (keyof threading.ChannelTypes)|ffi.ctype<unknown>, capacity: integer?, length: integer? }?
function threading.channel(options)
	if options == nil then
		local pointer = channelNew()
		assert(pointer ~= nil, "threading: out of memory")
		return setmetatable({ ptr = ffi.gc(pointer, channelUnref), addr = addressOf(pointer) }, Channel)
	end
	local kind, typeName, elemSize, capacity, header, ctype = typedSetup(options)
	local pointer = channelTypedNew(elemSize, capacity)
	assert(pointer ~= nil, "threading: out of memory")
	local channel = setmetatable({ ptr = ffi.gc(pointer, channelUnref), addr = header .. addressOf(pointer) }, Channel)
	typedFields(channel, kind, typeName, elemSize, ctype)
	return channel
end

--- Attaches to a channel another thread made; typed addresses rebuild the typed handle.
---@generic T
---@param address string
---@return threading.Channel<T>
function threading.channelFromAddress(address)
	if #address == pointerSize then
		ffi.copy(addressScratch, address, pointerSize)
		local pointer = ffi.cast(ChannelPointer, addressScratch[0])
		channelRef(pointer)
		return setmetatable({ ptr = ffi.gc(pointer, channelUnref), addr = address }, Channel)
	end
	assert(address:sub(1, 2) == "TC", "threading: a channel address is the size of a pointer")
	local marker = address:sub(3, 3)
	local colon = address:find(":", 4, true)
	assert(colon ~= nil and #address == colon + pointerSize, "threading: malformed channel address")
	ffi.copy(addressScratch, ffi.cast("const char*", address) + colon, pointerSize)
	local pointer = ffi.cast(ChannelPointer, addressScratch[0])
	channelRef(pointer)
	local channel = setmetatable({ ptr = ffi.gc(pointer, channelUnref), addr = address }, Channel)
	local text = address:sub(4, assert(colon) - 1)
	if marker == "s" then
		local length = tonumber(text)
		assert(length ~= nil and length >= 0, "threading: malformed channel address")
		typedFields(channel, "string", "string", sizeOfSizeT + floor(assert(length)), nil)
	elseif marker == "n" then
		assert(scalarTypes[text], "threading: malformed channel address")
		typedFields(channel, "scalar", text, ffi.sizeof(text), nil)
	else
		error("threading: malformed channel address", 2)
	end
	return channel
end

--- This side's end of a channel an isolated thread was handed.
---@param link integer
function threading._linked(link)
	local pointer = lib.threading_linked(0, link) --[[@as ffi.ptr<threading_channel>?]]
	assert(pointer ~= nil, "threading: out of memory")
	return threading.channelFromAddress(addressOf(pointer))
end

function Channel:address()
	return assert(self.ptr ~= nil, "threading: a closed channel has no address") and self.addr
end

local function decodeEntry()
	local kind = rDecode(reader)
	if kind == 1 then
		local view = threading.channelFromAddress(expectString(rDecode(reader)))
		channelUnref(assert(view.ptr))
		return view
	end
	if kind == 2 then
		local record = expectString(rDecode(reader))
		rDecode(reader)
		rDecode(reader)
		return sharedFromAddress(record)
	end
	return rDecode(reader)
end

-- Decodes one tagged message and frees its C copy.
---@param message ffi.ptr<threading_message>
---@return unknown...
local function decodeMessage(message)
	rSet(reader, message.bytes, message.len)
	local count = rDecode(reader)
	if type(count) ~= "number" then
		messageFree(message)
		error("threading: malformed message", 0)
	end
	count = -floor(count)
	if count == 1 then
		local value = decodeEntry()
		messageFree(message)
		return value
	end
	local values = {}
	for index = 1, count do
		values[index] = decodeEntry()
	end
	messageFree(message)
	if count == 0 then
		return
	end
	return unpack(values, 1, count)
end

---@param self threading.Channel<unknown>
---@param pointer ffi.ptr<threading_channel>
---@param ...
local function pushTyped(self, pointer, ...)
	assert(select("#", ...) == 1, "threading: a typed channel takes one value per push")
	local value = ...
	local kind = self.kind
	if kind == "string" then
		assert(type(value) == "string", "threading: this channel takes strings")
		local code = channelPushString(pointer, value, #value)
		assert(code ~= 2, "threading: string exceeds channel length")
		return code == 0
	end
	if kind == "scalar" then
		assert(type(value) == "number" or type(value) == "cdata", "threading: this channel takes numbers")
		self.field[0] = value
		return channelPushSlot(pointer, self.scratch) == 0
	end
	assert(type(value) == "cdata", "threading: this channel takes a cdata struct")
	return channelPushSlot(pointer, ffi.cast("const void*", value)) == 0
end

---@param ... T
function Channel:push(...)
	local pointer = self.ptr
	if pointer == nil then
		return false
	end
	if self.kind ~= nil then
		return pushTyped(self, pointer, ...)
	end
	collectPins()
	local count = select("#", ...)
	clearPendingShared()
	clearPendingChannels()
	wReset(writer)
	wEncode(writer, -count)
	for index = 1, count do
		writeEntry(select(index, ...), "a message")
	end
	assert(pendingSharedCount + pendingChannelCount == 0 or browser == nil or lib.threading_is_linked(pointer) == 0,
		"threading: neither channels nor shared memory reach an isolated thread in a message")
	refPendingShared()
	refPendingChannels()
	local bytes, length = wRef(writer)
	local pushed = channelPush(pointer, bytes, length) == 0
	if not pushed then
		unrefPendingShared()
		unrefPendingChannels()
	end
	clearPendingShared()
	clearPendingChannels()
	return pushed
end

--- Takes the oldest message without waiting, or answers nil when empty.
---@return T...
function Channel:pop()
	local pointer = self.ptr
	if pointer == nil then
		return nil
	end
	if self.kind ~= nil then
		if channelPopSlot(pointer, self.scratch) == 0 then
			return nil
		end
		return takeTyped(self)
	end
	collectPins()
	local message = channelPop(pointer)
	if message == nil then
		return nil
	end
	return decodeMessage(message)
end

--- Blocks until a message arrives, the timeout passes, or the channel closes.
---@param milliseconds number?
---@return T...
function Channel:take(milliseconds)
	local pointer = self.ptr
	if pointer == nil then
		return nil
	end
	local timeout = -1
	if milliseconds ~= nil and milliseconds ~= huge then
		timeout = max(0, floor(milliseconds))
	end
	if self.kind ~= nil then
		if channelPopWaitSlot(pointer, self.scratch, timeout) == 0 then
			return nil
		end
		return takeTyped(self)
	end
	collectPins()
	local message = channelPopWait(pointer, timeout)
	if message == nil then
		return nil
	end
	return decodeMessage(message)
end

---@param data unknown
---@param count integer
function Channel:pushMany(data, count)
	local pointer = self.ptr
	if pointer == nil then
		return 0
	end
	assert(self.kind ~= nil and self.kind ~= "string", "threading: pushMany needs a fixed-size typed channel")
	assert(type(data) == "cdata", "threading: pushMany needs a cdata array")
	assert(type(count) == "number" and count >= 0 and count % 1 == 0, "threading: pushMany needs a whole count")
	if count == 0 then
		return 0
	end
	return channelPushMany(pointer, ffi.cast("const void*", data), floor(count))
end

---@param data unknown
---@param max integer
function Channel:popMany(data, max)
	local pointer = self.ptr
	if pointer == nil then
		return 0
	end
	assert(self.kind ~= nil and self.kind ~= "string", "threading: popMany needs a fixed-size typed channel")
	assert(type(data) == "cdata", "threading: popMany needs a cdata array")
	assert(type(max) == "number" and max >= 0 and max % 1 == 0, "threading: popMany needs a whole max")
	if max == 0 then
		return 0
	end
	return channelPopMany(pointer, ffi.cast("void*", data), floor(max))
end

--- Swaps the queue out under one lock, then calls callback for each message outside it.
---@param callback function
function Channel:drain(callback)
	local pointer = self.ptr
	if pointer == nil then
		return 0
	end
	assert(self.kind == nil, "threading: a typed channel has no drain")
	collectPins()
	local message = channelDrain(pointer, drainCountScratch)
	local count = drainCountScratch[0]
	while message ~= nil do
		local nextMessage = message.next
		callback(decodeMessage(message))
		message = nextMessage
	end
	return count
end

---@param milliseconds number?
function Channel:wait(milliseconds)
	local pointer = self.ptr
	if pointer == nil then
		return false
	end
	if self.kind == nil then
		collectPins()
	end
	local timeout = -1
	if milliseconds ~= nil and milliseconds ~= huge then
		timeout = max(0, floor(milliseconds))
	end
	return channelWait(pointer, timeout) ~= 0
end

function Channel:count()
	return self.ptr ~= nil and channelCount(self.ptr) or 0
end

function Channel:close()
	local pointer = self.ptr
	if pointer == nil then
		return
	end
	self.ptr = nil
	ffi.gc(pointer, nil)
	channelClose(pointer)
	channelUnref(pointer)
end

---@param channel threading.Channel
local function releaseChannel(channel)
	local pointer = channel.ptr
	if pointer == nil then
		return
	end
	channel.ptr = nil
	ffi.gc(pointer, nil)
	channelUnref(pointer)
end

local RUNNER = [[
local input = ...
local reader = require("string.buffer").new()
reader:set(input)
package.path, package.cpath = reader:decode(), reader:decode()
local fn = assert(load(reader:decode(), "=thread"))
local registry = debug.getregistry()
local meta = registry["threading.envMeta"]
if meta == nil then
	meta = { __index = _G }
	registry["threading.envMeta"] = meta
end

local env = setmetatable({}, meta)
env._G = env
setfenv(fn, env)
registry["threading.inJob"] = true
local function decode(kind, value)
	if kind == 1 then
		return require("threading").channelFromAddress(value)
	end
	if kind == 3 then
		return require("threading")._linked(value)
	end
	if kind == 2 then
		local lib = require("ffi")
		local slot = registry["threading.sharedSlot"]
		if slot == nil then
			slot = lib.new("void*[1]")
			registry["threading.sharedSlot"] = slot
		end
		local data = reader:decode()
		lib.copy(slot, data, #data)
		local pointer = lib.cast("const char*", slot[0])
		local size = reader:decode()
		local view = registry["threading.sharedView"]
		if view == nil then
			view = {}
			view.__index = view
			view.pointer = function(self)
				local data = self._pointer
				if data == nil then
					error("threading: shared memory was released", 2)
				end
				return lib.cast("const char*", data)
			end
			view.size = function(self) return self._size end
			view.string = function(self)
				local data = self._pointer
				if data == nil then
					error("threading: shared memory was released", 2)
				end
				return lib.string(lib.cast("const char*", data), self._size)
			end
			view.release = function(self) self._pointer = nil end
			registry["threading.sharedView"] = view
		end
		return setmetatable({ _pointer = pointer, _size = size }, view)
	end
	return value
end

local count = reader:decode()
for index = 1, count do
	local kind, value = reader:decode(), reader:decode()
	debug.setupvalue(fn, index, decode(kind, value))
end

local function invoke()
	local n = reader:decode()
	if n == 0 then
		return pcall(fn)
	end
	local args = {}
	for index = 1, n do
		local kind, value = reader:decode(), reader:decode()
		args[index] = decode(kind, value)
	end
	return pcall(fn, unpack(args, 1, n))
end

local writer = reader
local function encode(ok, ...)
	writer:reset()
	writer:encode(ok)
	if ok then
		local count = select("#", ...)
		writer:encode(count)
		for index = 1, count do
			writer:encode((select(index, ...)))
		end
	else
		writer:encode(tostring((...)))
	end
end

local ok, err = pcall(encode, invoke())
if not ok then
	writer:reset()
	writer:encode(false)
	writer:encode("a thread's answer cannot be copied back: " .. tostring(err))
end

local lib = package.loaded["threading"]
if lib ~= nil and lib._releaseJobShared ~= nil then
	lib._releaseJobShared()
end

registry["threading.inJob"] = nil
return writer:tostring()
]]
local POOL = [[
local input = ...
local reader = require("string.buffer").new()
reader:set(input)
package.path, package.cpath = reader:decode(), reader:decode()
require("threading")._poolWorker(reader)
]]
local runnerDump
local poolDump
local getupvalue = debug.getupvalue
---@param fn function
local function writeUpvalues(fn)
	local count = debug.getinfo(fn, "u").nups
	wEncode(writer, count)
	for index = 1, count do
		local name, value = getupvalue(fn, index)
		writeEntry(value, "upvalue '" .. tostring(name) .. "'")
	end
end

---@param fn function
---@param ...
local function writeCode(fn, ...)
	clearPendingShared()
	clearPendingChannels()
	wReset(writer)
	wEncode(writer, package.path)
	wEncode(writer, package.cpath)
	wEncode(writer, string.dump(fn))
	writeUpvalues(fn)
	local count = select("#", ...)
	wEncode(writer, count)
	for index = 1, count do
		writeEntry(select(index, ...), "an argument")
	end
end

---@type fun(job: ffi.ptr<threading_job>): threading.Pack?, string?
local function takeResults(job)
	if job.error_len > 0 then
		local message = ffi.string(job.error, job.error_len)
		freeJob(job)
		return nil, "thread: " .. message
	end
	if job.output_len == 0 then
		freeJob(job)
		return nil, "the thread ended without an answer"
	end
	rSet(reader, job.output, job.output_len)
	local ok = rDecode(reader)
	assert(type(ok) == "boolean", "threading: malformed message")
	if not ok then
		local message = tostring(rDecode(reader))
		freeJob(job)
		return nil, "thread: " .. message
	end
	local count = rDecode(reader)
	assert(type(count) == "number", "threading: malformed message")
	local countInt = floor(count)
	---@type threading.Pack
	local results = {}
	results.n = countInt
	for index = 1, countInt do
		results[index] = rDecode(reader)
	end
	freeJob(job)
	return results
end

---@class threading.Handle<R...>
---@field private job ffi.ptr<threading_job>?
---@field private results threading.Pack?
---@field private error string?
---@field private shared string[]?
---@field private channels string[]?
---@field private detached boolean?
---@field private instance integer?
local Handle = {}
Handle.__index = Handle
function Handle:done()
	return self.job == nil or doneJob(self.job) ~= 0
end

--- Gives back the references the spawn took for the shared buffers and channels it was handed.
---@private
function Handle:releaseReferences()
	local shared = self.shared
	if shared ~= nil then
		self.shared = nil
		for index = 1, #shared do
			ffi.copy(addressScratch, shared[index], pointerSize)
			sharedUnref(ffi.cast(SharedPointer, addressScratch[0]))
		end
	end
	local channels = self.channels
	if channels ~= nil then
		self.channels = nil
		for index = 1, #channels do
			ffi.copy(addressScratch, channels[index], pointerSize)
			channelUnref(ffi.cast(ChannelPointer, addressScratch[0]))
		end
	end
	collectPins()
end

---@return R...
function Handle:join()
	if self.detached then
		error("threading: a detached thread cannot be joined", 2)
	end
	local job = self.job
	if job ~= nil then
		self.job = nil
		joinJob(job)
		local results, err = takeResults(job)
		if results ~= nil then
			self.results = results
		else
			self.error = err
		end
		self:releaseReferences()
	end
	if self.error ~= nil then
		error(self.error, 2)
	end
	local results = assert(self.results)
	return unpack(results, 1, results.n)
end

--- Lets the thread go without waiting for it: what a program calls for a thread it will not join,
--- such as a reader inside a read that may take seconds. The thread runs on, and when it finishes
--- its job is freed and the channels and shared buffers it was handed are given back, as a join
--- would. What it answers is never read. A detached handle cannot be joined; detaching twice, or a
--- joined handle, does nothing.
function Handle:detach()
	local job = self.job
	if job == nil then
		return
	end
	local channels, shared = self.channels, self.shared
	local channelCount = channels ~= nil and #channels or 0
	local sharedCount = shared ~= nil and #shared or 0
	local channelPointers = nil
	if channels ~= nil and channelCount > 0 then
		channelPointers = ffi.new("threading_channel*[?]", channelCount)
		for index = 1, channelCount do
			ffi.copy(addressScratch, channels[index], pointerSize)
			channelPointers[index - 1] = ffi.cast(ChannelPointer, addressScratch[0])
		end
	end
	local sharedPointers = nil
	if shared ~= nil and sharedCount > 0 then
		sharedPointers = ffi.new("threading_shared*[?]", sharedCount)
		for index = 1, sharedCount do
			ffi.copy(addressScratch, shared[index], pointerSize)
			sharedPointers[index - 1] = ffi.cast(SharedPointer, addressScratch[0])
		end
	end
	local outcome = detachJob(job, channelPointers, channelCount, sharedPointers, sharedCount)
	if outcome < 0 then
		error("threading: out of memory detaching a thread", 2)
	end
	self.job = nil
	self.detached = true
	if outcome == 0 then
		-- It had already finished: nothing will free it but this.
		freeJob(job)
		self:releaseReferences()
	else
		-- The worker gives the references back when it finishes.
		self.shared = nil
		self.channels = nil
	end
end

---@return string
local function runnerCode()
	local runner = runnerDump
	if runner == nil then
		runner = string.dump(assert(load(RUNNER, "=threading.runner")))
		runnerDump = runner
	end
	return runner
end

---@generic A..., R...
---@param fn fun(...: A...): R...
---@param ... A...
---@return threading.Handle<R...>
function threading.spawn(fn, ...)
	collectPins()
	local runner = runnerCode()
	local ok, err = pcall(writeCode, fn, ...)
	if not ok then
		clearPendingShared()
		clearPendingChannels()
		error("a thread's upvalues cannot be copied to it: " .. tostring(err), 2)
	end
	local shared
	if pendingSharedCount > 0 then
		shared = {}
		for index = 1, pendingSharedCount do
			shared[index] = addressOf(pendingShared[index])
		end
	end
	local channels
	if pendingChannelCount > 0 then
		channels = {}
		for index = 1, pendingChannelCount do
			channels[index] = addressOf(pendingChannels[index])
		end
	end
	refPendingShared()
	refPendingChannels()
	local bytes, length = wRef(writer)
	local job = startJob(api, runner, #runner, bytes, length)
	if job == nil then
		unrefPendingShared()
		unrefPendingChannels()
		clearPendingShared()
		clearPendingChannels()
		error("threading: the thread could not be started", 2)
	end
	clearPendingShared()
	clearPendingChannels()
	return setmetatable({ job = job, shared = shared, channels = channels }, Handle)
end

--- Like `spawn`, for a thread that shares nothing with the program but the untyped channels it is
--- handed: no shared memory and no pointers, and of each channel one side only pushes and the other
--- only takes. In a browser such a thread gets a real one, in an instance of the app of its own, and
--- goes on while the page is busy. It sees the files `Handle:giveFile` gave it and no others there.
--- Its answer arrives between two frames, so join it once it is `done`.
---@generic A..., R...
---@param fn fun(...: A...): R...
---@param ... A...
---@return threading.Handle<R...> handle
---@return boolean isApart # Whether it has memory of its own
function threading.isolate(fn, ...)
	local instance = browser ~= nil and browser.instance() or nil
	if instance == nil then return threading.spawn(fn, ...), false end
	instanceFor = instance
	local ok, err = pcall(writeCode, fn, ...)
	instanceFor = nil
	if not ok then
		ffi.C.web_worker_end(instance)
		error("a thread's upvalues cannot be copied to it: " .. tostring(err), 2)
	end
	local runner = runnerCode()
	local bytes, length = wRef(writer)
	local job = lib.threading_start_apart(instance, runner, #runner, bytes, length) --[[@as ffi.ptr<threading_job>?]]
	assert(job ~= nil, "threading: out of memory")
	return setmetatable({ job = job, instance = instance }, Handle), true
end

--- Whether this thread, or the one that spawned it, was isolated and has memory of its own.
---@return boolean
function threading.isApart()
	return browser ~= nil and browser.isInstance()
end

--- Lets an isolated thread read a file, before what is pushed to it next. Every other thread can anyway.
---@param path string
function Handle:giveFile(path)
	local instance = self.instance
	if instance ~= nil and browser ~= nil and self.job ~= nil then browser.giveFile(instance, path) end
end

---@generic A...
---@param count integer
---@param threads integer
---@param fn fun(low: integer, high: integer, ...: A...): number
---@param ... A...
---@return number
function threading.parallelFor(count, threads, fn, ...)
	assert(type(count) == "number" and count >= 0 and count % 1 == 0, "threading: parallelFor needs a whole count")
	assert(type(threads) == "number" and threads >= 1 and threads % 1 == 0, "threading: parallelFor needs a whole thread count")
	assert(type(fn) == "function", "threading: parallelFor needs a function")
	if count == 0 then
		return 0
	end
	local workers = math.min(threads, count)
	---@type threading.Handle<number>[]
	local handles = {}
	for index = 0, workers - 1 do
		local low = floor(count * index / workers)
		handles[index + 1] = threading.spawn(fn, low, floor(count * (index + 1) / workers), ...)
	end
	local total = 0
	for index = 1, workers do
		total = total + assert(handles[index]):join()
	end
	return total
end

---@class threading.PoolWorker
---@field thread ffi.ptr<threading_job>
---@field inbox threading.Channel<unknown>
---@field busy boolean
---@field slot threading.PoolHandle
---@class threading.PoolHandle<R...>
---@field pool threading.Pool?
---@field worker threading.PoolWorker?
---@field results threading.Pack
---@field ok boolean?
---@field ready boolean
---@field announced boolean
local PoolHandle = {}
PoolHandle.__index = PoolHandle
function PoolHandle:done()
	if self.worker == nil or self.ready then
		return true
	end
	local pool = self.pool
	while not self.ready do
		if pool == nil or not pool:_takeCompletion(0) then
			break
		end
	end
	return self.ready
end

---@return R...
function PoolHandle:join()
	local worker = self.worker
	if worker ~= nil then
		if not self.ready then
			local pool = self.pool
			if pool ~= nil then
				pool:_waitFor(self)
			end
		end
		worker.busy = false
		self.worker = nil
	end
	if not self.ok then
		local message = self.results[1]
		error("thread: " .. tostring(message or "the pool worker ended without an answer"), 2)
	end
	return unpack(self.results, 1, self.results.n)
end

---@class threading.Pool<A..., R...>
---@field workers threading.PoolWorker[]
---@field outbox threading.Channel?
---@field running integer
local Pool = {}
Pool.__index = Pool
---@param worker threading.PoolWorker
local function stopWorker(worker)
	worker.inbox:close()
	joinJob(worker.thread)
	freeJob(worker.thread)
end

---@param pool threading.Pool
---@param message string
local function abortPool(pool, message)
	local workers = pool.workers
	pool.workers = {}
	for index = 1, #workers do
		stopWorker(workers[index])
	end
	local outbox = pool.outbox
	if outbox ~= nil then
		outbox:close()
		pool.outbox = nil
	end
	error(message, 2)
end

---@type threading.Pack
local receiveScratch = {}
receiveScratch.n = 0
---@param values threading.Pack
local function fillValues(values, ...)
	local count = select("#", ...)
	for index = 1, count do
		values[index] = select(index, ...)
	end
	values.n = count
end

---@param milliseconds number?
---@return boolean
function Pool:_takeCompletion(milliseconds)
	local outbox = self.outbox
	if outbox == nil or outbox.ptr == nil then
		return false
	end
	fillValues(receiveScratch, outbox:take(milliseconds))
	local count = receiveScratch.n
	if count == 0 then
		return false
	end
	local worker = self.workers[receiveScratch[1]]
	if worker == nil then
		return false
	end
	self.running = self.running - 1
	local handle = worker.slot
	local results = handle.results
	local resultCount = count - 2
	for item = 1, resultCount do
		results[item] = receiveScratch[item + 2]
	end
	results.n = resultCount
	handle.ok = receiveScratch[2]
	handle.ready = true
	handle.announced = false
	return true
end

---@param handle threading.PoolHandle
function Pool:_waitFor(handle)
	while not handle.ready do
		if not self:_takeCompletion(nil) then
			local results = handle.results
			results[1] = "the pool worker ended without an answer"
			results.n = 1
			handle.ok = false
			handle.ready = true
			break
		end
	end
end

---@generic A..., R...
---@param count number
---@param fn fun(...: A...): R...
---@return threading.Pool<A..., R...>
function threading.pool(count, fn)
	assert(type(count) == "number" and count >= 1 and count % 1 == 0, "threading: a pool needs a whole number of threads")
	assert(type(fn) == "function", "threading: a pool needs a function to run")
	collectPins()
	local runner = poolDump
	if runner == nil then
		runner = string.dump(assert(load(POOL, "=threading.pool")))
		poolDump = runner
	end
	local outbox = threading.channel()
	local outboxAddress = outbox:address()
	local pool = setmetatable({ workers = {}, outbox = outbox, running = 0 }, Pool)
	for index = 1, count do
		local inbox = threading.channel()
		local ok, err = pcall(function()
			writeCode(fn)
			wEncode(writer, inbox:address())
			wEncode(writer, outboxAddress)
			wEncode(writer, index)
			-- The worker attaches to both after this returns, perhaps after a close here has let go
			-- of this side's reference: it is handed one of its own, which it adopts.
			notePendingChannel(assert(inbox.ptr))
			notePendingChannel(assert(outbox.ptr))
		end)
		if not ok then
			clearPendingShared()
			clearPendingChannels()
			inbox:close()
			abortPool(pool, "a pool's upvalues cannot be copied to it: " .. tostring(err))
		end
		refPendingShared()
		refPendingChannels()
		local bytes, length = wRef(writer)
		local job = startJob(api, runner, #runner, bytes, length)
		if job == nil then
			unrefPendingShared()
			unrefPendingChannels()
			clearPendingShared()
			clearPendingChannels()
			inbox:close()
			abortPool(pool, "threading: a worker could not be started")
		end
		clearPendingShared()
		clearPendingChannels()
		local handle = setmetatable({ pool = pool, results = { n = 0 }, ready = false, announced = false }, PoolHandle)
		pool.workers[index] = { thread = job, inbox = inbox, busy = false, slot = handle }
	end
	return pool
end

---@param pool threading.Pool
---@param range boolean
---@param ...
local function dispatchJob(pool, range, ...)
	for _, worker in ipairs(pool.workers) do
		if not worker.busy then
			local handle = worker.slot
			handle.worker = worker
			handle.pool = pool
			handle.ready = false
			handle.announced = false
			handle.ok = nil
			handle.results.n = 0
			worker.busy = true
			if not worker.inbox:push(range, ...) then
				worker.busy = false
				handle.worker = nil
				return nil
			end
			pool.running = pool.running + 1
			return handle
		end
	end
	return nil
end

---@param ... A...
---@return threading.PoolHandle<R...>?
function Pool:run(...)
	return dispatchJob(self, false, ...)
end

---@param first integer
---@param last integer
---@param ... unknown
function Pool:map(first, last, ...)
	assert(type(first) == "number" and first % 1 == 0, "threading: map needs whole bounds")
	assert(type(last) == "number" and last % 1 == 0, "threading: map needs whole bounds")
	if first > last then
		return 0
	end
	local workers = #self.workers
	if workers == 0 then
		error("threading: the pool is closed", 2)
	end
	local chunk = max(1, floor((last - first + 1) / (workers * 2)))
	local total = 0
	local nextItem = first
	local active = 0
	local failure
	while (failure == nil and nextItem <= last) or active > 0 do
		while nextItem <= last and failure == nil do
			local chunkLast = math.min(nextItem + chunk - 1, last)
			local handle = dispatchJob(self, true, nextItem, chunkLast, ...)
			if handle == nil then
				break
			end
			active = active + 1
			nextItem = chunkLast + 1
		end
		if active > 0 then
			local handle = self:wait()
			if handle == nil then
				error("threading: the pool ended during map", 2)
			end
			local ok, result = pcall(handle.join, handle)
			active = active - 1
			if ok then
				total = total + result
			elseif failure == nil then
				failure = result
			end
		end
	end
	if failure ~= nil then
		error(failure, 2)
	end
	return total
end

--- Blocks until any job finishes and answers its handle, or nil on timeout.
---@param milliseconds number?
---@return threading.PoolHandle<R...>?
function Pool:wait(milliseconds)
	while true do
		for _, worker in ipairs(self.workers) do
			local handle = worker.slot
			if worker.busy and handle.ready and not handle.announced then
				handle.announced = true
				return handle
			end
		end
		if self.running <= 0 then
			return nil
		end
		if not self:_takeCompletion(milliseconds) then
			return nil
		end
	end
end

function Pool:close()
	local workers = self.workers
	for _, worker in ipairs(workers) do
		local handle = worker.slot
		if worker.busy and handle ~= nil then
			pcall(handle.join, handle)
		end
		stopWorker(worker)
	end
	self.workers = {}
	local outbox = self.outbox
	if outbox ~= nil then
		outbox:close()
		self.outbox = nil
	end
	self.running = 0
end

---@param milliseconds number
function threading.sleep(milliseconds)
	sleepMs(max(0, floor(milliseconds)))
end

--- How long a thread that runs out of work keeps its Lua state before both are given back, for
--- threads that finish a job from now on. Ten seconds unless this says otherwise.
---@param milliseconds number
function threading.idleAfter(milliseconds)
	lib.threading_idle_after(max(0, floor(milliseconds)))
end

--- How many threads are alive in the process, running a job or waiting for one.
---@return integer
function threading.workers()
	return lib.threading_worker_count()
end

local function freshEnv()
	local registry = debug.getregistry()
	local meta = registry["threading.envMeta"]
	if meta == nil then
		meta = { __index = _G }
		registry["threading.envMeta"] = meta
	end
	local env = setmetatable({}, meta)
	env._G = env
	return env
end

---@param startup string.buffer
function threading._poolWorker(startup)
	local registry = debug.getregistry()
	releaseJobShared()
	registry["threading.inJob"] = true
	---@type fun(...): number
	local fn = assert(load(expectString(rDecode(startup)), "=thread"))
	local count = expectInteger(rDecode(startup))
	for index = 1, count do
		local kind = expectInteger(rDecode(startup))
		local value = rDecode(startup)
		if kind == 1 then
			value = threading.channelFromAddress(expectString(value))
			channelUnref(assert(value.ptr))
		elseif kind == 2 then
			value = sharedFromAddress(expectString(value))
		end
		debug.setupvalue(fn, index, value)
	end
	setfenv(fn, freshEnv())
	expectInteger(rDecode(startup))
	-- Each arrives with the reference the pool took for this worker, which the view adopts.
	local inbox = threading.channelFromAddress(expectString(rDecode(startup)))
	channelUnref(assert(inbox.ptr))
	local outbox = threading.channelFromAddress(expectString(rDecode(startup)))
	channelUnref(assert(outbox.ptr))
	local workerIndex = expectInteger(rDecode(startup))
	---@param first integer
	---@param last integer
	---@param ... unknown
	local function runRange(first, last, ...)
		local total = 0
		if select("#", ...) == 0 then
			for item = first, last do
				total = total + fn(item)
			end
		else
			for item = first, last do
				total = total + fn(item, ...)
			end
		end
		return total
	end
	---@param range unknown
	---@param ... unknown
	local function dispatch(range, ...)
		if range then
			return pcall(runRange, ...)
		end
		return pcall(fn, ...)
	end
	---@param range unknown
	---@param ... unknown
	local function serve(range, ...)
		if range == nil then
			return false
		end
		local ok, err = pcall(outbox.push, outbox, workerIndex, dispatch(range, ...))
		if not ok then
			pcall(outbox.push, outbox, workerIndex, false, "a thread's answer cannot be copied back: " .. tostring(err))
		end
		return true
	end
	while serve(inbox:take(huge)) do end
	releaseJobShared()
	registry["threading.inJob"] = nil
	releaseChannel(inbox)
	releaseChannel(outbox)
end

return threading
