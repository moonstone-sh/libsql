--- libsql: typed libSQL (SQLite fork) binding for LuaJIT.
--- The engine is the Rust module `libsql_native`; types live in types/libsql_native.lua.
local native = require("libsql_native")

---@class libsql: libsql.native
local M = {}
for key, value in pairs(native) do
	M[key] = value
end

---Open a local database and return a connection to it, plus the database.
---@param path string a file path, or ":memory:"
---@return libsql.Connection conn
---@return libsql.Database db
function M.connect(path)
	local db = native.open(path)
	return db:connect(), db
end

return M
