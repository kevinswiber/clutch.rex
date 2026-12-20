local Native = require("clutch.core.native")
local Platform = require("clutch.core.platform")
local Util = require("clutch.core.util")

---@class ClutchCoreConfig
local M = {}

M.version = "0.1.0"

-- Resolve clutch.rex's own installation root (4 levels up from lua/clutch/core/config.lua).
do
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  M.me = Util.dirname(Util.dirname(Util.dirname(Util.dirname(src))))
end

--- Where clutch.rex updates itself from, unless the spec names another URL for "clutch.rex".
M.me_url = "https://github.com/kevinswiber/clutch.rex.git"

--- A Windows folder variable's value, or nil when it isn't set.
---@param name string
---@return string?
local function folder(name)
  local value = os.getenv(name)
  return value and value ~= "" and Util.norm(value) or nil
end

--- Rex's directories: the XDG ones, or on Windows the folders Rex itself uses there, with its
--- config in `%AppData%\rex` and everything else under `%LocalAppData%\rex`. An XDG variable
--- that is set wins on Windows too, and so does `REX_CONFIG` for the config directory.
---@return {config: string, data: string, state: string}
function M.stdpaths()
  local rex_config = os.getenv("REX_CONFIG")
  local roaming = Platform.windows and folder("APPDATA") or nil
  local localdata = Platform.windows and folder("LOCALAPPDATA") or nil
  local function unset(name)
    local value = os.getenv(name)
    return value == nil or value == ""
  end
  local config_dir
  if rex_config and rex_config ~= "" then
    config_dir = Util.dirname(Util.norm(rex_config))
  elseif roaming and unset("XDG_CONFIG_HOME") then
    config_dir = Util.join(roaming, "rex")
  else
    config_dir = Util.join(Util.xdg("XDG_CONFIG_HOME", "/.config"), "rex")
  end
  local data_dir = Util.join(Util.xdg("XDG_DATA_HOME", "/.local/share"), "rex")
  local state_dir = Util.join(Util.xdg("XDG_STATE_HOME", "/.local/state"), "rex")
  if localdata and unset("XDG_DATA_HOME") then
    data_dir = Util.join(localdata, "rex")
  end
  if localdata and unset("XDG_STATE_HOME") then
    state_dir = Util.join(localdata, "rex", "state")
  end
  return {
    config = config_dir,
    data = data_dir,
    state = state_dir,
  }
end

---@return table
function M.build_defaults()
  local paths = M.stdpaths()
  return {
    -- Directory where git-managed plugins are installed.
    root = Util.join(paths.data, "clutch"),
    -- Config directory (used for resolving { import = "..." } and lockfile).
    config_dir = paths.config,
    -- State directory (used for metadata/caches).
    state_dir = Util.join(paths.state, "clutch"),
    -- Lockfile tracking exact installed commits.
    lockfile = Util.join(paths.config, "clutch-lock.json"),
    -- Default plugin behavior.
    defaults = {
      lazy = false,
      version = nil, -- nil = track default branch; "*" = latest semver tag
      cond = nil,
    },
    -- Inline spec (alternative to passing spec as first argument to setup()).
    spec = nil,
    -- Max concurrent git/build subprocesses via rex.exec.start.
    concurrency = 8,
    -- Git clone/fetch/checkout settings.
    git = {
      url_format = "https://github.com/%s.git",
      filter = true, -- use --filter=blob:none partial clones
      timeout = 120,
      log = { "-8" },
      submodules = true,
    },
    -- Local plugin development settings.
    dev = {
      path = "~/projects",
      patterns = {},
      fallback = false,
    },
    -- Startup install behavior. Off by default: Rex stops a config load after 5 seconds, and
    -- a load that installs plugins easily takes longer, which fails the whole config.
    -- Install with `Plugins: Sync` / `rex do clutch_sync` instead.
    install = {
      missing = false,
    },
    -- The native helper (docs/native-helper.md): false for Lua only, true for the one
    -- installed beside the plugin root, or the absolute path of one.
    native = false,
    -- Lua metadata remains the default. Both JSON modes prefer clutch.json.
    pkg = {
      enabled = true,
      format = "lua", -- "lua", "prefer_json" or "json"
      files = { "clutch.lua", "rex-plugin.lua" },
    },
    -- Supply-chain and integrity settings.
    security = {
      -- Metadata may request only dependencies already declared in the user's own spec.
      explicit_dependencies = false,
      -- Require a separate local decision for each Git revision and build.
      require_revision_approval = false,
      -- Reject unencrypted http:// and git:// URLs by default.
      allow_insecure_urls = false,
      -- Verify managed plugins against the pinned commit before metadata and code run.
      strict_lockfile = false,
      -- Verify git commit/tag signatures on install/update/verify (can also be set per plugin).
      verify_signature = false,
      -- Honor exact locked commits from clutch-lock.json during install().
      lockfile_install = true,
    },
    -- Register built-in `clutch*` Rex actions in the Command Palette / CLI.
    actions = {
      enabled = true,
      category = "Plugins",
      -- Optional shortcut for the main Plugins picker, e.g. "cmd+shift+p" or false.
      key = false,
    },
    -- How the Plugins actions show their work.
    ui = {
      -- From a remote pane, ask which installation to manage or use the current session's host.
      host = "ask",
      -- Reports and background runs use floating panes. Set pane = false for pickers only.
      pane = {
        -- When the desktop is chosen from a remote pane, use its Clutch session or a picker.
        cross_host = "session",
        -- x, y, width, height as fractions of the window.
        bounds = { 0.15, 0.15, 0.7, 0.7 },
      },
    },
    debug = false,
  }
