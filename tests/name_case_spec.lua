-- A plugin's name is one name in any letter case, on every system: two plugins can't differ
-- only in case, clutch.rex's own names are reserved in any case, and a checkout spelled
-- otherwise than its plugin's name is that plugin's wherever the filesystem ignores case (macOS
-- and Windows by default), so Clean never takes it.
--
--   tests/run.sh rex tests/name_case_spec.lua
--   luajit tests/name_case_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("name_case")

io.stderr:write("Running clutch.rex plugin name case tests in " .. _VERSION .. "...\n")

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

--- Whether the filesystem the tests' directory is on ignores case in names.
---@return boolean
local function ignores_case()
  assert(Fs.write_file(Util.join(T.tmp, "Case Probe.txt"), "probe"))
  return read(Util.join(T.tmp, "case probe.TXT")) == "probe"
end

---@param base string
---@param spec table
local function setup(base, spec)
  clutch.setup(spec, {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
end

--- The names Clean would remove, in order.
---@return string
local function to_clean()
  local names = {}
  for _, entry in ipairs(Config.to_clean) do
    T.assert_eq(entry.dir, Util.join(Config.options.root, entry.name), "as the directory is spelled on disk")
    names[#names + 1] = entry.name
  end
  return table.concat(names, " ")
end

---@param spec table
---@return string
local function errors(spec)
  local said = {}
  for _, n in ipairs(spec.notifs) do
    said[#said + 1] = n.msg
  end
  return table.concat(said, " | ")
end

---@param spec table
---@return string
local function names(spec)
  local list = {}
  for name in pairs(spec.plugins) do
    list[#list + 1] = name
  end
  table.sort(list)
  return table.concat(list, " ")
end

T.test("Clean leaves a checkout whose spelling differs from its plugin's name only in case", function()
  local base = Util.join(T.tmp, "real")
  local root = Util.join(base, "data")
  -- Installed as `Example.rex`; the spec now spells it `example.rex`.
  Fs.write_file(Util.join(root, "Example.rex", "local-work.txt"), "not pushed")
  Fs.write_file(Util.join(root, "Stray.rex", "old.txt"), "old")
  Fs.write_file(Util.join(root, "SHELL", "loader.zsh"), "loader")
  setup(base, { { "owner/example.rex" } })
  local plugin = Config.plugins["example.rex"]

  if ignores_case() then
    io.stderr:write("        (this filesystem ignores case)\n")
    T.assert_eq(plugin._.installed, true, "the directory its own name opens is its checkout")
    T.assert_eq(to_clean(), "Stray.rex")
    local dry = clutch.clean({ dry_run = true })
    T.assert_eq(table.concat(dry.removed, " "), "Stray.rex")
    local cleaned = clutch.clean()
    T.assert_eq(table.concat(cleaned.removed, " "), "Stray.rex")
    T.assert_eq(#cleaned.failed, 0)
    T.assert_eq(read(Util.join(root, "Example.rex", "local-work.txt")), "not pushed", "the checkout is whole")
    T.assert_eq(read(Util.join(plugin.dir, "local-work.txt")), "not pushed", "and is where the plugin looks")
  else
    io.stderr:write("        (this filesystem tells names apart by case)\n")
    T.assert_eq(plugin._.installed, false, "another directory here: nothing is at the plugin's own")
    T.assert_eq(to_clean(), "Stray.rex", "kept all the same: an open that failed doesn't say whose it is")
    local cleaned = clutch.clean()
    T.assert_eq(table.concat(cleaned.removed, " "), "Stray.rex")
    T.assert_eq(read(Util.join(root, "Example.rex", "local-work.txt")), "not pushed")
    -- Installed under its own spelling: the filesystem holds both, so the other one is a stray.
    Fs.write_file(Util.join(root, "example.rex", "init.lua"), "return {}\n")
    setup(base, { { "owner/example.rex" } })
    T.assert_eq(Config.plugins["example.rex"]._.installed, true)
    T.assert_eq(to_clean(), "Example.rex")
  end
  T.assert_eq(Fs.exists(Util.join(root, "Stray.rex")), false)
  T.assert_eq(read(Util.join(root, "SHELL", "loader.zsh")), "loader", "the loader directory's name, in any case")
end)

T.test("which directory is a plugin's is asked of the filesystem, not of the operating system", function()
  local base = Util.join(T.tmp, "asked")
  local root = Util.join(base, "data")
  local saved = { list_dir = Fs.list_dir, kind = Platform.kind, is_symlink = Fs.is_symlink, windows = Platform.windows }
  --- Load a spec on a system that `windows` says is or isn't Windows, whose filesystem ignores
  --- case ("ignores"), tells names apart ("tells apart"; "both" once the plugin is also there
  --- under its own spelling), or ignores case and fails every open ("unreadable").
  ---@param windows boolean
  ---@param fs "ignores"|"tells apart"|"both"|"unreadable"
  ---@return string[] opened
  local function load(windows, fs)
    Platform.windows = windows
    Fs.list_dir = function(dir)
      T.assert_eq(dir, root)
      local entries = {}
      local function add(name, kind, broken)
        entries[#entries + 1] = { name = name, path = Util.join(root, name), type = kind, broken = broken }
      end
      for _, name in ipairs({ "Example.rex", "Stray.rex", "Clutch.REX", "SHELL", ".staging-1", "exact.rex" }) do
        add(name, "directory")
      end
      add("Dangling.rex", "link", true)
      if fs == "tells apart" or fs == "both" then
        -- Only a filesystem that tells names apart can hold both.
        add("Exact.rex", "directory")
      end
      if fs == "both" then
        add("example.rex", "directory")
      end
      return entries
    end
    -- What is asked about a name in the root itself (on Windows the library opens files
    -- elsewhere too, to find a plugin's own files).
    local opened = {}
    local function asked_about(path)
      if Util.dirname(path) == root then
        opened[#opened + 1] = path
      end
    end
    ---@diagnostic disable-next-line: duplicate-set-field -- stands in for the filesystem; put back below
    Platform.kind = function(path)
      asked_about(path)
      return fs == "ignores" and path == Util.join(root, "example.rex") and "directory" or nil
    end
    Fs.is_symlink = function(path)
      asked_about(path)
      return fs == "ignores" and path == Util.join(root, "dangling.rex")
    end
    setup(base, { { "owner/example.rex" }, { "owner/exact.rex" }, { "owner/dangling.rex" }, { "owner/absent.rex" } })
    return opened
  end
  local ok, err = pcall(function()
    for _, windows in ipairs({ false, true }) do
      local os_name = windows and "Windows" or "not Windows"
      local opened = load(windows, "ignores")
      T.assert_eq(Config.plugins["example.rex"]._.installed, true, os_name)
      T.assert_eq(Config.plugins["exact.rex"]._.installed, true, os_name)
      T.assert_eq(Config.plugins["absent.rex"]._.installed, false, os_name)
      local dangling = Config.plugins["dangling.rex"]
      T.assert_eq(dangling._.installed, false, os_name)
      T.assert_eq(dangling._.is_symlink, true, os_name .. ": the user's link, whatever it points to")
      T.assert_true(dangling._.broken, os_name)
      T.assert_eq(to_clean(), "Stray.rex", os_name .. ": never a plugin's own, the loaders', or clutch.rex's")
      -- The link to nothing is tried by opening, then looked for as a link.
      table.sort(opened)
      local asked = { Util.join(root, "dangling.rex"), Util.join(root, "dangling.rex"), Util.join(root, "example.rex") }
      T.assert_eq(
        table.concat(opened, " "),
        table.concat(asked, " "),
        os_name .. ": asked only for the plugins no directory is spelled like"
      )

      -- An open that failed says nothing about whose directory it is: the plugin isn't
      -- installed as far as anyone can tell, and its directory is not Clean's.
      for _, fs in ipairs({ "unreadable", "tells apart" }) do
        local which = os_name .. ", " .. fs
        load(windows, fs)
        T.assert_eq(Config.plugins["example.rex"]._.installed, false, which)
        T.assert_eq(Config.plugins["exact.rex"]._.installed, true, which)
        T.assert_eq(Config.plugins["dangling.rex"]._.is_symlink, false, which)
        T.assert_eq(
          to_clean(),
          fs == "unreadable" and "Stray.rex" or "Exact.rex Stray.rex",
          which .. ": a directory in other case than a plugin's name stays while none is spelled like the name"
        )
      end

      -- Both spellings side by side: only a filesystem that tells them apart holds that, so
      -- the one that isn't the plugin's name is a stray.
      load(windows, "both")
      T.assert_eq(Config.plugins["example.rex"]._.installed, true, os_name)
      T.assert_eq(to_clean(), "Exact.rex Example.rex Stray.rex", os_name)
    end
  end)
  Fs.list_dir, Platform.kind, Fs.is_symlink, Platform.windows =
    saved.list_dir, saved.kind, saved.is_symlink, saved.windows
  T.assert_true(ok, err)
end)

local SHA = { foo = ("a"):rep(40), other = ("b"):rep(40), gone = ("c"):rep(40) }

--- Write a lockfile that pins `Foo`, `foo`, and a plugin no spec has.
---@param base string
local function write_lock(base)
  local entry = '  "%s": { "branch": "main", "commit": "%s" }'
  assert(Fs.write_file(
    Util.join(base, "config", "clutch-lock.json"),
    table.concat({
      "{",
      entry:format("Foo", SHA.foo) .. ",",
      entry:format("foo", SHA.other) .. ",",
      entry:format("gone.rex", SHA.gone),
      "}",
      "",
    }, "\n")
  ))
end

--- What the lockfile pins, by name.
---@param base string
---@return table<string, string>
local function pins(base)
  local decoded = assert(Util.json_decode(assert(read(Util.join(base, "config", "clutch-lock.json")))))
  local commits = {}
  for name, entry in pairs(decoded) do
    commits[name] = entry.commit
  end
  return commits
end

-- Two plugins named `Foo` and `foo` worked on a filesystem that tells names apart until that
-- became an error. The one now ignored is still the user's plugin: nothing of it is removed.
T.test("a plugin ignored for its name keeps its directory and its lockfile entry", function()
  local Lock = require("clutch.manage.lock")
  local base = Util.join(T.tmp, "migrate")
  local root = Util.join(base, "data")
  local saved = { list_dir = Fs.list_dir, kind = Platform.kind }
  Fs.list_dir = function(dir)
    T.assert_eq(dir, root)
    local entries = {}
    for _, name in ipairs({ "Foo", "foo", "FOO", "Stray.rex" }) do
      entries[#entries + 1] = { name = name, path = Util.join(root, name), type = "directory" }
    end
    return entries
  end
  -- Only the plugin root is made up. The lockfile is a real one, in a directory that is looked at.
  ---@diagnostic disable-next-line: duplicate-set-field -- a filesystem that tells names apart; put back below
  Platform.kind = function(path)
    if path:sub(1, #root) == root then
      return nil
    end
    return saved.kind(path)
  end
  local ok, err = pcall(function()
    write_lock(base)
    setup(base, { { "owner/Foo" }, { "other/foo" } })
    T.assert_eq(names(Config.spec), "Foo")
    T.assert_true(errors(Config.spec):find("Ignoring `foo`", 1, true), errors(Config.spec))
    T.assert_true(errors(Config.spec):find("are left as they are", 1, true), errors(Config.spec))
    T.assert_eq(Config.plugins.Foo._.installed, true)
    T.assert_eq(to_clean(), "FOO Stray.rex", "`foo` is the ignored plugin's; `FOO` was never anyone's")
    T.assert_true(Lock.update())
    local kept = pins(base)
    T.assert_eq(kept.Foo, SHA.foo)
    T.assert_eq(kept.foo, SHA.other, "the ignored plugin's pin is still there when its name is fixed")
    T.assert_eq(kept["gone.rex"], nil, "a plugin no spec has loses its entry, as before")

    -- A rename onto another plugin's name is ignored the same way, and what was installed
    -- under that name stays.
    setup(base, { { "owner/Foo" }, { "other/two.rex" }, { "other/two.rex", name = "foo" } })
    T.assert_eq(names(Config.spec), "Foo two.rex")
    T.assert_eq(to_clean(), "FOO Stray.rex")

    -- Taken out of the spec by the user, it is a stray like any other.
    setup(base, { { "owner/Foo" } })
    T.assert_eq(to_clean(), "FOO Stray.rex foo")
  end)
  Fs.list_dir, Platform.kind = saved.list_dir, saved.kind
  T.assert_true(ok, err)

  if ignores_case() then
    return
  end
  -- For real, where the filesystem holds both: Clean removes neither checkout.
  base = Util.join(T.tmp, "migrate-real")
  root = Util.join(base, "data")
  Fs.write_file(Util.join(root, "Foo", "work.txt"), "Foo's")
  Fs.write_file(Util.join(root, "foo", "work.txt"), "foo's, not pushed")
  Fs.write_file(Util.join(root, "Stray.rex", "old.txt"), "old")
  write_lock(base)
  setup(base, { { "owner/Foo" }, { "other/foo" } })
  local cleaned = clutch.clean()
  T.assert_eq(table.concat(cleaned.removed, " "), "Stray.rex")
  T.assert_eq(read(Util.join(root, "Foo", "work.txt")), "Foo's")
  T.assert_eq(read(Util.join(root, "foo", "work.txt")), "foo's, not pushed")
  T.assert_eq(pins(base).foo, SHA.other)
end)

-- The lockfile, like the build records and the shell approvals, is keyed by the name as written.
T.test("a plugin respelled in other case stays on its commit, and its lockfile entry follows it", function()
  local Git = require("clutch.manage.git")
  local Lock = require("clutch.manage.lock")
  local repo = T.make_repo("respell", "respell")
  local base = Util.join(T.tmp, "respell")
  local opts = T.options(base)
  T.load({ { url = repo.url, name = "Respell.rex", opts = {} } }, opts, { "respell" })
  T.assert_eq(#clutch.install().failed, 0)
  local pinned = repo.head()
  T.assert_eq(pins(base)["Respell.rex"], pinned)
  -- The repo moves on, so a fresh clone would be at another commit.
  T.assert_true(repo.commit("lua/respell/more.lua", "return {}\n") ~= pinned)

  T.load({ { url = repo.url, name = "respell.rex", opts = {} } }, opts, { "respell" })
  Lock.reset()
  local plugin = Config.plugins["respell.rex"]
  T.assert_eq(to_clean(), "", "the checkout is not Clean's on any filesystem")
  T.assert_eq(Lock.get(plugin), nil, "no entry under the new spelling yet: strict_lockfile refuses it until there is")
  if not ignores_case() then
    -- Another directory here, so this is a rename like any other: a new clone, at the commit a
    -- plugin with no lockfile entry gets. The old directory is a stray once the new one is there.
    T.assert_eq(plugin._.installed, false)
    T.assert_eq(#clutch.install().failed, 0)
    T.assert_eq(Git.head_commit(plugin.dir), repo.head())
    T.load({ { url = repo.url, name = "respell.rex", opts = {} } }, opts, { "respell" })
    T.assert_eq(to_clean(), "Respell.rex")
    return
  end
  T.assert_eq(plugin._.installed, true)
  T.assert_eq(Git.head_commit(plugin.dir), pinned)

  -- Under strict_lockfile it is refused, not loaded on the strength of the old spelling's entry.
  local strict = T.options(base, { security = { strict_lockfile = true } })
  local respelled = { { url = repo.url, name = "respell.rex", opts = {} } }
  T.load(respelled, strict, { "respell" })
  plugin = Config.plugins["respell.rex"]
  T.assert_eq(plugin._.loaded, nil, "strict_lockfile: not loaded")
  T.assert_true(tostring(plugin._.error):find("no valid locked commit", 1, true), tostring(plugin._.error))
  T.assert_eq(rawget(_G, "__respell"), nil, "and its code didn't run")

  T.assert_eq(#clutch.install().failed, 0)
  T.assert_eq(Git.head_commit(plugin.dir), pinned, "an install has nothing to do, and moves nothing")
  local now = pins(base)
  T.assert_eq(now["respell.rex"], pinned, "the next lockfile write records the checkout under the new spelling")
  T.assert_eq(now["Respell.rex"], nil)

  T.load(respelled, strict, { "respell" })
  plugin = Config.plugins["respell.rex"]
  T.assert_true(plugin._.loaded ~= nil, "loaded once the lockfile has it: " .. tostring(plugin._.error))
  T.assert_eq(rawget(_G, "__respell"), true)
end)

T.test("two plugins can't differ only in letter case, and clutch.rex's names are reserved in any", function()
  local was = Platform.windows
  local ok, err = pcall(function()
    for _, windows in ipairs({ false, true }) do
      Platform.windows = windows
      local os_name = windows and "Windows" or "not Windows"
      for _, name in ipairs({ "SHELL", "Shell", "CLUTCH.REX", "Clutch.rex" }) do
        local valid, why = Spec.validate_name(name)
        T.assert_eq(valid, false, os_name .. ": " .. name)
        T.assert_true(why and why:find("reserved", 1, true), name)
      end
      T.assert_eq((Spec.validate_name("Shellfish")), true)

      local spec = Spec.Spec.new({ { "owner/Example.rex" }, { "other/example.rex" } })
      T.assert_eq(names(spec), "Example.rex", os_name .. ": the second is ignored")
      T.assert_true(
        errors(spec):find("`Example.rex` and `example.rex` differ only in letter case", 1, true),
        errors(spec)
      )

      spec = Spec.Spec.new({ { "owner/One.rex" }, { "other/two.rex", name = "one.rex" } })
      T.assert_eq(names(spec), "One.rex", os_name)
      T.assert_true(errors(spec):find("differ only in letter case", 1, true), errors(spec))

      spec = Spec.Spec.new({ { "owner/One.rex" }, { "other/two.rex" }, { "other/two.rex", name = "ONE.rex" } })
      T.assert_eq(names(spec), "One.rex two.rex", os_name .. ": a rename onto another plugin's name is ignored")
      T.assert_true(errors(spec):find("differ only in letter case", 1, true), errors(spec))

      spec = Spec.Spec.new({ { "owner/One.rex" }, { "owner/One.rex", name = "one.rex" } })
      T.assert_eq(names(spec), "one.rex", os_name .. ": one plugin may be respelled")
      T.assert_eq(errors(spec), "")

      spec = Spec.Spec.new({ { "owner/a.rex" }, { "owner/b.rex" }, { "owner/a.rex", opts = {} } })
      T.assert_eq(names(spec), "a.rex b.rex", os_name .. ": the same name twice is one plugin, as before")
      T.assert_eq(errors(spec), "")
    end
  end)
  Platform.windows = was
  T.assert_true(ok, err)
end)

T.finish()
