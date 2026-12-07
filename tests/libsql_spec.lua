local libsql = require("libsql")

---@param actual any
---@param expected any
---@param what? string
local function eq(actual, expected, what)
	if actual ~= expected then
		error(("%s: expected %s, got %s"):format(what or "value", tostring(expected), tostring(actual)), 2)
	end
end

---Assert that `fn` raises an error whose message contains `needle`.
---@param needle string
---@param fn fun()
local function raises(needle, fn)
	local ok, err = pcall(fn)
	if ok then
		error("expected an error containing '" .. needle .. "'", 2)
	end
	if not tostring(err):find(needle, 1, true) then
		error(("expected error containing '%s', got: %s"):format(needle, tostring(err)), 2)
	end
end

---@return libsql.Connection
local function people()
	local conn = libsql.connect(":memory:")
	conn:exec([[
		CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER, score REAL, avatar BLOB);
		INSERT INTO people (name, age, score) VALUES ('ada', 36, 9.5), ('linus', 54, 7.25);
	]])
	return conn
end

---@param it fun(name: string, fn: fun())
return function(it)
	it("exposes versions and the NULL sentinel", function()
		eq(type(libsql.version), "string", "version")
		assert(libsql.sqlite_version:match("^3%.%d+%.%d+"), "sqlite_version " .. libsql.sqlite_version)
		eq(type(libsql.null), "userdata", "null")
	end)

	it("queries with positional, single and named parameters", function()
		local conn = people()
		local rows, columns = conn:query("SELECT name, age FROM people WHERE age > ? ORDER BY id", { 30 })
		eq(#rows, 2, "row count")
		eq(rows[1].name, "ada")
		eq(rows[2].age, 54)
		eq(columns[1], "name")
		eq(columns[2], "age")

		eq(conn:query_row("SELECT name FROM people WHERE id = ?", 2).name, "linus", "single scalar param")
		eq(conn:query_row("SELECT name FROM people WHERE name = :n", { n = "ada" }).name, "ada", "bare named key")
		eq(conn:query_row("SELECT name FROM people WHERE age = @a", { ["@a"] = 54 }).name, "linus", "prefixed key")
		eq(conn:query_row("SELECT 1 AS x WHERE 0"), nil, "query_row with no rows")
	end)

	it("round-trips NULL, booleans, integers, reals and text", function()
		local conn = libsql.connect(":memory:")
		local row = assert(
			conn:query_row(
				"SELECT ? AS a, ? AS b, ? AS c, ? AS d, ? AS e, ? AS f, typeof(?) AS t1, typeof(?) AS t2",
				{ libsql.null, true, 2 ^ 53, 1.5, "héllo", false, 3, 3.25 }
			)
		)
		eq(row.a, nil, "NULL reads as nil")
		eq(row.b, 1, "true binds as 1")
		eq(row.c, 2 ^ 53, "2^53 stays exact")
		eq(row.d, 1.5)
		eq(row.e, "héllo", "UTF-8 text")
		eq(row.f, 0, "false binds as 0")
		eq(row.t1, "integer", "integral number binds as INTEGER")
		eq(row.t2, "real", "fractional number binds as REAL")
		eq(conn:query_row("SELECT :v IS NULL AS is_null", { v = libsql.null }).is_null, 1, "named NULL")
	end)

	it("round-trips binary blobs", function()
		local conn = people()
		local bytes = "\0\1\2\255png\0"
		conn:execute("UPDATE people SET avatar = ? WHERE id = 1", libsql.blob(bytes))
		local row =
			assert(conn:query_row("SELECT avatar, typeof(avatar) AS t, length(avatar) AS n FROM people WHERE id = 1"))
		eq(row.avatar, bytes, "blob bytes")
		eq(row.t, "blob")
		eq(row.n, #bytes)
		eq(#libsql.blob(bytes), #bytes, "blob __len")
		local invalid_utf8 = "\255\254"
		eq(conn:query_row("SELECT typeof(?) AS t", invalid_utf8).t, "blob", "non-UTF-8 string binds as BLOB")
	end)

	it("reports changes and last_insert_rowid", function()
		local conn = people()
		eq(conn:execute("INSERT INTO people (name) VALUES (?)", "grace"), 1, "execute returns changes")
		eq(conn:last_insert_rowid(), 3)
		eq(conn:execute("UPDATE people SET age = age + 1"), 3)
		eq(conn:changes(), 3)
		assert(conn:total_changes() >= 4, "total_changes")
	end)

	it("reuses prepared statements", function()
		local conn = people()
		local insert = conn:prepare("INSERT INTO people (name, age) VALUES (:name, :age)")
		eq(insert:parameter_count(), 2)
		for i = 1, 100 do
			insert:execute({ name = "user" .. i, age = i })
		end
		local count = conn:prepare("SELECT count(*) AS n FROM people WHERE age <= ?")
		eq(count:query_row(50).n, 51, "50 inserted plus the seed row aged 36")
		eq(count:query_row(10).n, 10, "statement resets between calls")
		eq(count:columns()[1], "n")
		insert:finalize()
		raises("statement is finalized", function()
			insert:execute({ name = "x", age = 1 })
		end)
	end)

	it("streams rows and allows breaking early", function()
		local conn = people()
		conn:exec(
			"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000) INSERT INTO people (name, age) SELECT 'p' || i, i FROM n"
		)
		local seen, total = 0, 0
		for row in conn:rows("SELECT age FROM people WHERE name LIKE 'p%' ORDER BY age") do
			seen = seen + 1
			total = total + row.age
		end
		eq(seen, 1000)
		eq(total, 500500)
		for row in conn:prepare("SELECT age FROM people ORDER BY age"):rows() do
			if row.age then
				break
			end
		end
		eq(conn:query_row("SELECT count(*) AS n FROM people").n, 1002, "connection usable after break")
	end)

	it("commits a transaction and returns the body's value", function()
		local conn = people()
		local id = conn:transaction(function(tx)
			tx:execute("INSERT INTO people (name) VALUES ('margaret')")
			return tx:last_insert_rowid()
		end, "immediate")
		eq(id, 3)
		eq(conn:is_autocommit(), true, "back in autocommit")
		eq(conn:query_row("SELECT name FROM people WHERE id = 3").name, "margaret")
	end)

	it("rolls back and re-raises when the body fails", function()
		local conn = people()
		raises("boom", function()
			conn:transaction(function(tx)
				tx:execute("DELETE FROM people")
				error("boom")
			end)
		end)
		eq(conn:query_row("SELECT count(*) AS n FROM people").n, 2, "delete rolled back")
		eq(conn:is_autocommit(), true)
	end)

	it("nests transactions with savepoints", function()
		local conn = people()
		conn:transaction(function(tx)
			tx:execute("INSERT INTO people (name) VALUES ('outer')")
			local ok = pcall(tx.transaction, tx, function(inner)
				inner:execute("INSERT INTO people (name) VALUES ('inner')")
				error("inner fails")
			end)
			eq(ok, false, "inner error propagates")
			tx:transaction(function(inner)
				inner:execute("INSERT INTO people (name) VALUES ('inner2')")
			end)
		end)
		local names = {}
		for row in conn:rows("SELECT name FROM people WHERE id > 2 ORDER BY id") do
			names[#names + 1] = row.name
		end
		eq(table.concat(names, ","), "outer,inner2", "only the failed savepoint rolled back")
	end)

	it("rejects bad transaction modes and parameter shapes", function()
		local conn = people()
		raises("unknown transaction mode", function()
			---@diagnostic disable-next-line: param-type-mismatch
			conn:transaction(function() end, "sometimes")
		end)
		raises("gap", function()
			conn:query("SELECT ?, ?, ?", { [1] = 1, [3] = 3 })
		end)
		raises("mix positional and named", function()
			conn:query("SELECT ?", { 1, name = "x" })
		end)
		raises("cannot bind", function()
			---@diagnostic disable-next-line: param-type-mismatch
			conn:query("SELECT ?", { {} })
		end)
	end)

	it("raises SQL errors with a libsql prefix", function()
		local conn = people()
		raises("libsql:", function()
			conn:query("SELECT * FROM nowhere")
		end)
		raises("UNIQUE", function()
			conn:execute("INSERT INTO people (id, name) VALUES (1, 'dup')")
		end)
	end)

	it("refuses use after close", function()
		local conn = people()
		local stmt = conn:prepare("SELECT count(*) AS n FROM people")
		conn:close()
		eq(conn:is_closed(), true)
		raises("connection is closed", function()
			conn:query("SELECT 1")
		end)
		eq(stmt:query_row().n, 2, "prepared statement outlives close")
	end)

	it("persists to a file and outlives the Database object", function()
		local path = os.tmpname()
		os.remove(path)
		do
			local conn = libsql.connect(path)
			conn:exec("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT); INSERT INTO kv VALUES ('a', '1');")
			collectgarbage()
			collectgarbage()
			eq(conn:query_row("SELECT v FROM kv").v, "1", "connection valid after db is collected")
			conn:close()
		end
		local db = libsql.open(path)
		local a, b = db:connect(), db:connect()
		b:execute("INSERT INTO kv VALUES ('b', '2')")
		eq(a:query_row("SELECT count(*) AS n FROM kv").n, 2, "second connection sees writes")
		a:close()
		b:close()
		os.remove(path)
	end)
end
