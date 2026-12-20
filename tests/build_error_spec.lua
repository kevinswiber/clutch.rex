-- A failed command's arguments don't belong in its diagnostic.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("build_error")
local eq, check = T.assert_eq, T.assert_true
local marker = "CLUTCH_TEST_MARKER"

local function failed_install(name, build, approved, expected)
  local repo = T.make_repo(name, name)
  local opts = T.options(Util.join(T.tmp, name))
  if approved then
    opts.security = { require_revision_approval = true }
  end
  T.load({ { name = name, url = repo.url, build = build } }, opts, { name })
  if approved then
    T.grant(T.Config.plugins[name], "install")
  end
  local result = clutch.install({ plugins = name })
  eq(T.denied(result), expected)
  eq(T.records(opts)[name].error, expected)
  local report = Script.format("install", result)
  check(report:find(expected, 1, true), report)
  check(not report:find(marker, 1, true), report)
end

for _, policy in ipairs({ "default", "approved" }) do
  local approved = policy == "approved"
  T.test(policy .. " install reports the step for a quiet shell command", function()
    failed_install("shell_" .. policy, "exit 7 # " .. marker, approved, "Build command failed: step 1 (exit status 7)")
  end)
  T.test(policy .. " install reports the later step for a quiet argument list", function()
    local build = { "exit 0", { assert(Git.shell()), "-c", "exit 12", marker } }
    failed_install("argv_" .. policy, build, approved, "Build command failed: step 2 (exit status 12)")
  end)
end

T.test("the command's own diagnostic takes precedence", function()
  failed_install("noisy", "echo 'missing input' >&2; exit 7", false, "missing input")
end)

T.finish()
