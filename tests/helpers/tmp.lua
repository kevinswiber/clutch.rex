-- Where a test file keeps its fixtures.
--
-- Usage (after the test has put `<root>/tests` on package.path):
--
--   local tmp_root = require("helpers.tmp").root("promote")  -- /tmp/clutch_rex_promote_test_...
--
-- The path isn't created. This module needs nothing from lua/clutch, so a test can ask for its
-- path before it loads the library.

local M = {}

--- The directory fixtures go under: `/tmp`, and on Windows `%TEMP%` with forward slashes. Git
--- for Windows reads `/tmp` as `%TEMP%` while Lua reads it as `\tmp` on the current drive, so
--- there a fixture under a literal `/tmp` would be two different directories.
---@return string
function M.base()
  if package.config:sub(1, 1) ~= "\\" then
    return "/tmp"
  end
  local dir = os.getenv("TEMP") or os.getenv("TMP")
  assert(dir and dir ~= "", "helpers.tmp: neither TEMP nor TMP is set")
  return (dir:gsub("\\", "/"):gsub("/+$", ""))
end

--- A new path for one test file's fixtures: `<base>/clutch_rex_<label>_test_<time>_<random>`,
--- or `<base>/clutch_rex_test_<time>_<random>` without a label. It draws from `math.random`, so
--- seed that first if two runs in the same second must not collide.
---@param label? string
---@return string
function M.root(label)
  local name = label and ("clutch_rex_" .. label .. "_test") or "clutch_rex_test"
  return ("%s/%s_%d_%d"):format(M.base(), name, os.time(), math.random(10000, 99999))
end

return M
