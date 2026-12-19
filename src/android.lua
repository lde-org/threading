-- Where an Android app's Lua runtime is: libmain.so, loaded privately by the NativeActivity.
local ffi = require("ffi")
local android = {}
---@return ffi.namespace*
function android.luaLibrary()
	local ok, library = pcall(ffi.load, "main")
	if not ok then error("threading: the Lua runtime library (libmain.so) could not be opened: " .. tostring(library)) end
	return library
end
return android
