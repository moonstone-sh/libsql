-- Minimal spec runner: `luajit tests/run.lua [filter]`. No dependencies.
package.path = "./src/?.lua;./src/?/init.lua;./tests/?.lua;" .. package.path

---@class Spec
---@field name string
---@field fn fun()

---@type Spec[]
local specs = {}

---@param name string
---@param fn fun()
local function it(name, fn)
	specs[#specs + 1] = { name = name, fn = fn }
end

local filter = arg[1]
local suite = require("libsql_spec")
suite(it)

local passed, failed = 0, 0
for _, spec in ipairs(specs) do
	if not filter or spec.name:find(filter, 1, true) then
		local ok, err = xpcall(spec.fn, debug.traceback)
		if ok then
			passed = passed + 1
			io.write("  ok    ", spec.name, "\n")
		else
			failed = failed + 1
			io.write("  FAIL  ", spec.name, "\n", tostring(err), "\n")
		end
	end
end
io.write(("\n%d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
