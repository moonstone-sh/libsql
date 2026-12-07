//! `libsql_native`: a LuaJIT C module exposing local libSQL databases.
//!
//! Built with mlua's `module` feature: the shared library does not link Lua and
//! resolves the Lua C API from the host interpreter when `require` loads it.
//! The public, typed surface is the `libsql` Lua module (see `src/libsql/init.lua`
//! and `types/libsql.lua`); this crate is its engine.
//!
//! libSQL's local API is `async` but never waits on I/O for local files, so each
//! call is driven to completion on the calling thread with a minimal executor.

use std::cell::{Cell, RefCell};
use std::future::Future;

use futures::executor::block_on;
use mlua::prelude::*;
use mlua::{AnyUserData, LightUserData, MultiValue, UserData, UserDataMethods};

/// Error raised to Lua; prefixed so the origin is clear in tracebacks.
fn db_err(err: libsql::Error) -> LuaError {
    LuaError::runtime(format!("libsql: {err}"))
}

fn run<T>(future: impl Future<Output = libsql::Result<T>>) -> LuaResult<T> {
    block_on(future).map_err(db_err)
}

// ---------------------------------------------------------------------------
// Values
// ---------------------------------------------------------------------------

/// Wrapper that forces a Lua string to be bound as a BLOB (`libsql.blob(s)`).
struct Blob(Vec<u8>);

impl UserData for Blob {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_meta_method(LuaMetaMethod::Len, |_, this, ()| Ok(this.0.len()));
        methods.add_meta_method(LuaMetaMethod::ToString, |_, this, ()| {
            Ok(format!("libsql.blob({} bytes)", this.0.len()))
        });
    }
}

/// 2^53: the largest range in which every integer is exact in a Lua 5.1 number.
const EXACT_INT: f64 = 9_007_199_254_740_992.0;

fn to_sql(value: LuaValue) -> LuaResult<libsql::Value> {
    Ok(match value {
        LuaValue::Nil => libsql::Value::Null,
        // `libsql.null` is the NULL light userdata; it can sit in a params array.
        LuaValue::LightUserData(ptr) if ptr.0.is_null() => libsql::Value::Null,
        LuaValue::Boolean(b) => libsql::Value::Integer(b as i64),
        LuaValue::Integer(i) => libsql::Value::Integer(i),
        LuaValue::Number(n) => {
            if n.is_finite() && n.fract() == 0.0 && n.abs() <= EXACT_INT {
                libsql::Value::Integer(n as i64)
            } else {
                libsql::Value::Real(n)
            }
        }
        LuaValue::String(s) => match s.to_str() {
            Ok(text) => libsql::Value::Text(text.to_owned()),
            Err(_) => libsql::Value::Blob(s.as_bytes().to_vec()),
        },
        LuaValue::UserData(ud) if ud.is::<Blob>() => {
            libsql::Value::Blob(ud.borrow::<Blob>()?.0.clone())
        }
        other => {
            return Err(LuaError::runtime(format!(
                "libsql: cannot bind a value of type {}",
                other.type_name()
            )));
        }
    })
}

fn from_sql(lua: &Lua, value: libsql::Value) -> LuaResult<LuaValue> {
    Ok(match value {
        libsql::Value::Null => LuaValue::Nil,
        // Lua 5.1 numbers are doubles: integers beyond 2^53 lose precision.
        libsql::Value::Integer(i) => LuaValue::Number(i as f64),
        libsql::Value::Real(r) => LuaValue::Number(r),
        libsql::Value::Text(t) => LuaValue::String(lua.create_string(&t)?),
        libsql::Value::Blob(b) => LuaValue::String(lua.create_string(&b)?),
    })
}

