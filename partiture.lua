-- Release packaging for libsql: one registry artifact per target, each with the
-- Lua module, the Rust module `libsql_native` that `moon build --target` builds
-- for that target, and the LuaCATS stubs; one descriptor lists them all.
--
--   moon run package                                   # host target only
--   moon run package -- x86_64-linux-gnu x86_64-windows-gnu aarch64-macos
--
-- Output: dist/registry/libsql/{package.toml, libsql-<version>-<target>.tar.gz, publish.sh}.
-- Cross targets need `rustup target add <triple>` and a linker for it
-- (scripts/cross-env.sh sets zig cc up for that).
local ballad = require("ballad")

local HOST = {
  ["Linux:x86_64"] = "x86_64-linux-gnu",
  ["Linux:aarch64"] = "aarch64-linux-gnu",
  ["Darwin:arm64"] = "aarch64-macos",
  ["Darwin:x86_64"] = "x86_64-macos",
}

local function host_target()
  local handle = io.popen("uname -s; uname -m")
  local os_name, arch = handle:read("*l"), handle:read("*l")
  handle:close()
  return HOST[tostring(os_name) .. ":" .. tostring(arch)] or error("unknown host " .. tostring(os_name) .. " " .. tostring(arch))
end

return ballad.partiture(function(p)
  local moonstone = p:use(ballad.plugins.moonstone)
  local convention = ballad.conventions
  local project = moonstone.project({ root = "." })

  local targets = {}
  for _, value in ipairs(p.invocation.args or {}) do targets[#targets + 1] = value end
  if #targets == 0 then targets[1] = host_target() end
  p.control.value("targets", table.concat(targets, ","), { source = "invocation" })

  local parts = {}
  for _, target in ipairs(targets) do
    parts[#parts + 1] = moonstone.registry.native_package(project, {
      target = target,
      lua_modules = { convention.tree("src") },
      types = "types",
      readme = "README.md",
    })
  end
  local release = moonstone.registry.release(parts, {})
  p.sink.artifact(release, { out = "dist/registry/libsql", product = "release" })
end)
