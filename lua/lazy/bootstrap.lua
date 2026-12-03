-- Standalone bootstrapper for lazy.rex when hosted in its own git repository.
--
-- Example usage in ~/.config/rex/init.lua (once extracted to its own repo):
--
--   local data = os.getenv("XDG_DATA_HOME")
--   if not data or data == "" then data = os.getenv("HOME") .. "/.local/share" end
--   local lazypath = data .. "/rex/lazy/lazy.rex"
--   local f = io.open(lazypath .. "/lua/lazy/init.lua", "r")
--   if f then
--     f:close()
--   else
--     local res, err = rex.exec({
--       "git", "clone", "--filter=blob:none",
--       "https://github.com/kevinswiber/lazy.rex.git", lazypath,
--     }, { timeout = 120 })
--     if not res or not res.ok then
--       error("Failed to clone lazy.rex: " .. tostring(err or (res and res.stderr)), 0)
--     end
--   end
--   package.path = lazypath .. "/lua/?.lua;" .. lazypath .. "/lua/?/init.lua;" .. package.path
--   require("lazy").setup({ { import = "plugins" } })

local M = {}

---@param opts? {repo?: string, branch?: string, path?: string}
---@return string lazypath
function M.setup(opts)
  opts = opts or {}
  local home = assert(os.getenv("HOME"), "HOME is not set")
  local data = os.getenv("XDG_DATA_HOME")
  if not data or data == "" then
    data = home .. "/.local/share"
  end

  local lazypath = os.getenv("REX_LAZY_PATH") or opts.path or (data .. "/rex/lazy/lazy.rex")
  local probe = io.open(lazypath .. "/lua/lazy/init.lua", "r")
  if probe then
    probe:close()
  else
    local repo = opts.repo or "https://github.com/kevinswiber/lazy.rex.git"
    local argv = { "git", "clone", "--filter=blob:none" }
    if opts.branch then
      argv[#argv + 1] = "--branch"
      argv[#argv + 1] = opts.branch
    end
    argv[#argv + 1] = repo
    argv[#argv + 1] = lazypath

    local res, err = rex.exec(argv, { timeout = 120, env = { GIT_TERMINAL_PROMPT = "0" } })
    if not res or not res.ok then
      error("Failed to clone lazy.rex: " .. tostring(err or (res and res.stderr) or "unknown error"), 0)
    end
  end

  local prefix = lazypath .. "/lua/?.lua;" .. lazypath .. "/lua/?/init.lua;"
  if not package.path:find(prefix, 1, true) then
    package.path = prefix .. package.path
  end
  return lazypath
end

return M