/// Lua params -> libSQL params.
///
/// - `nil` / absent: no parameters
/// - array table `{ a, b, libsql.null }`: positional (`?`, `?1`)
/// - map table `{ name = v }` or `{ [":name"] = v }`: named (`:name`, `@name`, `$name`)
/// - any other single value: one positional parameter
fn to_params(value: Option<LuaValue>) -> LuaResult<libsql::params::Params> {
    use libsql::params::Params;

    let table = match value {
        None | Some(LuaValue::Nil) => return Ok(Params::None),
        Some(LuaValue::Table(t)) => t,
        Some(single) => return Ok(Params::Positional(vec![to_sql(single)?])),
    };

    let mut positional: Vec<(i64, libsql::Value)> = Vec::new();
    let mut named: Vec<(String, libsql::Value)> = Vec::new();
    for pair in table.pairs::<LuaValue, LuaValue>() {
        let (key, value) = pair?;
        match key {
            LuaValue::Integer(i) if i >= 1 => positional.push((i, to_sql(value)?)),
            LuaValue::Number(n) if n >= 1.0 && n.fract() == 0.0 => {
                positional.push((n as i64, to_sql(value)?))
            }
            LuaValue::String(s) => {
                let key = s.to_str()?.to_owned();
                let key = if key.starts_with([':', '@', '$']) {
                    key
                } else {
                    format!(":{key}")
                };
                named.push((key, to_sql(value)?));
            }
            other => {
                return Err(LuaError::runtime(format!(
                    "libsql: invalid parameter key of type {}",
                    other.type_name()
                )));
            }
        }
    }

    match (positional.is_empty(), named.is_empty()) {
        (true, true) => Ok(Params::None),
        (false, true) => {
            positional.sort_by_key(|(i, _)| *i);
            if positional
                .iter()
                .enumerate()
                .any(|(n, (i, _))| *i != n as i64 + 1)
            {
                return Err(LuaError::runtime(
                    "libsql: positional parameters have a gap; use libsql.null for NULL",
                ));
            }
            Ok(Params::Positional(
                positional.into_iter().map(|(_, v)| v).collect(),
            ))
        }
        (true, false) => Ok(Params::Named(named)),
        (false, false) => Err(LuaError::runtime(
            "libsql: parameters mix positional and named keys",
        )),
    }
}

// ---------------------------------------------------------------------------
// Rows
// ---------------------------------------------------------------------------

fn column_names(rows: &libsql::Rows) -> Vec<String> {
    (0..rows.column_count())
        .map(|i| rows.column_name(i).unwrap_or("").to_owned())
        .collect()
}

fn row_to_table(lua: &Lua, row: &libsql::Row, columns: &[String]) -> LuaResult<LuaTable> {
    let table = lua.create_table_with_capacity(0, columns.len())?;
    for (i, name) in columns.iter().enumerate() {
        let value = row.get_value(i as i32).map_err(db_err)?;
        table.raw_set(name.as_str(), from_sql(lua, value)?)?;
    }
    Ok(table)
}

/// Read every row: returns `rows, columns`.
fn collect_rows(lua: &Lua, mut rows: libsql::Rows) -> LuaResult<(LuaTable, Vec<String>)> {
    let columns = column_names(&rows);
    let out = lua.create_table()?;
    let mut n = 0;
    while let Some(row) = run(rows.next())? {
        n += 1;
        out.raw_set(n, row_to_table(lua, &row, &columns)?)?;
    }
    Ok((out, columns))
}

/// First row or `nil`.
fn first_row(lua: &Lua, mut rows: libsql::Rows) -> LuaResult<Option<LuaTable>> {
    let columns = column_names(&rows);
    match run(rows.next())? {
        Some(row) => Ok(Some(row_to_table(lua, &row, &columns)?)),
        None => Ok(None),
    }
}

/// Streaming iterator for `for row in conn:rows(sql, params) do ... end`.
fn rows_iterator(lua: &Lua, rows: libsql::Rows) -> LuaResult<LuaFunction> {
    let columns = column_names(&rows);
    let rows = RefCell::new(Some(rows));
    lua.create_function(move |lua, ()| {
        let mut slot = rows.borrow_mut();
        let Some(current) = slot.as_mut() else {
            return Ok(None);
        };
        match run(current.next())? {
            Some(row) => Ok(Some(row_to_table(lua, &row, &columns)?)),
            None => {
                *slot = None; // finished: release the cursor
                Ok(None)
            }
        }
    })
}

// ---------------------------------------------------------------------------
// Database
// ---------------------------------------------------------------------------

struct Database(libsql::Database);

