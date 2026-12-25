local ffi = require("ffi")
pcall(ffi.cdef, [[
	typedef struct lua_State lua_State;
	typedef int (*threading_lua_cfunc)(lua_State*);
	lua_State* luaL_newstate(void);
	void luaL_openlibs(lua_State* L);
	int luaL_loadbufferx(lua_State* L, const char* buff, size_t sz, const char* name, const char* mode);
	void lua_pushlstring(lua_State* L, const char* s, size_t len);
	int lua_pcall(lua_State* L, int nargs, int nresults, int errfunc);
	const char* lua_tolstring(lua_State* L, int idx, size_t* len);
	void lua_close(lua_State* L);
	void lde_preload(lua_State* L);
	void lua_settop(lua_State* L, int idx);
]])
ffi.cdef [[
	typedef struct threading_job threading_job;
	typedef struct threading_message threading_message;
	typedef struct threading_channel threading_channel;
	typedef struct threading_shared threading_shared;
	typedef struct threading_owner threading_owner;
	typedef int (*threading_thread_cfunc)(lua_State*);
	typedef struct threading_api {
		lua_State* (*newstate)(void);
		void (*openlibs)(lua_State*);
		int (*loadbufferx)(lua_State*, const char*, size_t, const char*, const char*);
		void (*pushlstring)(lua_State*, const char*, size_t);
		int (*pcall)(lua_State*, int, int, int);
		const char* (*tolstring)(lua_State*, int, size_t*);
		void (*close)(lua_State*);
		void (*preload)(lua_State*);
		void (*settop)(lua_State*, int);
	} threading_api;
	struct threading_job {
		char* output;
		size_t output_len;
		char* error;
		size_t error_len;
		int done;
	};
	struct threading_message {
		threading_message* next;
		size_t len;
		char* bytes;
	};
	threading_job* threading_start(const threading_api* api, const void* runner, size_t runner_len, const void* input, size_t input_len);
	int threading_done(threading_job* job);
	void threading_join(threading_job* job);
	void threading_job_free(threading_job* job);
	int threading_detach(threading_job* job, threading_channel* const* channels, int channel_count, threading_shared* const* shared, int shared_count);
	threading_channel* threading_channel_new(void);
	threading_channel* threading_channel_new_typed(size_t elem_size, int capacity);
	void threading_channel_ref(threading_channel* channel);
	void threading_channel_unref(threading_channel* channel);
	void threading_channel_close(threading_channel* channel);
	int threading_channel_push(threading_channel* channel, const void* data, size_t len);
	int threading_channel_push_slot(threading_channel* channel, const void* data);
	int threading_channel_push_string(threading_channel* channel, const char* data, size_t len);
	int threading_channel_push_many(threading_channel* channel, const void* data, int count);
	int threading_channel_pop_slot(threading_channel* channel, void* out);
	int threading_channel_pop_wait_slot(threading_channel* channel, void* out, long long milliseconds);
	int threading_channel_pop_many(threading_channel* channel, void* out, int max);
	threading_message* threading_channel_pop(threading_channel* channel);
	threading_message* threading_channel_pop_wait(threading_channel* channel, long long milliseconds);
	threading_message* threading_channel_drain(threading_channel* channel, int* count);
	void threading_message_free(threading_message* message);
	int threading_channel_wait(threading_channel* channel, long long milliseconds);
	int threading_channel_count(threading_channel* channel);
	threading_owner* threading_owner_new(void);
	void threading_owner_free(threading_owner* owner);
	threading_shared* threading_shared_new(threading_owner* owner, void* data, size_t size);
	void threading_shared_ref(threading_shared* shared);
	void threading_shared_unref(threading_shared* shared);
	threading_shared* threading_shared_collect(threading_owner* owner);
	threading_shared* threading_shared_next(threading_shared* shared);
	void threading_shared_free(threading_shared* shared);
	void* threading_shared_data(threading_shared* shared);
	size_t threading_shared_size(threading_shared* shared);
	void threading_sleep(unsigned int milliseconds);
	void threading_idle_after(int milliseconds);
	int threading_worker_count(void);
]]
---@return string
local function findLibrary()
	if jit.arch == "wasm32" then return "lthreading" end
	local found = package.searchpath and package.searchpath("threading/lthreading", package.cpath)
	if found then return found end
	local source = debug.getinfo(1, "S").source
	local file = source:sub(1, 1) == "@" and source:sub(2) or source
	return (file:match("^(.*[/\\])") or "") .. (jit.os == "Windows" and "lthreading.dll" or "lthreading.so")
end
local lib = ffi.load(findLibrary())
---@return ffi.namespace*
local function luaLibrary()
	if pcall(function() return ffi.C.luaL_newstate end) then return ffi.C end
	local ok, platform = pcall(require, "threading.android")
	if ok then return platform.luaLibrary() end
	error("threading: the Lua C API is not exported by this process")
end
local api = ffi.new("threading_api")
-- There the library is linked with Lua.
if jit.arch == "wasm32" then return { lib = lib, api = api } end
local lua = luaLibrary()
---@param namespace ffi.namespace*
---@param name string
---@return unknown
local function getSymbol(namespace, name) return namespace[name] end
local symbols = {
	newstate = "luaL_newstate", openlibs = "luaL_openlibs", loadbufferx = "luaL_loadbufferx",
	pushlstring = "lua_pushlstring", pcall = "lua_pcall", tolstring = "lua_tolstring",
	close = "lua_close", preload = "lde_preload", settop = "lua_settop",
}
for field, name in pairs(symbols) do
	local ok, value = pcall(getSymbol, lua, name)
	if ok and value ~= nil then api[field] = value end
end
return { lib = lib, api = api }
