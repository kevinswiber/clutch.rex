-- Drive the viewer's actual close paths. Two apps can see the same session.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path
local Job = require("clutch.manage.job")
local Util = require("clutch.core.util")
local Fs = require("clutch.core.fs")
local Script = require("clutch.script")
local T = require("helpers.build").new("navigation")
local eq = T.assert_eq
local client = "client:opener"

local function fixture(fn)
  local block = { block_id = "block:viewer", owner = client }
  local layer = { kind = "floating", blocks = { block } }
  local window = { window_id = "tab", focused_block_id = block.block_id, layers = { { kind = "tiled" }, layer } }
  local view = { session_id = "session:test", active_window_id = "tab", windows = { window } }
  local app = { client_id = client, info = { kind = "app" }, connection_state = "connected" }
  local info = { client = app, actions = { { kind = "client", name = "client.navigate.back" } } }
  local f = {
    client = client,
    block = block,
    layer = layer,
    window = window,
    view = view,
    info = info,
    calls = {},
    input = "q",
  }
  local saved, getenv, run = rex, os.getenv, Job.run
  rawset(os, "getenv", function(k)
    if k == "REX_BLOCK" then
      return block.block_id
    end
    return getenv(k)
  end)
  Job.run = function()
    return f.run
  end
  -- Record calls for assertions outside the best-effort handler.
  ---@diagnostic disable-next-line: missing-fields
  _G.rex = {
    exec = saved and saved.exec,
    session = {
      view = function()
        return f.view
      end,
    },
    call = function(method, args)
      if method == "client.inspect" then
        f.inspected = args.client_id
        return f.info
      end
      f.calls[#f.calls + 1] = { method = method, args = args }
      if f.raise then
        error("lost connection")
      end
      return nil, "Remote Control is off"
    end,
  }
  function f.show(cmd, keys, pane)
    local t, sent = 0, false
    local function read()
      if sent or (f.run and f.run.state == "finished" and t == 0) then
        return nil
      end
      sent = true
      return f.input
    end
    local env = {
      key = read,
      wait = read,
      write = function() end,
      focus = function() end,
      size = function()
        return 80, 24
      end,
      invoke = function()
        return { checks = {} }
      end,
      now = function()
        return t
      end,
      sleep = function()
        t = t + 1
        assert(t < 150, "viewer did not close")
      end,
    }
    return Script.main({
      cmd = cmd,
      job = "1-2-3",
      job_state = T.tmp,
      report = "health",
      pane = pane ~= false,
      keys = keys,
      back_client = f.client,
      desktop_record = f.record,
    }, { report = env, watch = env })
  end
  local ok, err = pcall(fn, f)
  _G.rex, Job.run = saved, run
  rawset(os, "getenv", getenv)
  if not ok then
    error(err, 0)
  end
end

T.test("Back is scoped to the viewer and its opening client, once even on refusal", function()
  fixture(function(f)
    eq(f.show("report", true), 0)
    eq(f.inspected, client)
    eq(#f.calls, 1)
    eq(f.calls[1].method, "client.perform")
    local args = f.calls[1].args
    eq(args.client_id, client)
    eq(args.action, "client.navigate.back")
    eq(args.block_id, f.block.block_id)
    eq(args.session_id, f.view.session_id)
    eq(args.timeout_ms, 500)
    f.input, f.raise = "", true
    eq(f.show("report", false), 0)
    eq(#f.calls, 2)
  end)
end)

T.test("live, completed and missing run viewers preserve their exit status", function()
  fixture(function(f)
    f.run = { state = "running", cmd = "sync", started_at = 0 }
    eq(f.show("watch", true), 0)
    eq(f.run.state, "running")
    f.run = { state = "finished", cmd = "sync", ok = false, finished_at = 0 }
    f.input = "x"
    eq(f.show("watch", true), 1)
    f.input, f.run = "q", nil
    eq(f.show("watch", false), 1)
    eq(#f.calls, 3)
    f.run = { state = "running", cmd = "sync", started_at = 0 }
    eq(f.show("watch", false), 0, "quiet job closed at line prompt")
    eq(#f.calls, 4)
    f.input = nil
    eq(f.show("watch", false), 0, "quiet job reached EOF")
    eq(#f.calls, 4)
  end)
end)

T.test("terminal output, EOF and early errors never navigate", function()
  fixture(function(f)
    eq(f.show("report", true, false), 0)
    eq(f.show("watch", false, false), 1)
    f.input = nil
    eq(f.show("report", false), 0)
    eq(f.show("watch", false), 1)
    eq(
      Script.main(
        { cmd = "report", report = "unknown", pane = true, back_client = client },
        { report = { write = function() end } }
      ),
      2
    )
    f.client, f.input = nil, "q"
    eq(f.show("report", true), 0)
    eq(f.inspected, nil)
    eq(#f.calls, 0)
  end)
end)

T.test("Rex treats missing and unknown connection states as connected", function()
  fixture(function(f)
    f.info.client.connection_state = nil
    eq(f.show("report", true), 0)
    f.info.client.connection_state = "new-state"
    eq(f.show("report", true), 0)
    eq(#f.calls, 2)
  end)
end)

T.test("both desktop viewers need an intact record matching this exact layer", function()
  fixture(function(f)
    f.record = Util.join(T.tmp, "desktop.json")
    f.layer.layer_id = "layer:one"
    eq(f.show("report", true), 0)
    assert(Fs.write_file(f.record, "{"))
    eq(f.show("watch", true), 1)
    local entry = { layer = "layer:other", back = true }
    local record =
      { session_id = f.view.session_id, window_id = f.window.window_id, viewers = { [f.block.block_id] = entry } }
    assert(Fs.write_file(f.record, assert(Util.json_encode(record))))
    eq(f.show("report", true), 0)
    eq(#f.calls, 0)
    entry.layer = f.layer.layer_id
    assert(Fs.write_file(f.record, assert(Util.json_encode(record))))
    eq(f.show("report", true), 0)
    eq(f.show("watch", true), 1)
    eq(#f.calls, 2)
  end)
end)

T.test("a different owner, focus, layer, or connection disqualifies the viewer", function()
  fixture(function(f)
    local function skip(obj, key, value)
      local old = obj[key]
      obj[key] = value
      eq(f.show("report", true), 0)
      obj[key] = old
      eq(#f.calls, 0, key)
    end
    skip(f.block, "owner", "client:other")
    skip(f.block, "owner", nil)
    skip(f.view, "active_window_id", "another")
    skip(f.window, "focused_block_id", "underneath")
    skip(f.layer, "blocks", {})
    skip(f.layer, "kind", "tiled")
    skip(f.layer, "state", "minimized")
    skip(f.info.client, "client_id", "client:new")
    skip(f.info.client.info, "kind", "cli")
    skip(f.info.client, "connection_state", "lost")
    skip(f.info, "actions", {})
    skip(f, "info", nil)
    skip(f, "view", nil)
  end)
end)

T.finish()