impl UserData for Database {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("connect", |_, this, ()| {
            Ok(Connection::new(this.0.connect().map_err(db_err)?))
        });
        methods.add_meta_method(LuaMetaMethod::ToString, |_, _, ()| Ok("libsql.Database"));
    }
}

// ---------------------------------------------------------------------------
// Connection
// ---------------------------------------------------------------------------

struct Connection {
    inner: RefCell<Option<libsql::Connection>>,
    /// Depth of `transaction()` calls; nested levels use SAVEPOINTs.
    depth: Cell<u32>,
}

impl Connection {
    fn new(conn: libsql::Connection) -> Self {
        Self {
            inner: RefCell::new(Some(conn)),
            depth: Cell::new(0),
        }
    }

    /// A handle to the open connection (cheap clone of an Arc), so no Rust
    /// borrow is held while Lua code runs.
    fn get(&self) -> LuaResult<libsql::Connection> {
        self.inner
            .borrow()
            .clone()
            .ok_or_else(|| LuaError::runtime("libsql: connection is closed"))
    }
}

type SqlArgs = (String, Option<LuaValue>);

impl UserData for Connection {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("execute", |_, this, (sql, params): SqlArgs| {
            let conn = this.get()?;
            Ok(run(conn.execute(&sql, to_params(params)?))? as f64)
        });

        methods.add_method("exec", |_, this, sql: String| {
            let conn = this.get()?;
            run(conn.execute_batch(&sql))?;
            Ok(())
        });

        methods.add_method("query", |lua, this, (sql, params): SqlArgs| {
            let conn = this.get()?;
            collect_rows(lua, run(conn.query(&sql, to_params(params)?))?)
        });

        methods.add_method("query_row", |lua, this, (sql, params): SqlArgs| {
            let conn = this.get()?;
            first_row(lua, run(conn.query(&sql, to_params(params)?))?)
        });

        methods.add_method("rows", |lua, this, (sql, params): SqlArgs| {
            let conn = this.get()?;
            rows_iterator(lua, run(conn.query(&sql, to_params(params)?))?)
        });

        methods.add_method("prepare", |_, this, sql: String| {
            let conn = this.get()?;
            Ok(Statement(RefCell::new(Some(run(conn.prepare(&sql))?))))
        });

        // conn:transaction(fn, mode?) -> ...fn results
        // Commits when fn returns, rolls back and re-raises when it errors.
        // Nested calls become SAVEPOINTs.
        methods.add_function(
            "transaction",
            |_, (ud, body, mode): (AnyUserData, LuaFunction, Option<String>)| {
                let (conn, depth) = {
                    let this = ud.borrow::<Connection>()?;
                    (this.get()?, this.depth.get())
                };
                let savepoint = format!("libsql_lua_{depth}");
                let begin = if depth == 0 {
                    match mode.as_deref() {
                        None | Some("deferred") => "BEGIN DEFERRED".to_owned(),
                        Some("immediate") => "BEGIN IMMEDIATE".to_owned(),
                        Some("exclusive") => "BEGIN EXCLUSIVE".to_owned(),
                        Some(other) => {
                            return Err(LuaError::runtime(format!(
                                "libsql: unknown transaction mode '{other}' (deferred|immediate|exclusive)"
                            )));
                        }
                    }
                } else {
                    format!("SAVEPOINT {savepoint}")
                };
                run(conn.execute_batch(&begin))?;

                let set_depth = |d: u32| -> LuaResult<()> {
                    ud.borrow::<Connection>()?.depth.set(d);
                    Ok(())
                };
                set_depth(depth + 1)?;
                let result = body.call::<MultiValue>(ud.clone());
                set_depth(depth)?;

                let (commit, rollback) = if depth == 0 {
                    ("COMMIT".to_owned(), "ROLLBACK".to_owned())
                } else {
                    (
                        format!("RELEASE {savepoint}"),
                        format!("ROLLBACK TO {savepoint}; RELEASE {savepoint}"),
                    )
                };
                match result {
                    Ok(values) => match run(conn.execute_batch(&commit)) {
                        Ok(_) => Ok(values),
                        Err(err) => {
                            let _ = run(conn.execute_batch(&rollback));
                            Err(err)
                        }
                    },
                    Err(err) => {
                        // The body may already have ended the transaction itself.
                        if depth > 0 || !conn.is_autocommit() {
                            let _ = run(conn.execute_batch(&rollback));
                        }
                        Err(err)
                    }
                }
            },
        );

