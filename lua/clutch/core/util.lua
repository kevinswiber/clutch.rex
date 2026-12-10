---@class ClutchCoreUtil
local M = {}

M.unpack = table.unpack or unpack

local home = os.getenv("HOME") or ""

---@param path string
---@return string
function M.norm(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  if path == "~" then
    path = home
  elseif path:sub(1, 2) == "~/" then
    path = home .. path:sub(2)
  end
  path = path:gsub("\\", "/")
  path = path:gsub("/+", "/")
  if #path > 1 and path:sub(-1) == "/" then
    path = path:sub(1, -2)
  end
  return path
end

---@param ... string
---@return string
function M.join(...)
  local parts = { ... }
  local filtered = {}
  for i = 1, #parts do
    if type(parts[i]) == "string" and parts[i] ~= "" then
      filtered[#filtered + 1] = parts[i]
    end
  end
  if #filtered == 0 then
    return ""
  end
  return M.norm(table.concat(filtered, "/"))
end

---@param path string
---@return string
function M.dirname(path)
  path = M.norm(path)
  if path == "/" or path == "" then
    return path
  end
  local dir = path:match("^(.*)/[^/]+$")
  if not dir then
    return "."
  end
  if dir == "" then
    return "/"
  end
  return dir
end

---@param path string
---@return string
function M.basename(path)
  path = M.norm(path)
  if path == "/" or path == "" then
    return path
  end
  return path:match("([^/]+)$") or path
end

---@param str string
---@return string
function M.trim(str)
  if type(str) ~= "string" then
    return ""
  end
  return (str:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param str string
---@param sep string
---@param plain? boolean
---@return string[]
function M.split(str, sep, plain)
  local out = {}
  if str == "" then
    return out
  end
  local start = 1
  while true do
    local s, e = str:find(sep, start, plain ~= false)
    if not s then
      out[#out + 1] = str:sub(start)
      break
    end
    out[#out + 1] = str:sub(start, s - 1)
    start = e + 1
  end
  return out
end

---@param t any
---@return boolean
function M.is_list(t)
  if type(t) ~= "table" then
    return false
  end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
      return false
    end
    count = count + 1
  end
  return count == #t
end

---@param val any
---@param seen? table
---@return any
function M.deepcopy(val, seen)
  if type(val) ~= "table" then
    return val
  end
  seen = seen or {}
  if seen[val] then
    return seen[val]
  end
  local copy = {}
  seen[val] = copy
  for k, v in pairs(val) do
    copy[M.deepcopy(k, seen)] = M.deepcopy(v, seen)
  end
  local mt = getmetatable(val)
  if mt then
    setmetatable(copy, mt)
  end
  return copy
end

local function is_plain_map(t)
  if type(t) ~= "table" then
    return false
  end
  if next(t) == nil then
    return true
  end
  return not M.is_list(t)
end

---@param behavior "force"|"keep"|"error"
---@param ... table
---@return table
function M.tbl_deep_extend(behavior, ...)
  local ret = {}
  local tables = { ... }
  for i = 1, select("#", ...) do
    local t = tables[i]
    if type(t) == "table" then
      for k, v in pairs(t) do
        local existing = ret[k]
        if existing ~= nil and is_plain_map(existing) and is_plain_map(v) then
          ret[k] = M.tbl_deep_extend(behavior, existing, v)
        elseif existing ~= nil and behavior == "keep" then
          -- keep existing
        elseif existing ~= nil and behavior == "error" then
          error("Duplicate key during tbl_deep_extend: " .. tostring(k), 2)
        else
          ret[k] = M.deepcopy(v)
        end
      end
    end
  end
  return ret
end

---@param t table
---@return any[]
function M.tbl_keys(t)
  local out = {}
  for k in pairs(t or {}) do
    out[#out + 1] = k
  end
  return out
end

---@param t table
---@return any[]
function M.tbl_values(t)
  local out = {}
  for _, v in pairs(t or {}) do
    out[#out + 1] = v
  end
  return out
end

---@param t table
---@return integer
function M.tbl_count(t)
  local n = 0
  for _ in pairs(t or {}) do
    n = n + 1
  end
  return n
end

---@param list any[]
---@param target any
---@return boolean
function M.tbl_contains(list, target)
  for _, v in ipairs(list or {}) do
    if v == target then
      return true
    end
  end
  return false
end

---@generic T
---@param dst T[]
---@param src T[]
---@return T[]
function M.list_extend(dst, src)
  for i = 1, #(src or {}) do
    dst[#dst + 1] = src[i]
  end
  return dst
end

---@generic T
---@param fn fun(item: T): boolean
---@param list T[]
---@return T[]
function M.filter(fn, list)
  local out = {}
  for _, item in ipairs(list or {}) do
    if fn(item) then
      out[#out + 1] = item
    end
  end
  return out
end

---@param val any
---@param max_depth? integer
---@param depth? integer
---@param seen? table
---@return string
function M.inspect(val, max_depth, depth, seen)
  max_depth = max_depth or 4
  depth = depth or 0
  local tv = type(val)
  if tv == "string" then
    return string.format("%q", val)
  elseif tv ~= "table" then
    return tostring(val)
  end
  if depth >= max_depth then
    return "{...}"
  end
  seen = seen or {}
  if seen[val] then
    return "<cycle>"
  end
  seen[val] = true
  local parts = {}
  if M.is_list(val) then
    for i = 1, #val do
      parts[#parts + 1] = M.inspect(val[i], max_depth, depth + 1, seen)
    end
  else
    local keys = M.tbl_keys(val)
    table.sort(keys, function(a, b)
      return tostring(a) < tostring(b)
    end)
    for _, k in ipairs(keys) do
      local ks = type(k) == "string" and k:match("^[%a_][%w_]*$") and k
        or ("[" .. M.inspect(k, max_depth, depth + 1, seen) .. "]")
      parts[#parts + 1] = ks .. " = " .. M.inspect(val[k], max_depth, depth + 1, seen)
    end
  end
  seen[val] = nil
  return "{ " .. table.concat(parts, ", ") .. " }"
end

---@return number milliseconds
function M.now_ms()
  return os.clock() * 1000
end

---@param level "debug"|"info"|"warn"|"error"
---@param msg string
function M.log(level, msg)
  local line = "[clutch] " .. tostring(msg)
  if type(rex) == "table" and type(rex.log) == "function" then
    pcall(rex.log, level, line)
    return
  end
  if level == "warn" or level == "error" then
    io.stderr:write(level:upper() .. " " .. line .. "\n")
  end
end

---@param fn fun(): any
---@param opts? string|{msg?: string, on_error?: fun(err: string)}
---@return boolean ok
---@return any result
function M.try(fn, opts)
  local ok, result = xpcall(fn, function(err)
    if type(debug) == "table" and type(debug.traceback) == "function" then
      return debug.traceback(tostring(err), 2)
    end
    return tostring(err)
  end)
  if not ok then
    local prefix = type(opts) == "string" and opts or (type(opts) == "table" and opts.msg) or nil
    local msg = prefix and (prefix .. "\n" .. tostring(result)) or tostring(result)
    if type(opts) == "table" and type(opts.on_error) == "function" then
      opts.on_error(msg)
    else
      M.log("error", msg)
    end
    return false, msg
  end
  return true, result
end

-- JSON encoding/decoding: delegates to native rex.json when running in Rex,
-- with a pure-Lua 5.1 fallback for standalone test execution.
local function json_escape(str)
  local map = {
    ['"'] = '\\"',
    ["\\"] = "\\\\",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t",
  }
  return '"' .. str:gsub('[%z\1-\31\\"]', function(c)
    return map[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

--- The value JSON `null` stands for while a call with `opts.null` runs (see `M.json_decode`).
local null_value = nil

local function pure_json_encode(val)
  local tv = type(val)
  if val == nil or (null_value ~= nil and rawequal(val, null_value)) then
    return "null"
  elseif tv == "boolean" then
    return val and "true" or "false"
  elseif tv == "number" then
    if val ~= val or val == math.huge or val == -math.huge then
      return "null"
    end
    return tostring(val)
  elseif tv == "string" then
    return json_escape(val)
  elseif tv == "table" then
    if M.is_list(val) and #val > 0 then
      local items = {}
      for i = 1, #val do
        items[i] = pure_json_encode(val[i])
      end
      return "[" .. table.concat(items, ",") .. "]"
    else
      local keys = M.tbl_keys(val)
      table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
      end)
      local items = {}
      for _, k in ipairs(keys) do
        items[#items + 1] = json_escape(tostring(k)) .. ":" .. pure_json_encode(val[k])
      end
      return "{" .. table.concat(items, ",") .. "}"
    end
  end
  error("Cannot JSON-encode type: " .. tv, 2)
end

local function pure_json_decode(str)
  local pos = 1
  local len = #str
  local function skip_ws()
    while pos <= len do
      local c = str:sub(pos, pos)
      if c == " " or c == "\t" or c == "\r" or c == "\n" then
        pos = pos + 1
      else
        break
      end
    end
  end
  local parse_value
  local function parse_string()
    pos = pos + 1 -- skip opening "
    local out = {}
    while pos <= len do
      local c = str:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == "\\" then
        pos = pos + 1
        local esc = str:sub(pos, pos)
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if map[esc] then
          out[#out + 1] = map[esc]
          pos = pos + 1
        elseif esc == "u" then
          local hex = str:sub(pos + 1, pos + 4)
          local code = tonumber(hex, 16)
          if not code then
            error("Invalid unicode escape at " .. pos)
          end
          out[#out + 1] = code < 128 and string.char(code) or "?"
          pos = pos + 5
        else
          error("Invalid escape \\" .. esc .. " at " .. pos)
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    error("Unterminated JSON string")
  end
  local function parse_array()
    pos = pos + 1
    skip_ws()
    local arr = {}
    if str:sub(pos, pos) == "]" then
      pos = pos + 1
      return arr
    end
    while true do
      skip_ws()
      arr[#arr + 1] = parse_value()
      skip_ws()
      local c = str:sub(pos, pos)
      if c == "]" then
        pos = pos + 1
        return arr
      elseif c == "," then
        pos = pos + 1
      else
        error("Expected ',' or ']' at " .. pos)
      end
    end
  end
  local function parse_object()
    pos = pos + 1
    skip_ws()
    local obj = {}
    if str:sub(pos, pos) == "}" then
      pos = pos + 1
      return obj
    end
    while true do
      skip_ws()
      if str:sub(pos, pos) ~= '"' then
        error("Expected string key at " .. pos)
      end
      local key = parse_string()
      skip_ws()
      if str:sub(pos, pos) ~= ":" then
        error("Expected ':' at " .. pos)
      end
      pos = pos + 1
      skip_ws()
      obj[key] = parse_value()
      skip_ws()
      local c = str:sub(pos, pos)
      if c == "}" then
        pos = pos + 1
        return obj
      elseif c == "," then
        pos = pos + 1
      else
        error("Expected ',' or '}' at " .. pos)
      end
    end
  end
  parse_value = function()
    skip_ws()
    local c = str:sub(pos, pos)
    if c == '"' then
      return parse_string()
    elseif c == "{" then
      return parse_object()
    elseif c == "[" then
      return parse_array()
    elseif str:sub(pos, pos + 3) == "true" then
      pos = pos + 4
      return true
    elseif str:sub(pos, pos + 4) == "false" then
      pos = pos + 5
      return false
    elseif str:sub(pos, pos + 3) == "null" then
      pos = pos + 4
      return null_value
    else
      local num = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
      if num and #num > 0 then
        pos = pos + #num
        return tonumber(num)
      end
      error("Unexpected JSON token at " .. pos)
    end
  end
  local val = parse_value()
  skip_ws()
  if pos <= len then
    error("Trailing characters in JSON at " .. pos)
  end
  return val
end

--- With `opts.null`, that value is written as `null` (and Lua's own encoder is used).
---@param val any
---@param opts? {indent?: boolean, null?: any}
---@return string?
---@return string?
function M.json_encode(val, opts)
  if opts and opts.null ~= nil then
    null_value = opts.null
    local ok, res = pcall(pure_json_encode, val)
    null_value = nil
    if ok then
      return res, nil
    end
    return nil, tostring(res)
  end
  if type(rex) == "table" and type(rex.json) == "table" and type(rex.json.encode) == "function" then
    return rex.json.encode(val, opts)
  end
  local ok, res = pcall(pure_json_encode, val)
  if ok then
    return res, nil
  end
  return nil, tostring(res)
end

--- JSON `null` decodes as nil, so an object member that is `null` is absent, unless
--- `opts.null` gives a value to stand for it (and Lua's own decoder is used).
---@param str string
---@param opts? {null?: any}
---@return any
---@return string?
function M.json_decode(str, opts)
  if opts and opts.null ~= nil then
    null_value = opts.null
    local ok, res = pcall(pure_json_decode, str)
    null_value = nil
    if ok then
      return res, nil
    end
    return nil, tostring(res)
  end
  if type(rex) == "table" and type(rex.json) == "table" and type(rex.json.decode) == "function" then
    return rex.json.decode(str)
  end
  local ok, res = pcall(pure_json_decode, str)
  if ok then
    return res, nil
  end
  return nil, tostring(res)
end

--- XDG directory helper matching Rex's conventions.
---@param env_var string
---@param fallback_suffix string
---@return string
function M.xdg(env_var, fallback_suffix)
  local val = os.getenv(env_var)
  if val and val ~= "" then
    return M.norm(val)
  end
  return M.norm(home .. fallback_suffix)
end

return M
