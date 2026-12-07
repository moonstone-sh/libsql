---@meta libsql_native
-- LuaCATS definitions for the Rust module `libsql_native` (native/lib.rs).
-- Kept outside src/ so this stub can never shadow the native module on `require`.

---The NULL sentinel. Use it where `nil` cannot appear, such as inside a positional params array.
---@class libsql.Null

---A string marked to bind as a BLOB rather than TEXT (see `libsql.blob`).
---@class libsql.Blob
---@operator len: integer

---A value that can be bound to a parameter.
---Numbers with no fractional part (up to 2^53) bind as INTEGER, other numbers as REAL.
---Booleans bind as 1/0. Strings bind as TEXT, or as BLOB when they are not valid UTF-8.
---@alias libsql.Value nil|boolean|number|string|libsql.Blob|libsql.Null

---Statement parameters:
--- - a single value: one positional parameter
--- - an array `{ a, b, libsql.null }`: positional (`?`, `?1`)
--- - a map `{ name = v }` or `{ [":name"] = v }`: named (`:name`, `@name`, `$name`); bare keys get `:`
---@alias libsql.Params libsql.Value|libsql.Value[]|table<string, libsql.Value>

---A result row keyed by column name. NULL columns are absent (`nil`).
---INTEGER and REAL come back as numbers (exact up to 2^53); TEXT and BLOB as strings.
---@alias libsql.Row table<string, number|string>

---@alias libsql.TransactionMode "deferred"|"immediate"|"exclusive"

---@class libsql.Database
local Database = {}

---Open a new connection to this database.
---@return libsql.Connection
function Database:connect() end

---@class libsql.Connection
local Connection = {}

---Run one statement and return the number of rows it changed.
---@param sql string
---@param params? libsql.Params
---@return integer changes
function Connection:execute(sql, params) end

---Run a batch of `;`-separated statements without parameters (schemas, migrations).
---@param sql string
function Connection:exec(sql) end

---Run a query and read every row.
---@param sql string
---@param params? libsql.Params
---@return libsql.Row[] rows
---@return string[] columns
function Connection:query(sql, params) end

---Run a query and return its first row, or `nil` when it returns none.
---@param sql string
---@param params? libsql.Params
---@return libsql.Row?
function Connection:query_row(sql, params) end

---Stream rows: `for row in conn:rows(sql, params) do ... end`.
---@param sql string
---@param params? libsql.Params
---@return fun(): libsql.Row?
function Connection:rows(sql, params) end

---Compile a statement for repeated use.
---@param sql string
---@return libsql.Statement
function Connection:prepare(sql) end

---Run `body` inside a transaction. It commits when `body` returns, and rolls back and re-raises
---the error when `body` errors. Nested calls use SAVEPOINTs, so an inner failure that is caught
---undoes only the inner work. `mode` applies to the outermost level only.
---@generic T
---@param body fun(conn: libsql.Connection): T?
---@param mode? libsql.TransactionMode
---@return T?
function Connection:transaction(body, mode) end

---@return integer
function Connection:last_insert_rowid() end

---Rows changed by the most recent statement.
---@return integer
function Connection:changes() end

---Rows changed since the connection opened.
---@return integer
function Connection:total_changes() end

---@return boolean
function Connection:is_autocommit() end

---Wait up to `ms` milliseconds for a locked database before failing.
---@param ms integer
function Connection:busy_timeout(ms) end

---@return boolean
function Connection:is_closed() end

---Close the connection. Further calls raise "connection is closed". Statements already prepared stay usable.
function Connection:close() end

---A compiled statement. Each call resets it first, so it can run repeatedly.
---@class libsql.Statement
local Statement = {}

---@param params? libsql.Params
---@return integer changes
function Statement:execute(params) end

---@param params? libsql.Params
---@return libsql.Row[] rows
---@return string[] columns
function Statement:query(params) end

---@param params? libsql.Params
---@return libsql.Row?
function Statement:query_row(params) end

---@param params? libsql.Params
---@return fun(): libsql.Row?
function Statement:rows(params) end

---Names of the result columns.
---@return string[]
function Statement:columns() end

---@return integer
function Statement:parameter_count() end

function Statement:reset() end

---Release the statement. Further calls raise "statement is finalized".
function Statement:finalize() end

---@class libsql.native
---@field null libsql.Null The NULL sentinel.
---@field version string Version of this binding.
---@field sqlite_version string Version of the bundled libSQL/SQLite engine.
local native = {}

---Open (and create if missing) a local database file. Use ":memory:" for an in-memory database.
---@param path string
---@return libsql.Database
function native.open(path) end

---Mark a string to bind as a BLOB.
---@param bytes string
---@return libsql.Blob
function native.blob(bytes) end

return native
