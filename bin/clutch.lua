-- Run a clutch.rex operation from a terminal, with no time limit:
--
--   rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=sync
--
-- Commands: sync, install, update, self-update, clean, restore, build, check, status, verify,
-- health.
-- Run it without arguments for the options. The **Plugins:** actions in Rex start this same
-- script in the background for their long operations. See lua/clutch/script.lua.

local src = debug.getinfo(1, "S").source:gsub("^@", "")
-- Windows may name this file with backslashes. Elsewhere a backslash is part of a name.
if package.config:sub(1, 1) == "\\" then
  src = src:gsub("\\", "/")
end
local repo = src:match("^(.*)/bin/[^/]+$") or "."
package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path

local args = (type(rex) == "table" and type(rex.args) == "table") and rex.args or {}
local code = require("clutch.script").main(args)
io.stdout:flush()
if code ~= 0 then
  if type(rex) == "table" and type(rex.stop) == "function" then
    rex.stop(code)
  end
  os.exit(code)
end
