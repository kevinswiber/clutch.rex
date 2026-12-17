-- Shared disposable checkouts for revision approval tests.
local Config = require("clutch.core.config")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local M = {}
function M.new(label)
  local T = require("helpers.build").new(label)
  local eq = T.assert_eq
  local function fixture(name, build)
    local repo = T.make_repo(name, name)
    local options = T.options(Util.join(T.tmp, name), { security = { require_revision_approval = true } })
    local spec = { { name = name, url = repo.url, opts = {}, build = build } }
    local function reload()
      T.load(spec, options, { name })
      return Config.plugins[name]
    end
    return repo, reload(), reload, options, spec
  end

  local function decide(p, action, token, target)
    local result = clutch.revision({ plugin = p.name, action = action, token = token, target = target })
    eq(#result.failed, 0, Util.inspect(result))
    return result
  end

  T.fixture = fixture
  T.decide = decide
  function T.grant(p, target)
    local review = decide(p, "review", nil, target)
    decide(p, "approve", review.token)
    return review
  end
  function T.install(p)
    local review = T.grant(p, "install")
    local result = clutch.install({ plugins = p.name })
    eq(#result.installed, 1, Util.inspect(result))
    return review
  end
  function T.denied(result)
    eq(#result.failed, 1, Util.inspect(result))
    return result.failed[1].error
  end
  return T
end
return M
