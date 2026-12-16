-- Host tools for fixtures. Git for Windows supplies its own shell and utilities.
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")

local M = {}

function M.tool(name)
  if not Platform.windows then
    return Process.which(name)
  end
  local _, bin = require("clutch.manage.git").shell()
  local path = Util.join(assert(bin), name .. ".exe")
  if Platform.kind(path) == "file" then
    return path
  end
end

function M.root(dir)
  if Platform.is_abs(dir) then
    return dir
  end
  local res
  if Platform.windows then
    res = assert(Win.exec("cd"))
  else
    res = assert(Process.exec({ "pwd" }, { timeout = 5 }))
  end
  assert(res.ok, res.stderr)
  local relative = dir == "." and "" or dir:gsub("^%./", "")
  return Util.norm(Util.join(Util.trim(res.stdout), relative))
end

-- An NTFS junction works even without permission to create symbolic links.
function M.dir_link(target, path)
  local res
  if Platform.windows then
    res = assert(Win.exec("mklink /j !B! !A! >nul", { A = target, B = path }))
  else
    res = assert(Process.exec({ "ln", "-s", target, path }, { timeout = 5 }))
  end
  assert(res.ok, res.stderr)
end

-- Inspect the arguments handed to a fake Process.start. On Windows each argument
-- lives in its own quoted environment variable, referenced by the cmd line, or follows the
-- native helper's `run --` as it is.
function M.launch(argv, opts)
  if not Platform.windows then
    return argv
  end
  if argv[2] == "run" and argv[3] == "--" then
    return { Util.unpack(argv, 4) }
  end
  local args = {}
  for key in table.concat(argv, " "):gmatch("!(CLUTCH_C%d+)!") do
    local quoted = assert(opts.env[key])
    args[#args + 1] = assert(quoted:match('^"(.*)"$'))
  end
  assert(#args > 0)
  return args
end

-- Exercise real Unix modes on POSIX. Windows ignores those bits, so inject
-- the corresponding read or listing failure without changing the user's ACLs.
function M.restrict(path, mode, restore)
  if not Platform.windows then
    assert(Process.exec({ "/bin/chmod", mode, path }).ok)
    return function()
      assert(Process.exec({ "/bin/chmod", restore, path }).ok)
    end
  end
  -- Unix directory read permission controls enumeration. Denying the
  -- directory handle itself would also break the Windows existence check.
  if mode == "300" then
    local list = Win.list
    Win.list = function(dir)
      if dir == path then
        return nil, "permission denied"
      end
      return list(dir)
    end
    return function()
      Win.list = list
    end
  end
  local open = io.open
  ---@diagnostic disable-next-line: duplicate-set-field -- test a denied open
  io.open = function(file, ...) -- luacheck: ignore 122 (inject a denied fixture read)
    if (mode == "000" and file == path) or (mode == "a-x" and file:sub(1, #path + 1) == path .. "/") then
      return nil, file .. ": permission denied", 13
    end
    return open(file, ...)
  end
  return function()
    io.open = open -- luacheck: ignore 122 (restore the real open)
  end
end

return M
