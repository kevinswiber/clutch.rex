-- Minimal flat-layout Rex plugin (no `lua/` directory needed).
--
-- Usage in ~/.config/rex/plugins/hello.lua:
--   return {
--     {
--       dir = "~/projects/clutch.rex/examples/minimal-plugin",
--       name = "hello",
--       opts = { greeting = "Hello" },
--     },
--   }

local M = {}

local defaults = {
  greeting = "Hello from Rex",
  key = false, -- e.g. "cmd+shift+h"
}

M.options = { greeting = defaults.greeting, key = defaults.key }

function M.say_hello(ctx, args)
  local target = (args and args.name and args.name ~= "") and args.name or "world"
  local message = M.options.greeting .. ", " .. target .. "!"
  if ctx and (ctx.origin == "palette" or ctx.origin == "key") and type(rex.ui) == "table" then
    rex.ui.pick({
      title = "Hello",
      items = { { id = "ok", title = message } },
    })
  end
  return { message = message }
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
    name = "hello",
    title = "Say Hello",
    description = "Example action from the minimal-plugin example.",
    category = "Examples",
    args = { name = "string?" },
    run = M.say_hello,
  })

  if M.options.key then
    rex.bind(M.options.key, "hello")
  end
end

return M
