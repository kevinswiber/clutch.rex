-- Example modular spec file for ~/.config/rex/plugins/
-- Demonstrates remote GitHub plugins, lazy-loaded actions/keys, and virtual key modes.
return {
  -- 1. Remote GitHub plugin with options
  {
    "kevinswiber/session-names.rex",
    opts = {
      dir_roots = { "~/projects" },
    },
  },

  -- 2. Lazy-loaded plugin: code is only loaded on first action invocation or keypress
  {
    "owner/my-tool.rex",
    enabled = false, -- flip to true with a real repo
    lazy = true,
    actions = {
      {
        name = "my_tool_open",
        title = "Open My Tool",
        category = "Tools",
        method = "open", -- calls require(main).open(ctx, args)
      },
    },
    keys = {
      { "cmd+shift+t", "my_tool_open" },
    },
  },

  -- 3. Virtual spec for organizing Rex modes, keybindings, and settings
  {
    name = "resize-mode",
    virtual = true,
    modes = {
      resize = { exclusive = true },
    },
    keys = {
      { "resize/left", "pane.resize", args = { direction = "left" } },
      { "resize/right", "pane.resize", args = { direction = "right" } },
      { "resize/up", "pane.resize", args = { direction = "up" } },
      { "resize/down", "pane.resize", args = { direction = "down" } },
    },
  },
}