        methods.add_method("last_insert_rowid", |_, this, ()| {
            Ok(this.get()?.last_insert_rowid() as f64)
        });
        methods.add_method("changes", |_, this, ()| Ok(this.get()?.changes() as f64));
        methods.add_method("total_changes", |_, this, ()| {
            Ok(this.get()?.total_changes() as f64)
        });
        methods.add_method("is_autocommit", |_, this, ()| {
            Ok(this.get()?.is_autocommit())
        });
        methods.add_method("busy_timeout", |_, this, ms: u64| {
            this.get()?
                .busy_timeout(std::time::Duration::from_millis(ms))
                .map_err(db_err)
        });
        methods.add_method("is_closed", |_, this, ()| Ok(this.inner.borrow().is_none()));
        methods.add_method("close", |_, this, ()| {
            this.inner.borrow_mut().take();
            Ok(())
        });
        methods.add_meta_method(LuaMetaMethod::ToString, |_, this, ()| {
            Ok(if this.inner.borrow().is_some() {
                "libsql.Connection"
            } else {
                "libsql.Connection (closed)"
            })
        });
    }
}

// ---------------------------------------------------------------------------
// Statement
// ---------------------------------------------------------------------------

struct Statement(RefCell<Option<libsql::Statement>>);

impl Statement {
    /// Run `f` with the statement reset before use, so a statement can be
    /// executed repeatedly with fresh parameters.
    fn with<T>(&self, f: impl FnOnce(&mut libsql::Statement) -> LuaResult<T>) -> LuaResult<T> {
        let mut slot = self.0.borrow_mut();
        let stmt = slot
            .as_mut()
            .ok_or_else(|| LuaError::runtime("libsql: statement is finalized"))?;
        stmt.reset();
        f(stmt)
    }
}

type ParamArg = Option<LuaValue>;

impl UserData for Statement {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("execute", |_, this, params: ParamArg| {
            this.with(|stmt| Ok(run(stmt.execute(to_params(params)?))? as f64))
        });
        methods.add_method("query", |lua, this, params: ParamArg| {
            this.with(|stmt| collect_rows(lua, run(stmt.query(to_params(params)?))?))
        });
        methods.add_method("query_row", |lua, this, params: ParamArg| {
            this.with(|stmt| first_row(lua, run(stmt.query(to_params(params)?))?))
        });
        methods.add_method("rows", |lua, this, params: ParamArg| {
            this.with(|stmt| rows_iterator(lua, run(stmt.query(to_params(params)?))?))
        });
        methods.add_method("columns", |_, this, ()| {
            this.with(|stmt| {
                Ok(stmt
                    .columns()
                    .iter()
                    .map(|c| c.name().to_owned())
                    .collect::<Vec<_>>())
            })
        });
        methods.add_method("parameter_count", |_, this, ()| {
            this.with(|stmt| Ok(stmt.parameter_count()))
        });
        methods.add_method("reset", |_, this, ()| this.with(|_| Ok(())));
        methods.add_method("finalize", |_, this, ()| {
            if let Some(mut stmt) = this.0.borrow_mut().take() {
                stmt.finalize();
            }
            Ok(())
        });
        methods.add_meta_method(LuaMetaMethod::ToString, |_, _, ()| Ok("libsql.Statement"));
    }
}

// ---------------------------------------------------------------------------
// Module
// ---------------------------------------------------------------------------

#[mlua::lua_module]
fn libsql_native(lua: &Lua) -> LuaResult<LuaTable> {
    let module = lua.create_table()?;

    module.set(
        "open",
        lua.create_function(|_, path: String| {
            Ok(Database(run(libsql::Builder::new_local(path).build())?))
        })?,
    )?;
    module.set(
        "blob",
        lua.create_function(|_, s: LuaString| Ok(Blob(s.as_bytes().to_vec())))?,
    )?;
    module.set("null", LightUserData(std::ptr::null_mut()))?;
    module.set("sqlite_version", libsql::version())?;
    module.set("version", env!("CARGO_PKG_VERSION"))?;
    Ok(module)
}
