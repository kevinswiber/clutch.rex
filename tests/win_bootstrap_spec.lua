-- Run the documented Windows bootstrap under rex config check, with a local remote and
-- the Windows runner's own pipe. Never reload a server selected by the user's environment.
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path

if not require("clutch.core.platform").windows then
  return
end

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Git = require("helpers.git")
local T = require("helpers.build").new("win_bootstrap")

T.test("the Windows guide clones offline, reloads the scratch server and loads the installed copy", function()
  local pipe = os.getenv("REX_SERVER") or ""
  assert(pipe:match("^npipe:////%./pipe/clutch%-%x+$") and #pipe == #"npipe:////./pipe/clutch-" + 32)
  local cli = assert(Process.find_rex_cli())
  local repo = T.make_repo("manager", "clutch")
  repo.commit(
    "lua/clutch/init.lua",
    [[
    return { setup = function(spec)
      assert(spec[1].import == "plugins")
      assert(io.open(os.getenv("LOADED"), "w")):close()
    end }
  ]]
  )
  local guide = assert(Fs.read_file(root .. "/docs/windows.md")):gsub("\r", "")
  local code = assert(guide:match("```lua\n(.-)\n```"))
  local function replace(pattern, value)
    local count
    code, count = code:gsub(pattern, function()
      return value
    end)
    T.assert_eq(count, 1, pattern)
  end
  replace("https://github%.com/kevinswiber/clutch%.rex%.git", "$env:LOCAL_REMOTE")
  -- Only signal success after the real CLI has returned from the reload.
  replace(
    "& %$cli %-%-autostart=false config reload",
    [[& $cli --autostart=false config reload
    [IO.File]::WriteAllText($env:RELOADED, [string]$LASTEXITCODE)]]
  )
  local config = T.tmp .. "/init.lua"
  local data = T.tmp .. "/a & b $HOME ' %TEMP% !"
  local dest = data .. "/rex/clutch/clutch.rex"
  local env = Git.env({
    LOCAL_REMOTE = repo.url,
    GIT_ALLOW_PROTOCOL = "file",
    REX_SERVER = pipe,
    REX_CLUTCH_PATH = "",
    XDG_DATA_HOME = data,
    XDG_STATE_HOME = T.tmp .. "/state",
    LOADED = T.tmp .. "/loaded",
    RELOADED = T.tmp .. "/reloaded",
  })
  local function check()
    local res, err = Process.exec({ cli, "--autostart=false", "config", "check", config }, { env = env, timeout = 10 })
    assert(res and res.ok, err or (res and res.stderr))
  end
  local function wait_for(path)
    for _ = 1, 20 do
      local text = Fs.read_file(path)
      if text and text ~= "" then
        return text
      end
      Process.exec({ "ping.exe", "-n", "2", "127.0.0.1" }, { timeout = 3 })
    end
    error("no bootstrap result in " .. path)
  end
  assert(Fs.write_file(config, code))
  check()
  T.assert_true(not Fs.fast_file_exists(env.LOADED))
  T.assert_eq(wait_for(env.RELOADED), "0", "automatic reload")
  T.assert_eq(Git.run(dest, { "rev-parse", "HEAD" }), repo.head())
  env.GIT_ALLOW_PROTOCOL = "none"
  check()
  T.assert_true(Fs.fast_file_exists(env.LOADED))

  local log = env.XDG_STATE_HOME .. "/rex/clutch/bootstrap.log"
  env.XDG_DATA_HOME = T.tmp .. "/failed"
  check()
  T.assert_true(wait_for(log):find("failed to clone clutch.rex", 1, true))
  assert(os.remove(log))

  -- An existing directory without the entry point still needs attention.
  env.XDG_DATA_HOME = T.tmp .. "/blocked"
  Fs.mkdir_p(env.XDG_DATA_HOME .. "/rex/clutch/clutch.rex")
  check()
  T.assert_true(wait_for(log):find("failed to check destination", 1, true))
  assert(os.remove(log))

  -- Another installer wins after our clone succeeds, before the atomic move.
  env.GIT_ALLOW_PROTOCOL = "file"
  env.XDG_DATA_HOME = T.tmp .. "/race"
  local parent = env.XDG_DATA_HOME .. "/rex/clutch"
  replace(
    "%[IO%.Directory%]::Move%(%$stage, %$dest%)",
    [[
    [IO.Directory]::CreateDirectory($dest + '/lua/clutch') | Out-Null
    [IO.File]::WriteAllText($dest + '/lua/clutch/init.lua', 'keep')
    [IO.Directory]::Move($stage, $dest)
  ]]
  )
  assert(Fs.write_file(config, code))
  check()
  T.assert_true(wait_for(log):find("another install won", 1, true))
  T.assert_eq(Fs.read_file(parent .. "/clutch.rex/lua/clutch/init.lua"), "keep")
  T.assert_eq(#Fs.list_dir(parent), 1, "losing clone removed its own staging directory")
end)

T.finish()