end

M.defaults = M.build_defaults()

---@type table
M.options = Util.deepcopy(M.defaults)

---@type table<string, table>
M.plugins = {}

---@type table<string, table>
M.disabled = {}

---@type table[]
M.to_clean = {}

---@type table?
M.spec = nil

--- clutch.rex's own entry (see `Spec:me_plugin()`); never part of `M.plugins`.
---@type table?
M.me_plugin = nil

--- The config file that called setup() (Rex's init.lua), when it could be found.
---@type string?
M.config_file = nil

---@class ClutchStartupStats
---@field start_ms number
---@field setup_ms number
---@field plugins table<string, number>
---@field checking_ms? number Elapsed checkout checks while setup is running.
---@field checkout_checks_ms? number Published only when setup finishes.
M.stats = {
  start_ms = 0,
  setup_ms = 0,
  plugins = {},
}

--- Count a batch once, from the first check to the last answer. Add to the total
--- saved on entry so an outer check includes any nested one (Strict.metadata calls
--- Strict.check). Pass every result through, including nils before the error or commit.
local function time_checks(plugin, fn, ...)
  local stats = M.stats
  local before = stats.checking_ms
  if before == nil then
    return fn(...)
  end
  local start = Util.now_ms()
  local function finish(...)
    -- The metadata read itself finds out whether a directory is a local symlink.
    if not plugin or (plugin.dir and not plugin.virtual and not plugin._.is_local) then
      stats.checking_ms = before + math.max(0, Util.now_ms() - start)
    end
    return ...
  end
  return finish(fn(...))
end

--- Time just the check, before the caller runs metadata, module or plugin code.
function M.time_checkout(fn, plugin, ...)
  return time_checks(plugin, fn, plugin, ...)
end

--- A batch contains only managed checkouts. An empty one has no checks to time.
function M.time_batch(fn, plugins, ...)
  if #plugins == 0 then
    return fn(plugins, ...)
  end
  return time_checks(nil, fn, plugins, ...)
end

function M.reset()
  M.defaults = M.build_defaults()
  M.options = Util.deepcopy(M.defaults)
  M.plugins = {}
  M.disabled = {}
  M.to_clean = {}
  M.spec = nil
  M.me_plugin = nil
  M.stats = {
    start_ms = 0,
    setup_ms = 0,
    plugins = {},
  }
end

--- The host picker describes the same destination the viewer will use.
function M.use_desktop_session()
  local pane = M.options.ui and M.options.ui.pane
  return type(pane) == "table" and pane.cross_host == "session"
end

---@param opts? table
function M.setup(opts)
  M.defaults = M.build_defaults()
  M.options = Util.tbl_deep_extend("force", M.defaults, opts or {})

  local format = M.options.pkg.format
  if M.options.pkg.enabled and format ~= "lua" and format ~= "prefer_json" and format ~= "json" then
    error("pkg.format must be 'lua', 'prefer_json' or 'json'", 2)
  end

  if type(M.options.security) ~= "table" then
    Util.log("warn", "security must be a table. Using the default security settings.")
    M.options.security = M.defaults.security
  end
  if type(M.options.security.explicit_dependencies) ~= "boolean" then
    Util.log("warn", "security.explicit_dependencies must be a boolean. Requiring explicit user dependencies.")
    M.options.security.explicit_dependencies = true
  end

  if type(M.options.security.require_revision_approval) ~= "boolean" then
    Util.log("warn", "security.require_revision_approval must be a boolean. Requiring revision approval.")
    M.options.security.require_revision_approval = true
  end

  local ui = M.options.ui
  if type(ui) == "table" then
    if ui.host ~= "ask" and ui.host ~= "current" then
      Util.log("warn", 'ui.host must be "ask" or "current". Asking which host to manage.')
      ui.host = "ask"
    end
    local pane = ui.pane
    if type(pane) == "table" and pane.cross_host ~= "session" and pane.cross_host ~= "picker" then
      Util.log("warn", 'ui.pane.cross_host must be "session" or "picker". Using the picker.')
      pane.cross_host = "picker"
    end
  end

  if type(M.options.spec) == "string" then
    M.options.spec = { import = M.options.spec }
  end

  M.options.root = Util.norm(M.options.root)
  M.options.config_dir = Util.norm(M.options.config_dir)
  M.options.state_dir = Util.norm(M.options.state_dir)
  M.options.lockfile = Util.norm(M.options.lockfile)
  if type(M.options.dev.path) == "string" then
    M.options.dev.path = Util.norm(M.options.dev.path)
  end
  -- Here, not in a plugin's setup like the job launcher: what costs most processes, the scan
  -- of the plugin root, comes before any plugin loads, and a background run loads none.
  Native.setup(M.options.native, M.options.root)
end

return M
