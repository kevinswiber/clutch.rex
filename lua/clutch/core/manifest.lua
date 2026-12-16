-- Decode data-only package metadata. Filesystem trust, source resolution and shell path
-- policy belong to the caller and the existing package sanitizer, never this decoder.
local Pane = require("clutch.pane")
local Util = require("clutch.core.util")

---@class ClutchCoreManifest
local M = {}

M.MAX_BYTES = 16384

local FIELDS = { name = true, main = true, source = true, opts = true, shell = true, dependencies = true }

--- Decode one metadata object from already selected (and, when required, verified) bytes.
--- Object keys and values never appear in diagnostics. Only `source` is translated, to the
--- existing spec's numeric shorthand; no plugin identity or shell policy is granted here.
---@param bytes string
---@return table? spec
---@return string? error
function M.decode(bytes)
  if type(bytes) ~= "string" then
    return nil, "Manifest input must be a string of JSON bytes"
  end
  if #bytes > M.MAX_BYTES then
    return nil, "Manifest exceeds 16384 bytes"
  end
  if not Pane.valid_utf8(bytes) then
    return nil, "Manifest must contain valid UTF-8"
  end

  local kinds = {}
  local dependencies = 0
  -- This visitor counts declarations before parsing their contents. A field named
  -- `dependencies` inside opts is ordinary data, not another dependency declaration.
  local function on_value(path, token)
    local role = "spec"
    for index, key in ipairs(path) do
      if role == "spec" and key == "dependencies" then
        if index == #path and token == '"' then
          dependencies = dependencies + 1
        end
        role = "dependencies"
      elseif role == "dependencies" and type(key) == "number" then
        if index == #path then
          dependencies = dependencies + 1
        end
        role = "spec"
      else
        return
      end
    end
    if dependencies > 128 then
      error("Manifest exceeds 128 dependencies", 0)
    end
  end
  local raw, err = Util.json_decode(bytes, {
    strict = true,
    max_depth = 16,
    max_values = 1024,
    kinds = kinds,
    on_value = on_value,
  })
  if err then
    return nil, "Invalid manifest JSON: " .. err
  end

  local function bad(message)
    error("Invalid manifest schema: " .. message, 0)
  end
  local function nonempty_string(value, field)
    if type(value) ~= "string" or value == "" then
      bad(field .. " must be a nonempty string")
    end
  end
  local spec
  ---@param value any
  ---@param helper? boolean
  ---@return table
  spec = function(value, helper)
    if type(value) ~= "table" or kinds[value] ~= "object" then
      bad("each metadata spec must be an object")
    end
    local out = {}
    for key, field in pairs(value) do
      if not FIELDS[key] then
        bad("unknown metadata field; use only name, main, source, opts, shell and dependencies")
      elseif key == "opts" then
        if type(field) ~= "table" then
          bad("opts must be an object or array")
        end
        out.opts = field
      elseif key == "shell" then
        if type(field) ~= "table" or kinds[field] ~= "object" then
          bad("shell must be an object mapping shell names to path strings")
        end
        for _, path in pairs(field) do
          if type(path) ~= "string" then
            bad("shell hook paths must be strings")
          end
        end
        out.shell = field
      elseif key == "dependencies" then
        if type(field) == "string" then
          nonempty_string(field, "dependency")
          out.dependencies = field
        elseif type(field) == "table" and kinds[field] == "array" then
          out.dependencies = {}
          for index, child in ipairs(field) do
            if type(child) == "string" then
              nonempty_string(child, "dependency")
              out.dependencies[index] = child
            else
              out.dependencies[index] = spec(child, true)
            end
          end
        else
          bad("dependencies must be a string or array of strings and helper objects")
        end
      else
        nonempty_string(field, key)
        out[key == "source" and 1 or key] = field
      end
    end
    if helper and not (out[1] or out.name) then
      bad("a helper object requires name or source")
    end
    return out
  end
  local ok, result = pcall(spec, raw)
  if not ok then
    return nil, tostring(result)
  end
  return result, nil
end

return M
