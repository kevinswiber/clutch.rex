-- Structured multi-file Rex plugin using the recommended `lua/<module>/` layout.
--
-- Usage in ~/.config/rex/plugins/scratchpad.lua:
--   return {
--     {
--       dir = "~/projects/clutch.rex/examples/structured-plugin",
--       name = "scratchpad.rex",
--       opts = { key = "cmd+shift+s" },
--     },
--   }

local Layout = require("scratchpad.layout")

local M = {}

local defaults = {
  window_label = "Scratchpad",
  cwd = nil,
  command = nil,
  key = false,
}

M.options = {}
for k, v in pairs(defaults) do
  M.options[k] = v
end

function M.open(ctx)
  local spec = Layout.window_spec(M.options)
  spec.session_id = ctx.session_id
  spec.window_label = M.options.window_label
  spec.focus = true
  local win, err = rex.call("session.new_window", spec)
  if not win then
    error(err, 0)
  end
  return { window_id = win.window_id, block_ids = win.block_ids }
end

function M.setup(opts)
  M.options = {}
  for k, v in pairs(defaults) do
    M.options[k] = v
  end
  for k, v in pairs(opts or {}) do
    M.options[k] = v
  end

  rex.action({
    name = "open_scratchpad",
    title = "Open Scratchpad Tab",
    description = "Open a new terminal tab configured by scratchpad.rex.",
    category = "Examples",
    run = M.open,
  })

  if M.options.key then
    rex.bind(M.options.key, "open_scratchpad")
  end
end

return M
