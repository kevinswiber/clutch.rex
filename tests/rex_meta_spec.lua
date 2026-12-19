-- The stub generator (`tools/rex_meta.lua`): which server methods get a `rex.session` or
-- `rex.client` declaration, and how a JSON Schema becomes a lua-language-server type.
--
--   tests/run.sh rex tests/rex_meta_spec.lua
--   luajit tests/rex_meta_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. root_dir .. "/tools/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Meta = require("rex_meta")
local T = require("helpers.build").new("rex_meta")

io.stderr:write("Running clutch.rex stub generator tests in " .. _VERSION .. "...\n")

---@param name string
---@param input? table
---@param output? table
---@return table
local function method(name, input, output)
  return { name = name, description = "Do " .. name .. ".", input_schema = input, output_schema = output }
end

---@param props table
---@param required? string[]
---@return table
local function object(props, required)
  return { type = "object", properties = props, required = required or {}, additionalProperties = false }
end

---@param text string
---@param line string
---@param label? string
local function has(text, line, label)
  T.assert_true(text:find(line, 1, true) ~= nil, (label or "missing") .. ": " .. line .. "\nin:\n" .. text)
end

---@param text string
---@param line string
---@param label? string
local function lacks(text, line, label)
  T.assert_true(text:find(line, 1, true) == nil, (label or "unexpected") .. ": " .. line)
end

T.test("a session method that takes session_id gets a helper; one that doesn't gets none", function()
  local text = Meta.generate({
    methods = {
      method(
        "session.view",
        object({ session_id = { type = "string", description = "The session." } }, { "session_id" })
      ),
      method("session.list", object({ limit = { type = "integer" } })),
      method("session.pairing.open", object({ session_id = { type = "string" } }, { "session_id" })),
      method("server.status"),
    },
  }, { version = "rex 9.9.9" })
  has(text, "---@meta")
  has(text, "(rex 9.9.9)", "the version is named")
  has(text, "---@class RexSession\nlocal RexSession = {}")
  -- The helper fills in session_id, so the argument table and the field are optional.
  has(text, "---@field session_id? string The session. Filled in when left out.")
  has(
    text,
    "---Do session.view.\n---@param args? RexSessionViewArgs\n---@return table? result\n---@return string? error"
  )
  has(text, "function RexSession.view(args) end")
  lacks(text, "function RexSession.list", "session.list acts on no session")
  lacks(text, "function RexSession.pairing", "only `session.<name>` methods")
  lacks(text, "function RexSession.status", "other namespaces")
end)

T.test("every client method gets a helper, with client_id optional", function()
  local text = Meta.generate({
    methods = {
      method(
        "client.perform",
        object({ client_id = { type = "string" }, action = { type = "string" } }, { "client_id", "action" })
      ),
      method("client.list"),
    },
  })
  has(text, "---@class RexClient\nlocal RexClient = {}")
  has(text, "---@field action string")
  has(text, "---@field client_id? string Filled in when left out.")
  -- `action` is still required, so the argument table is too.
  has(text, "---@param args RexClientPerformArgs")
  has(text, "function RexClient.perform(args) end")
  has(
    text,
    "---@param args? table\n---@return table? result\n---@return string? error\nfunction RexClient.list(args) end"
  )
end)

T.test("required inputs come first and stay required when their schema allows null", function()
  local text = Meta.generate({
    methods = {
      method(
        "session.new_split",
        object({
          session_id = { type = "string" },
          zeta = { type = "string", description = "Last\n  by name." },
          direction = { type = "string", enum = { "horizontal", "vertical" } },
          ratio = { type = "number" },
          anchor_id = { type = { "string", "null" } },
          focus = { type = "boolean" },
          count = { type = { "null", "integer" } },
          options = { type = "object" },
          env = { type = "object", additionalProperties = { type = "string" } },
          ["odd-name"] = { type = "string" },
        }, { "session_id", "zeta", "direction", "count" })
      ),
    },
  })
  has(
    text,
    table.concat({
      "---@class RexSessionNewSplitArgs",
      "---@field count integer",
      '---@field direction "horizontal"|"vertical"',
      "---@field session_id? string Filled in when left out.",
      "---@field zeta string Last by name.",
      "---@field anchor_id? string|RexBlockHandle",
      "---@field env? table<string, string>",
      "---@field focus? boolean",
      '---@field ["odd-name"]? string',
      "---@field options? table",
      "---@field ratio? number",
    }, "\n")
  )
  has(text, "---@param args RexSessionNewSplitArgs")
end)

