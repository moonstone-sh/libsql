# libsql

Typed [libSQL](https://github.com/tursodatabase/libsql) binding for LuaJIT, written in Rust, built and run with
Moonstone. libSQL is Turso's open-contribution fork of SQLite; this binding embeds it for **local** databases
(files and `:memory:`), with no network, replication, Tokio or TLS stack.

```lua
local libsql = require("libsql")

local conn = libsql.connect("mods.db")
conn:exec([[CREATE TABLE IF NOT EXISTS mods (id INTEGER PRIMARY KEY, slug TEXT UNIQUE, version TEXT, sha256 BLOB)]])

conn:transaction(function(tx)
	local insert = tx:prepare("INSERT INTO mods (slug, version) VALUES (:slug, :version)")
	insert:execute({ slug = "sodium", version = "0.2.0" })
	insert:execute({ slug = "lithium", version = "0.6.6" })
end)

for row in conn:rows("SELECT slug, version FROM mods ORDER BY slug") do
	print(row.slug, row.version)
end
```

## API

| Call | Returns |
| --- | --- |
| `libsql.connect(path)` | `conn, db` |
| `libsql.open(path)` / `db:connect()` | `Database` / `Connection` |
| `conn:exec(sql)` | runs a `;`-separated batch without parameters |
| `conn:execute(sql, params?)` | rows changed |
| `conn:query(sql, params?)` | `rows, columns` |
| `conn:query_row(sql, params?)` | first row or `nil` |
| `conn:rows(sql, params?)` | streaming iterator |
| `conn:prepare(sql)` | `Statement` with `execute`, `query`, `query_row`, `rows`, `columns`, `parameter_count`, `reset`, `finalize` |
| `conn:transaction(fn, mode?)` | `fn`'s result; commits, or rolls back and re-raises; nested calls use savepoints |
| `conn:last_insert_rowid()`, `changes()`, `total_changes()`, `is_autocommit()`, `busy_timeout(ms)`, `close()`, `is_closed()` | |
| `libsql.null`, `libsql.blob(s)`, `libsql.version`, `libsql.sqlite_version` | |

Full LuaCATS definitions: [`types/libsql_native.lua`](types/libsql_native.lua).

**Parameters:** a single value, an array `{ a, b, libsql.null }` for `?`, or a map `{ name = v }` for
`:name` / `@name` / `$name` (bare keys get `:`). Use `libsql.null` for NULL inside arrays, since `nil` would end them.

**Values:** numbers with no fractional part (up to 2^53) bind as INTEGER, others as REAL; booleans as 1/0;
strings as TEXT, or BLOB when not valid UTF-8 or wrapped in `libsql.blob`. Rows are tables keyed by column name;
NULL columns are absent. LuaJIT numbers are doubles, so integers above 2^53 come back rounded.

**Errors** are Lua errors prefixed `libsql:`.

## Layout

| Path | What |
| --- | --- |
| `native/lib.rs` | the Rust module `libsql_native` ([mlua](https://github.com/mlua-rs/mlua) `module` mode) |
| `src/libsql/init.lua` | the public Lua module |
| `types/libsql_native.lua` | LuaCATS `---@meta` definitions (outside `src/` so they never shadow the native module) |
| `partiture.lua` | Ballad release: one registry artifact per target |
| `scripts/cross-env.sh` | zig cc as the linker for Windows and macOS cross builds |
| `tests/` | dependency-free spec runner and suite |

The module does not link Lua: it takes the Lua C API from the host LuaJIT at load time, like every Moonstone
native module on ELF hosts. On macOS, `.cargo/config.toml` adds `-undefined dynamic_lookup` for the same effect.

## Develop

Needs Moonstone 0.9+, a Rust toolchain (`cargo`) and a C compiler (libSQL's engine is C).

```sh
moon sync            # also builds libsql_native with cargo ([[build.lua_cmodule]])
moon run test        # run the specs
LUALS=/path/to/lua-language-server moon run check   # LuaLS diagnostics
```

A project that depends on libsql (registry or `path:`) gets `libsql_native` built or downloaded for its target
and the stubs under `.moonstone/env/share/types/libsql/`; add that directory to its `.luarc.json` library.

## Release

```sh
moon run package                                     # host target
. scripts/cross-env.sh                               # zig cc linkers for cross targets
rustup target add x86_64-pc-windows-gnu aarch64-apple-darwin x86_64-apple-darwin
moon run package -- x86_64-linux-gnu x86_64-windows-gnu aarch64-macos x86_64-macos
```

`dist/registry/libsql/` then holds `package.toml` (one `[[artifacts]]` per target), one archive per target and
`publish.sh`. The Windows module imports `lua51.dll`, so it loads in a LuaJIT build that ships that DLL.
