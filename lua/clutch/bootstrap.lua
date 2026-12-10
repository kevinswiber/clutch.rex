-- Standalone bootstrapper for clutch.rex, the module form of the README's bootstrap snippet.
--
-- If clutch.rex is missing, it starts a background clone that reloads the Rex config when it is
-- done, and returns nil: Rex stops a config load after 5 seconds, so the load must not wait for
-- git. Otherwise it puts clutch.rex on package.path and returns its path.
--
--   local clutchpath = require("clutch.bootstrap").setup()
--   if clutchpath then
--     require("clutch").setup({ { import = "plugins" } })
--   end

local M = {}

---@param opts? {repo?: string, branch?: string, path?: string}
---@return string? clutchpath nil while the first-start clone runs
function M.setup(opts)
  opts = opts or {}
  local home = assert(os.getenv("HOME"), "HOME is not set")
  local data = os.getenv("XDG_DATA_HOME")
  if not data or data == "" then
    data = home .. "/.local/share"
  end

  local clutchpath = os.getenv("REX_CLUTCH_PATH") or opts.path or (data .. "/rex/clutch/clutch.rex")
  local probe = io.open(clutchpath .. "/lua/clutch/init.lua", "r")
  if not probe then
    local repo = opts.repo or "https://github.com/kevinswiber/clutch.rex.git"
    local argv = {
      "/bin/sh",
      "-c",
      'exec >/dev/null 2>&1; url=$1; dir=$2; shift 2; git clone --filter=blob:none "$@" "$url" "$dir" && exec /bin/sh "$dir/bin/reload"',
      "sh",
      repo,
      clutchpath,
    }
    if opts.branch then
      argv[#argv + 1] = "--branch"
      argv[#argv + 1] = opts.branch
    end
    local h, err = rex.exec.start(argv, { detach = true, env = { GIT_TERMINAL_PROMPT = "0" } })
    if not h then
      error("Failed to start cloning clutch.rex: " .. tostring(err), 0)
    end
    return nil
  end
  probe:close()

  local prefix = clutchpath .. "/lua/?.lua;" .. clutchpath .. "/lua/?/init.lua;"
  if not package.path:find(prefix, 1, true) then
    package.path = prefix .. package.path
  end
  return clutchpath
end

return M