T.test("block handles are accepted for input IDs, while results contain string IDs", function()
  local id = { type = { "string", "null" } }
  local ids = { type = "array", items = { type = "string" } }
  local text = Meta.generate({
    methods = {
      method(
        "session.move_block",
        object({
          session_id = { type = "string" },
          block_id = id,
          anchor_block_id = id,
          window_id = id,
        }, { "session_id", "block_id" }),
        object({ block_id = id }, { "block_id" })
      ),
      method("client.own_blocks", object({ block_ids = ids }), object({ block_ids = ids })),
    },
  })
  has(text, "---@field block_id string|RexBlockHandle\n")
  has(text, "---@field anchor_block_id? string|RexBlockHandle\n")
  has(text, "---@field window_id? string\n")
  has(text, "---@class RexSessionMoveBlockResult\n---@field block_id? string\n")
  has(text, "---@class RexClientOwnBlocksArgs\n---@field block_ids? (string|RexBlockHandle)[]\n")
  has(text, "---@class RexClientOwnBlocksResult\n---@field block_ids? string[]\n")
end)

T.test("arrays, nested objects, anyOf, and references become named classes", function()
  local node = {
    type = { "object", "null" },
    ["$anchor"] = "layout-node",
    description = "A tree.",
    properties = {
      block_id = { type = "string" },
      split = object(
        { before = { ["$ref"] = "#layout-node" }, after = { ["$ref"] = "#layout-node" } },
        { "before", "after" }
      ),
    },
  }
  local text = Meta.generate({
    methods = {
      method(
        "session.view",
        object({
          session_id = { type = "string" },
          bounds = {
            anyOf = {
              { type = "array", items = { type = "number" } },
              object({ x = { type = "number" } }, { "x" }),
            },
          },
        }, { "session_id" }),
        object({
          windows = {
            type = "array",
            items = object({ window_id = { type = "string" }, layout = node }, { "window_id" }),
          },
          split_ids = { type = { "null", "array" }, items = { type = { "string", "null" } } },
          anything = {},
        }, { "windows" })
      ),
    },
  })
  has(text, "---@field bounds? number[]|RexSessionViewArgsBoundsOption2")
  has(text, "---@class RexSessionViewArgsBoundsOption2\n---@field x number")
  has(
    text,
    "---@class RexSessionViewResult\n---@field windows RexSessionViewResultWindowsItem[]\n---@field anything? any"
  )
  has(text, "---@field split_ids? (string?)[]")
  has(text, "---@field layout? RexSessionViewResultWindowsItemLayout A tree.")
  -- A reference names the class of the object that carries the anchor.
  has(
    text,
    "---@class RexSessionViewResultWindowsItemLayoutSplit\n"
      .. "---@field after RexSessionViewResultWindowsItemLayout\n"
      .. "---@field before RexSessionViewResultWindowsItemLayout"
  )
  has(text, "---@return RexSessionViewResult? result")
  -- A class is declared before the classes of its own fields.
  local parent = text:find("---@class RexSessionViewResult\n", 1, true)
  local child = text:find("---@class RexSessionViewResultWindowsItem\n", 1, true)
  T.assert_true(parent and child and parent < child, "parent class first")
end)

T.test("rex.call has a type for every server method", function()
  local text = Meta.generate({
    methods = {
      method(
        "session.view",
        object({ session_id = { type = "string" } }, { "session_id" }),
        object({ name = { type = "string" } }, { "name" })
      ),
      method("session.list", object({ limit = { type = "integer" } })),
      method("client.list"),
      method("server.status", nil, object({ pid = { type = "integer" } }, { "pid" })),
      method("target.resolve", object({ block_id = { type = "string" } }, { "block_id" })),
    },
  })
  has(text, "---@class RexCaller\n---@field call fun(")
  -- The helper fills in session_id; rex.call doesn't.
  has(text, "---@class RexCallSessionViewArgs: RexSessionViewArgs\n---@field session_id string\n")
  has(text, '---@field call fun(method: "session.view", args: RexCallSessionViewArgs): RexSessionViewResult?, string?')
  has(text, "---@class RexSessionListArgs\n---@field limit? integer\n")
  has(text, '---@field call fun(method: "session.list", args?: RexSessionListArgs): table?, string?')
  has(text, '---@field call fun(method: "client.list", args?: table): table?, string?')
  has(text, '---@field call fun(method: "server.status", args?: table): RexServerStatusResult?, string?')
  has(text, "---@class RexTargetResolveArgs\n---@field block_id string|RexBlockHandle\n", "a handle is an ID here too")
  local _, views = text:gsub("%-%-%-@class RexSessionViewResult\n", "")
  T.assert_eq(views, 1, "a helper's classes are declared once")
end)

