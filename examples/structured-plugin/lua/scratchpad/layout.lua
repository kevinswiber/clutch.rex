-- Internal helper module loaded via require("scratchpad.layout").
local M = {}

---@param opts {cwd?: string, command?: string[]}
---@return table
function M.window_spec(opts)
  local block_opts = {}
  if opts.cwd then
    block_opts.cwd = opts.cwd
  end
  if opts.command then
    block_opts.command = opts.command
  end
  return {
    layout = rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      options = next(block_opts) and block_opts or nil,
    }),
  }
end

return M
