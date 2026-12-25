# threading

Threading for LuaJIT.

Each thread runs a function in its own Lua state. Nothing is shared by accident: values are
copied, and memory is shared only when you say so. Typed channels, pools and shared buffers keep
the per-call overhead within reach of hand-written pthreads code.

Linux, macOS, FreeBSD, Android and Windows, on x86-64 and ARM64.

```
lde add threading
```

## A thread

```lua
local threading = require("threading")

local handle = threading.spawn(function(a, b)
	return a + b
end, 20, 22)

print(handle:join()) --> 42
```

Arguments and upvalues are copied in, return values are copied out, and errors are raised by
`join`. Check `handle:done()` to poll from a frame loop without blocking. `require` works inside
the thread.

Spawning is cheap: finished threads and their Lua states are kept and reused, and given back after
ten seconds without work (`threading.idleAfter(milliseconds)` changes that). Each job gets a
fresh global table, so one job's globals never leak into the next. Loaded modules stay loaded.

## Pools

Keep a few warm workers and feed them jobs:

```lua
local threading = require("threading")

local pool = threading.pool(4, function(name)
	return string.upper(name)
end)

pool:run("cover.jpg")
pool:run("banner.jpg")

local done = pool:wait()  -- whichever finishes first
local name = done:join()

pool:close()
```

For many small jobs, hand the pool a whole range at once. It splits the range into chunks, so
you don't pay a round trip per item:

```lua
local threading = require("threading")

local squares = threading.pool(8, function(i) return i * i end)
print(squares:map(1, 1000000))  -- sum of every answer
squares:close()
```

## Channels

A channel is a thread-safe queue. Pass it to a thread like any other value:

```lua
local threading = require("threading")

local jobs = threading.channel()

local worker = threading.spawn(function()
	local total = 0
	while true do
		local value = jobs:take()  -- waits; nil once the channel is closed and empty
		if value == nil then break end
		total = total + value
	end
	return total
end)

jobs:push(1)
jobs:push(2)
jobs:close()
print(worker:join()) --> 3
```

Also `pop()` (never waits), `drain(fn)` (everything queued, in one lock) and `count()`. A plain
channel carries any Lua value `string.buffer` can encode.

### Typed channels

Give a channel a type and it becomes a ring buffer of raw C slots. Nothing is encoded or
allocated per message.

```lua
local ffi = require("ffi")
local threading = require("threading")

local ints = threading.channel({ type = "uint64_t", capacity = 1024 })
ints:push(42)
local n = ints:take()  -- ffi.uint64_t

local names = threading.channel({ type = "string", length = 32 })

ffi.cdef [[ typedef struct { int id; double weight; } item; ]]
local items = threading.channel({ type = ffi.typeof("item") })
```

Move many values in one call with `pushMany(array, count)` and `popMany(array, max)`.

With [lye](https://github.com/lde-org/lye), the type flows into the code: `ints:pop()` is
`ffi.uint64_t?`, pushing a string into `ints` is an error, and `{ type = "u7" }` is rejected
before you run anything.

## Shared memory

Large data shouldn't be copied. `share` pins a buffer and hands threads a view of the same
memory:

```lua
local ffi = require("ffi")
local threading = require("threading")
local n = 1024
local data = ffi.new("double[?]", n)
local shared = threading.share(data)

local sum = threading.parallelFor(n, 8, function(low, high, view)
	local ffi = require("ffi")  -- modules are required in the thread, not captured
	local values = ffi.cast("const double*", view:pointer())
	local total = 0
	for i = low, high - 1 do total = total + values[i] end
	return total
end, shared)

shared:release()
```

The buffer stays alive until every thread has let go of it, even if your own reference is
collected first.

## How fast

Measured against the same workloads written in C with pthreads (`benchmarks/compare/`), on
8 cores. Below 1× means faster than C.

| Workload                                   |     vs C |
| ------------------------------------------ | -------: |
| CPU-bound work                             |     0.8× |
| spawn + join                               | 0.4–0.8× |
| 1M integers through a typed channel        | 0.9–1.1× |
| 1M integers, 1024 per call                 | 1.0–1.2× |
| 200k strings through a typed channel       | 1.1–1.6× |
| summing 16 MB with `parallelFor` + `share` | 1.1–1.4× |
| 100k tiny tasks with `pool:map`            | 1.6–2.4× |

The flexible paths (untyped channels, one pool job per item, copying big tables) are slower
(2–17×) because every value is encoded. Reach for the typed or batched forms when it matters.

Run it yourself: `bash benchmarks/compare/run.sh`.

## Good to know

- Join every handle you spawn. That's when its memory is freed. A thread you won't wait for, such
  as a read that may hang on a network mount, can be let go with `handle:detach()` instead: it
  runs on, and frees itself when it finishes. A detached handle can't be joined.
- A plain channel or argument can carry nil, booleans, numbers, strings, tables of those, and
  cdata. Functions, coroutines and modules can't cross threads: `require` what you need inside
  the thread's function.
- A reused thread keeps its loaded modules, the registry and JIT settings between jobs. Only
  globals start fresh.
- On Android, enable the `android` feature: the Lua runtime lives in the app's `libmain.so`.

## In a browser

The same code works in a [web app](https://lde.sh). A page has one real thread, so the threads take
turns between two frames instead: the page stays smooth, but the work doesn't get faster.

For work that must go on while the page is busy, such as playing sound, use `threading.isolate` in place
of `threading.spawn`. In a browser it runs in a Web Worker, on a thread of its own, and shares nothing but
the untyped channels it is handed. Each of those goes one way: one side pushes and the other takes.

```lua
local commands, events = threading.channel(), threading.channel()
local handle, isApart = threading.isolate(function() require("app.sound").run(commands, events) end)
handle:giveFile("/files/song.opus") -- it sees no other files of the page
commands:push({ play = "/files/song.opus" })
```

`isApart` is false where it's a thread like any other: on every other system, and in browsers that can't
do this.
