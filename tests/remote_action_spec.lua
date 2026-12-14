-- The desktop app relays the call to its connection on another server.
-- Stand in for that connection so the tests need neither an app nor another host.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path

local clutch = require("clutch")
local T = require("helpers.build").new("remote_action")
local eq = T.assert_eq
local ctx =
  { origin = "palette", server = "build", session_id = "session:a", block_id = "block:b", client_id = "local" }

local original = _G.rex
local api = {}
_G.rex = api

T.test("send only the action, arguments and remote IDs, leave queued actions in the reply", function()
  local args = { branch = "feature", verbose = false }
  local reply = {
    result = { names = { "one", "two" } },
    client_actions = { { action = "session.select", args = { session_id = "session:c" } } },
  }
  local queued, calls = 0, 0
  api.client = {
    queue = function()
      queued = queued + 1
    end,
  }
  api.server = function(label)
    eq(label, "build")
    return {
      call = function(method, request)
        calls = calls + 1
        eq(method, "client.action")
        eq(request.action, "list_projects")
        eq(request.args, args)
        eq(request.session_id, ctx.session_id)
        eq(request.block_id, ctx.block_id)
        eq(request.client_id, nil)
        eq(request.origin, nil)
        eq(request.server, nil)
        eq(request.servers, nil)
        return reply
      end,
    }
  end
  local got, err = clutch.remote_action(ctx, "list_projects", args)
  eq(err, nil)
  eq(got, reply)
  eq(calls, 1)
  eq(queued, 0)
end)

T.test("resolve the server on each call and preserve false and absent results", function()
  local lookups = 0
  api.server = function()
    lookups = lookups + 1
    local reply = lookups == 1 and { result = false } or {}
    return {
      call = function(_, request)
        eq(request.args, nil)
        eq(request.session_id, nil)
        eq(request.block_id, nil)
        return reply
      end,
    }
  end
  local source = { origin = "api", server = "build" }
  eq(assert(clutch.remote_action(source, "probe")).result, false)
  eq(assert(clutch.remote_action(source, "probe")).result, nil)
  eq(lookups, 2)
end)

T.test("a local context, a block without a session and dotted actions never reach a server", function()
  local lookups = 0
  api.server = function()
    lookups = lookups + 1
  end
  local function refused(source, name)
    local reply, err = clutch.remote_action(source, name)
    eq(reply, nil)
    T.assert_true(err and err ~= "")
  end
  refused({ origin = "key" }, "probe")
  refused({ origin = "key", server = "" }, "probe")
  refused({ origin = "key", server = "build", block_id = "block:orphan" }, "probe")
  refused(ctx, "session.select")
  refused(ctx, "com.superlogical.terminal.write")
  refused(ctx, "")
  eq(lookups, 0)
end)

T.test("lookup and dispatch errors come back without retries or local fallback", function()
  local calls, local_calls = 0, 0
  api.invoke = function()
    local_calls = local_calls + 1
  end
  api.call = api.invoke
  api.server = function(label)
    if label == "gone" then
      error("unknown host", 0)
    end
    return {
      call = function()
        calls = calls + 1
        if calls == 1 then
          return nil, "unknown action"
        end
        if calls == 2 then
          error("timeout", 0)
        end
        return nil
      end,
    }
  end
  local reply, err = clutch.remote_action({ origin = "key", server = "gone" }, "probe")
  eq(reply, nil)
  eq(err, "unknown host")
  for _, reason in ipairs({ "unknown action", "timeout", "no reply from remote action" }) do
    reply, err = clutch.remote_action(ctx, "probe")
    eq(reply, nil)
    eq(err, reason)
  end
  eq(calls, 3)
  eq(local_calls, 0)
end)

_G.rex = original
T.finish()
