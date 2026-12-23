-- One of the scripts that race in tests/fs_mkdir_spec.lua:
--
--   rex do tests/helpers/mkdir_race.lua dir=DIR id=N of=SCRIPTS rounds=COUNT [older=1]
--
-- It creates DIR/d1 to DIR/dCOUNT with `Fs.mkdir`, as the other scripts do. Before each one it waits
-- until all of them have come that far, or the first to start would win every one. It prints a line
-- for each one that it was told is its own, then how many processes it started. With `older` Rex
-- ignores the option that makes its `mkdir` exclusive, as before 1.1.0-preview.3.

local root_dir = assert(debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/helpers/[^/]+$"))
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
require("helpers.native").off()

local args = assert(rex.args)
local dir = tostring(args.dir)

if args.older ~= nil then
  local mkdir, stat = rex.fs.mkdir, rex.fs.stat
  Fs._rex_fs = {
    exists = rex.fs.exists,
    stat = stat,
    mkdir = function(path)
      return mkdir(path)
    end,
  }
end

local processes, counter = 0, {}
function counter.exec(argv, opts)
  processes = processes + 1
  Process._backend = nil
  local res, err = Process.exec(argv, opts)
  Process._backend = counter
  return res, err
end
Process._backend = counter

local id, scripts = assert(tonumber(args.id)), assert(tonumber(args.of))

--- Wait until every script has come to directory `i`, or for a minute.
---@param i integer
local function meet(i)
  local ready = ("%s/ready-%d-"):format(dir, i)
  assert(io.open(ready .. id, "wb")):close()
  local deadline = os.time() + 60
  for other = 1, scripts do
    while not Fs.fast_file_exists(ready .. other) do
      assert(os.time() < deadline, "the other scripts didn't come")
    end
  end
end

for i = 1, assert(tonumber(args.rounds)) do
  meet(i)
  if Fs.mkdir(dir .. "/d" .. i) then
    print("won " .. i)
  end
end
print("processes " .. processes)
