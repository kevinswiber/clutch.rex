-- The platform module: the home directory and absolute paths, as each operating system has them,
-- and the plugin specs and shell hook paths that depend on them. The Windows answers are checked
-- on every OS by switching `Platform.windows` for one test.
--
--   tests/run.sh rex tests/platform_spec.lua
--   luajit tests/platform_spec.lua
--   lua5.4 tests/platform_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("platform")

io.stderr:write("Running clutch.rex platform tests in " .. _VERSION .. "...\n")

--- Run `fn` as on Windows, or as on any other OS. With `vars`, they are the whole environment.
---@param windows boolean
---@param vars? table<string, string>
---@param fn fun()
local function on(windows, vars, fn)
  local was, getenv = Platform.windows, os.getenv
  Platform.windows = windows
  if vars then
    -- `rawset`, because the linters treat `os` as read-only; it is put back below.
    rawset(os, "getenv", function(name)
      return vars[name]
    end)
  end
  local ok, err = pcall(fn)
  Platform.windows = was
  rawset(os, "getenv", getenv)
  if not ok then
    error(err, 0)
  end
end

T.test("this OS is Windows exactly when Lua's directory separator is a backslash", function()
  T.assert_eq(Platform.windows, package.config:sub(1, 1) == "\\")
end)

T.test("home is HOME everywhere but Windows", function()
  on(false, { HOME = "/home/me", USERPROFILE = "C:\\Users\\me" }, function()
    T.assert_eq(Platform.home(), "/home/me")
  end)
  on(false, { USERPROFILE = "C:\\Users\\me" }, function()
    T.assert_eq(Platform.home(), "", "USERPROFILE means nothing here")
  end)
  on(false, { HOME = "" }, function()
    T.assert_eq(Platform.home(), "")
  end)
end)

T.test("home on Windows is USERPROFILE, then HOME", function()
  on(true, { HOME = "C:\\msys\\home\\me", USERPROFILE = "C:\\Users\\me" }, function()
    T.assert_eq(Platform.home(), "C:\\Users\\me")
  end)
  on(true, { HOME = "C:\\msys\\home\\me", USERPROFILE = "" }, function()
    T.assert_eq(Platform.home(), "C:\\msys\\home\\me", "an empty USERPROFILE doesn't count")
  end)
  on(true, {}, function()
    T.assert_eq(Platform.home(), "")
  end)
end)

T.test("`~` expands to the home directory", function()
  local home = Platform.home()
  T.assert_true(home ~= "", "the test run has a home directory")
  T.assert_eq(Util.norm("~/plugins/x"), Util.norm(home) .. "/plugins/x")
end)

T.test("an absolute path starts with a slash", function()
  on(false, {}, function()
    T.assert_eq(Platform.is_abs("/"), true)
    T.assert_eq(Platform.is_abs("/usr/bin"), true)
    for _, path in ipairs({ "usr/bin", "./x", "../x", "~/x", "C:/x", "C:\\x", "\\x", "\\\\server\\share" }) do
      T.assert_eq(Platform.is_abs(path), false, path)
    end
  end)
end)

T.test("on Windows a drive or a leading backslash is absolute too", function()
  on(true, {}, function()
    for _, path in ipairs({ "/x", "C:/x", "c:\\x", "Z:/", "\\x", "\\\\server\\share\\x" }) do
      T.assert_eq(Platform.is_abs(path), true, path)
    end
    for _, path in ipairs({ "x", "./x", "..\\x", "C:", "C:x", "1:/x", "~/x" }) do
      T.assert_eq(Platform.is_abs(path), false, path)
    end
  end)
end)

T.test("nothing but a non-empty string is an absolute path", function()
  for _, windows in ipairs({ false, true }) do
    on(windows, {}, function()
      T.assert_eq(Platform.is_abs(""), false)
      T.assert_eq(Platform.is_abs(nil), false)
      T.assert_eq(Platform.is_abs(5), false)
      T.assert_eq(Platform.is_abs({}), false)
    end)
  end
end)

T.test("on Windows a plugin given as a drive path is a local directory", function()
  local opts = T.options(Util.join(T.tmp, "drive"))
  on(true, nil, function()
    T.load({ { "C:/plugins/drivey" } }, opts, {})
  end)
  T.assert_eq(Config.plugins.drivey.dir, "C:/plugins/drivey")
  T.assert_eq(Config.plugins.drivey.url, nil)

  -- Anywhere else the same text is an owner and a repository.
  if not Platform.windows then
    T.load({ { "C:/plugins/drivey" } }, opts, {})
    T.assert_true(Config.plugins.drivey.url ~= nil, "a repository to clone")
  end
end)

--- A local plugin whose `clutch.lua` names `C:/hooks/x.zsh` as its zsh hook, and an ordinary
--- bash hook. Off Windows the first is a file inside the plugin, in a directory called `C:`
--- (which Windows can't have).
local function drive_hook_plugin(name)
  local dir = Util.join(T.tmp, name)
  Fs.mkdir_p(Util.join(dir, "lua"))
  Fs.write_file(Util.join(dir, "lua", name .. ".lua"), "return { setup = function() end }\n")
  if not Platform.windows then
    Fs.mkdir_p(Util.join(dir, "C:", "hooks"))
    Fs.write_file(Util.join(dir, "C:", "hooks", "x.zsh"), "export X=1\n")
  end
  Fs.write_file(Util.join(dir, "clutch.lua"), 'return { shell = { zsh = "C:/hooks/x.zsh", bash = "shell/ok.bash" } }\n')
  return dir
end

T.test("on Windows a plugin's clutch.lua can't name a shell hook on a drive", function()
  local dir = drive_hook_plugin("hooky")
  local opts = T.options(Util.join(T.tmp, "hooky_root"))
  on(true, nil, function()
    T.load({ { dir = dir, name = "hooky" } }, opts, { "hooky" })
  end)
  T.assert_eq(Config.plugins.hooky._.pkg_shell.zsh, nil)
  T.assert_eq(Config.plugins.hooky._.pkg_shell.bash, "shell/ok.bash", "the ordinary hook is kept")

  if not Platform.windows then
    T.load({ { dir = dir, name = "hooky" } }, opts, { "hooky" })
    T.assert_eq(Config.plugins.hooky._.pkg_shell.zsh, "C:/hooks/x.zsh", "a relative path anywhere else")
  end
end)

T.test("on Windows shell hook discovery skips a hook path on a drive", function()
  local dir = drive_hook_plugin("findy")
  local plugin = { dir = dir, _ = { installed = true, pkg_shell = { zsh = "C:/hooks/x.zsh" } } }
  on(true, nil, function()
    T.assert_eq(#Shell.discover(plugin).zsh, 0)
  end)
  if not Platform.windows then
    T.assert_eq(#Shell.discover(plugin).zsh, 1, "a file inside the plugin anywhere else")
  end
end)

T.finish()