T.test("each kind of block gets a handle class and rex.block.call types", function()
  local function block_method(name, args, result)
    return { name = name, description = "Do " .. name .. ".", args_schema = args, output_schema = result }
  end
  local doc = {
    methods = {},
    block_types = {
      {
        creator = "com.superlogical.terminal",
        methods = {
          block_method("write", object({ data = { type = "string" } }, { "data" })),
          block_method("size", object({}), object({ columns = { type = "integer" } }, { "columns" })),
          block_method("close", object({})),
        },
      },
      { creator = "org.example.chart", methods = { block_method("draw", object({ x = { type = "number" } })) } },
    },
  }
  local text = Meta.generate(doc)
  has(text, "---@class RexTerminalBlock: RexBlockHandle\nlocal RexTerminalBlock = {}")
  has(
    text,
    "---Do write.\n---@param args RexTerminalWriteArgs\n---@return table? result\n"
      .. "---@return string? error\nfunction RexTerminalBlock:write(args) end"
  )
  has(
    text,
    "---@return RexTerminalSizeResult? result\n---@return string? error\nfunction RexTerminalBlock:size(args) end"
  )
  -- `b:close()` closes the block, whatever the block's own methods are called.
  lacks(text, "function RexTerminalBlock:close")
  has(text, '---@field call fun(creator: "com.superlogical.terminal", method: "close", args?: RexBlockCallTarget)')
  -- LuaLS only misses a required field that the class itself has.
  has(text, "---@class RexTerminalWriteCallArgs: RexTerminalWriteArgs, RexBlockCallTarget\n---@field data string\n")
  has(
    text,
    '---@field call fun(creator: "com.superlogical.terminal", method: "write", args: RexTerminalWriteCallArgs): '
      .. "table?, string?"
  )
  has(
    text,
    '---@field block fun(target?: string|RexBlockHandle, creator: "com.superlogical.terminal"): '
      .. "RexTerminalBlock?, string?"
  )
  has(text, "---@class RexOrgExampleChartBlock: RexBlockHandle", "another vendor's creator")
  local types = doc.block_types
  T.assert_eq(Meta.generate({ methods = {}, block_types = { types[2], types[1] } }), text, "sorted by creator")
end)

T.test("the output doesn't depend on the order the server lists methods in", function()
  local a = method("session.attach", object({ session_id = { type = "string" } }, { "session_id" }))
  local b = method("session.view", object({ session_id = { type = "string" } }, { "session_id" }))
  local c = method("client.key", object({ key = { type = "string" } }, { "key" }))
  local one = Meta.generate({ methods = { a, b, c } })
  T.assert_eq(Meta.generate({ methods = { c, b, a } }), one)
  T.assert_true(one:find("RexSession.attach", 1, true) < one:find("RexSession.view", 1, true), "sorted by name")
  T.assert_eq(one:sub(-1), "\n", "ends with a newline")
  lacks(one, " \n", "no trailing spaces")
end)

T.test("the committed meta/rex_methods.lua is generated output that loads", function()
  local path = root_dir .. "/meta/rex_methods.lua"
  local text = Fs.read_file(path)
  T.assert_true(type(text) == "string", "meta/rex_methods.lua exists")
  ---@cast text string
  has(text, "-- Generated by tools/rex_meta.lua from `rex api list --json`")
  has(text, "function RexSession.view(args) end")
  has(text, "function RexClient.perform(args) end")
  has(text, "function RexTerminalBlock:write(args) end")
  local chunk, err = loadfile(path)
  T.assert_true(chunk ~= nil, tostring(err))
end)

T.finish()
