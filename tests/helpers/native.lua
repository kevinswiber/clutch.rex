-- The suite can run with a real native helper (REX_CLUTCH_NATIVE), so that every test also checks
-- that nothing changes with it. A few tests are about the commands the library starts without
-- one: they stand in for `mkdir`, `ps` or `cmd`, and have to turn the helper off.
local Native = require("clutch.core.native")

local M = {}

local getenv = os.getenv

--- Turn the helper named in the environment off for the rest of the file.
function M.off()
  rawset(os, "getenv", function(name)
    if name == "REX_CLUTCH_NATIVE" then
      return nil
    end
    return getenv(name)
  end)
  Native.setup()
end

--- Run `fn` without the helper, and give the two values it returns.
---@param fn fun(): any, any
---@return any
---@return any
function M.without(fn)
  local saved = os.getenv
  M.off()
  local ok, res, err = pcall(fn)
  rawset(os, "getenv", saved)
  Native.setup()
  if not ok then
    error(res, 0)
  end
  return res, err
end

return M
