-- Exercise the copyable line in a disposable script. Never load or edit a user's profile.
local src = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root = src:match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("ps")
local eq = T.assert_eq
local bom = "\239\187\191"
local bins = {}
local pwsh = Process.which("pwsh")
if pwsh then
  bins[#bins + 1] = pwsh
end
if Platform.windows then
  bins[#bins + 1] = assert(Process.which("powershell"))
end
for _, bin in ipairs(bins) do
  io.stderr:write("  Testing profile with " .. bin .. "\n")
end
if #bins == 0 then
  io.stderr:write("  SKIP  PowerShell execution only: pwsh not installed\n")
end

local function profile(expect)
  local st = Shell.status()
  local line = st.snippets.powershell
  eq(st.loaders.powershell, Shell.loader_path("powershell"))
  eq(line, Shell.snippet("powershell"))
  local loader = assert(Fs.read_file(st.loaders.powershell))
  eq(loader:find("/hooks/", 1, true) ~= nil, expect ~= "absent", "loader references a snapshot")
  eq(line:find("[^ -~]"), nil, "profile line is ASCII")
  local path = T.tmp .. "/profile.ps1"
  assert(Fs.write_file(path, "$ErrorActionPreference = 'Stop'\n" .. line .. [[

if (Test-Path Function:Get-ClutchFixture) { Get-ClutchFixture } else { 'absent' }
]]))
  for _, bin in ipairs(bins) do
    local res =
      assert(Process.exec({ bin, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", path }, { timeout = 12 }))
    eq(res.ok, true, bin .. ": " .. res.stderr)
    eq(Util.trim(res.stdout), expect, bin .. ": " .. line)
  end
end

T.test("PowerShell pins approvals and refreshes explicit opt-ins on sync", function()
  local dir = T.tmp .. "/plugin"
  local hook = dir .. "/shell/powershell/a.ps1"
  local content = bom .. "function Get-ClutchFixture { [int][char]'é' }\r\n"
  assert(Fs.write_file(hook, content))
  local opts = T.options(T.tmp .. "/setup", { root = T.tmp .. "/it's [x] & $([int]2) ` %27 ’é" })
  local function setup(pref)
    T.load({ { name = "psplug", dir = dir, shell = pref } }, opts, {})
    local st = Shell.sync_loaders()
    assert(not st.error, st.error)
    return st.plugins[1].shells.powershell[1].state
  end
  eq(setup(nil), "pending")
  local loader = Shell.loader_path("powershell")
  eq(loader, opts.root .. "/shell/init.ps1")
  eq(assert(Fs.read_file(loader)):sub(1, 3), bom)
  profile("absent")
  local review = Shell.review("psplug")
  eq(review.hooks[1].shell, "powershell")
  eq(review.hooks[1].state, "pending")
  local digest = assert(review.hooks[1].sha256)
  assert(Shell.approve("psplug", "powershell"))
  local snapshot = Shell.hooks_dir() .. "/" .. digest .. ".ps1"
  eq(Fs.read_file(snapshot), content)
  eq(Shell.sha256(snapshot), digest)
  assert(assert(Fs.read_file(loader)):find("/hooks/" .. digest .. ".ps1", 1, true))
  assert(Fs.write_file(hook, "function Get-ClutchFixture { 'changed' }\n"))
  profile("233")
  eq(setup(nil), "changed")
  eq(Fs.fast_file_exists(snapshot), false)
  profile("absent")
  local ok, why = Shell.approve("psplug", "powershell")
  eq(ok, false)
  assert(why and why:find("Changed since", 1, true))
  eq(Shell.review("psplug").hooks[1].state, "changed")
  assert(Shell.approve("psplug"))
  profile("changed")
  eq(setup(false), "disabled")
  eq(setup({ powershell = false }), "disabled")
  profile("absent")
  eq(setup(nil), "approved")
  assert(Shell.revoke("psplug", "powershell"))
  eq(Shell.review("psplug").hooks[1].state, "pending")
  profile("absent")

  eq(setup(true), "enabled")
  profile("changed")
  assert(Fs.write_file(hook, "function Get-ClutchFixture { 'new' }"))
  eq(setup(true), "enabled")
  profile("new")
  eq(setup({ powershell = true }), "enabled")
  eq(Shell.review("psplug").hooks[1].state, "enabled")
  eq(setup(nil), "pending", "opt-in creates no permanent approval")
  assert(Fs.write_file(hook, "# unmarked é"))
  eq(setup(true), "changed")
  profile("absent")
end)

-- A session can put itself in Constrained Language Mode. This checks what that mode lets the
-- line and the loader do. It doesn't stand for an enforced policy, which also decides which
-- scripts run in the mode.
T.test("The profile line loads approved hooks in Constrained Language Mode", function()
  local cases = {
    { "ascii", "plain" },
    { "accents", "Ünï çé" },
    { "apostrophes", "it's ''here''" },
    { "apostrophes and accents", "it's ''hére''" },
    { "curly quotes", "‘a’ ‚b‛ “c”" },
    { "percent escapes", "100%25 %C3%A9 %27" },
    { "percent escapes and accents", "é %C3%A9 %27 %" },
    { "code", "’ + $([int]1) ` é'); throw 'ran' #" },
  }
  local dir = T.tmp .. "/constrained"
  local hook = dir .. "/shell/powershell/a.ps1"
  local calls = {}
  for i, case in ipairs(cases) do
    local content = bom .. ("function Get-ClutchFixture { 'case %d ' + [int][char]'é' }\r\n"):format(i)
    assert(Fs.write_file(hook, content))
    local opts = T.options(("%s/constrained-%d"):format(T.tmp, i), { root = T.tmp .. "/" .. i .. " " .. case[2] })
    T.load({ { name = "constrained", dir = dir } }, opts, {})
    local digest = assert(Shell.review("constrained").hooks[1].sha256)
    assert(Shell.approve("constrained", "powershell"))
    eq(Fs.read_file(Shell.hooks_dir() .. "/" .. digest .. ".ps1"), content, case[1])
    local line = Shell.snippet("powershell")
    eq(line:find("[^ -~]"), nil, case[1] .. ": profile line is ASCII")
    assert(Fs.write_file(("%s/constrained-%d.ps1"):format(T.tmp, i), line .. "\n"))
    calls[#calls + 1] = (". ($PSScriptRoot + '/constrained-%d.ps1')\nGet-ClutchFixture\n"):format(i)
      .. "Remove-Item Function:Get-ClutchFixture"
  end
  -- The call to a type outside the mode's list shows that the mode is on.
  local path = T.tmp .. "/constrained.ps1"
  local script = "param([string]$Mode)\n$ErrorActionPreference = 'Stop'\n"
    .. "$ExecutionContext.SessionState.LanguageMode = $Mode\n"
    .. "try { [Math]::Abs(-1) } catch { $_.FullyQualifiedErrorId }\n"
    .. table.concat(calls, "\n")
    .. "\n[string]$ExecutionContext.SessionState.LanguageMode\n"
  assert(Fs.write_file(path, script))
  for _, bin in ipairs(bins) do
    for mode, control in pairs({
      FullLanguage = "1",
      ConstrainedLanguage = "MethodInvocationNotSupportedInConstrainedLanguage",
    }) do
      local want = { control }
      for i = 1, #cases do
        want[#want + 1] = ("case %d 233"):format(i)
      end
      want[#want + 1] = mode
      local argv = { bin, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", path, mode }
      local res = assert(Process.exec(argv, { timeout = 20 }))
      local got = Util.trim(res.stdout):gsub("\r", "")
      eq(got, table.concat(want, "\n"), bin .. " " .. mode .. ": " .. res.stderr)
      eq(res.ok, true, bin .. " " .. mode .. ": " .. res.stderr)
    end
  end
end)

T.test("PowerShell metadata uses safe relative paths and shares discovery with conventional hooks", function()
  local dir = T.tmp .. "/declared"
  local opts = T.options(T.tmp .. "/second")
  local function discover(rel)
    assert(Fs.write_file(dir .. "/clutch.lua", ("return {shell={powershell=%q}}"):format(rel)))
    T.load({ { name = "declared", dir = dir } }, opts, {})
    return Shell.review("declared").hooks
  end
  assert(Fs.write_file(dir .. "/extra.ps1", "function Get-ClutchFixture { 'metadata' }"))
  assert(Fs.write_file(T.tmp .. "/escape.ps1", "throw 'outside'"))
  eq(#discover("../escape.ps1"), 0)
  eq(discover("extra.ps1")[1].rel, "extra.ps1")
  assert(Shell.approve("declared"))
  if not opts.root:find("[^ -~]") then
    eq(Shell.snippet("powershell"), ". '" .. opts.root:gsub("'", "''") .. "/shell/init.ps1'")
  end
  profile("metadata")
  local path = "shell/powershell/test.ps1"
  assert(Fs.write_file(dir .. "/" .. path, "# test"))
  eq(#discover(path), 1, "a hook named both ways runs once")
  eq(#discover("extra.ps1"), 2)
end)

T.test("PowerShell refuses code-page-dependent hooks before and after review", function()
  local dir = T.tmp .. "/encoding"
  local path = dir .. "/shell/powershell/init.ps1"
  -- On Windows-1252 the second byte of Ò closes the quoted string in Windows PowerShell.
  local text = "Write-Output 'Looks like one string Ò; Write-Output INJECTED-BY-CODEPAGE #'\r\n"
  assert(Fs.write_file(path, text))
  T.load({ { name = "encoding", dir = dir } }, T.options(T.tmp .. "/encoding-test"), {})
  local function refused(sh)
    local ok, err = Shell.approve("encoding", sh)
    eq(ok, false, "unmarked non-ASCII must never be approved")
    assert(err and err:find("UTF-8 BOM", 1, true), err)
    eq(Shell.load_trust().encoding, nil)
  end
  refused("powershell")
  local h = Shell.review("encoding").hooks[1]
  assert(h.error:find("UTF-8 BOM", 1, true))
  eq(h.sha256, Shell.sha256(path))
  refused(nil)
  -- Even an old pin for these exact bytes cannot publish the hook.
  assert(Shell.save_trust({ encoding = { powershell = { ["shell/powershell/init.ps1"] = h.sha256 } } }))
  local st = Shell.sync_loaders()
  assert(not st.error, st.error)
  eq(st.plugins[1].shells.powershell[1].state, "changed")
  eq(assert(Fs.read_file(Shell.loader_path("powershell"))):find("/hooks/", 1, true), nil)
  assert(Fs.write_file(path, bom .. text))
  h = Shell.review("encoding").hooks[1]
  eq(h.error, nil)
  eq(h.hidden, 0)
  eq(h.format, "UTF-8 BOM, CRLF line endings")
  eq(h.lines[1], text:sub(1, -3))
  assert(Shell.approve("encoding"))
  eq(Fs.read_file(Shell.hooks_dir() .. "/" .. h.sha256 .. ".ps1"), bom .. text)
  assert(Fs.write_file(path, bom .. "# first\r\n# second" .. bom .. "\rthird\r"))
  h = Shell.review("encoding").hooks[1]
  eq(h.hidden, 3)
  eq(h.lines[2], "# second\\u{feff}\\x0dthird\\x0d")
  assert(Fs.write_file(path, bom .. "# invalid \255"))
  h = Shell.review("encoding").hooks[1]
  assert(h.error:find("invalid UTF-8", 1, true))
  local ok, err = Shell.approve("encoding")
  eq(ok, false)
  assert(err and err:find("invalid UTF-8", 1, true))
end)

T.finish()
