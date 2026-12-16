local Platform = require("clutch.core.platform")

---@class ClutchCoreUtil
local M = {}

-- `table.unpack` on Lua 5.2 and later; `unpack` on Lua 5.1 and LuaJIT.
---@diagnostic disable-next-line: deprecated
M.unpack = table.unpack or unpack

local home = Platform.home()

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
  -- On Windows two leading slashes start a share's name (`//server/share`), and a drive's root
  -- keeps its slash: `C:` alone is that drive's working directory.
  local share = Platform.windows and path:match("^//[^/]") ~= nil
  path = path:gsub("/+", "/")
  if share then
    path = "/" .. path
  end
  if #path > 1 and path:sub(-1) == "/" and not (Platform.windows and path:match("^%a:/$")) then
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
  if path == "/" or path == "" or (Platform.windows and path:match("^%a:/$")) then
    return path
  end
  local dir = path:match("^(.*)/[^/]+$")
  if not dir then
    return "."
  end
  if dir == "" then
    return "/"
  end
  if Platform.windows and dir:match("^%a:$") then
    return dir .. "/"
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
  return '"'
    .. str:gsub('[%z\1-\31\\"]', function(c)
      return map[c] or string.format("\\u%04x", c:byte())
    end)
    .. '"'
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

--- The UTF-8 bytes of code point `cp` (0 to 0x10FFFF).
---@param cp integer
---@return string
local function utf8_char(cp)
  local floor = math.floor
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + floor(cp / 0x40), 0x80 + cp % 0x40)
  elseif cp < 0x10000 then
    return string.char(0xE0 + floor(cp / 0x1000), 0x80 + floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  end
  return string.char(
    0xF0 + floor(cp / 0x40000),
    0x80 + floor(cp / 0x1000) % 0x40,
    0x80 + floor(cp / 0x40) % 0x40,
    0x80 + cp % 0x40
  )
end

--- U+FFFD, which a `\u` escape of a lone surrogate decodes to (as Go's encoding/json does).
local REPLACEMENT_CHAR = "\239\191\189"

--- What each one-character escape after `\` stands for, by byte.
local JSON_ESCAPES = {
  [34] = '"',
  [92] = "\\",
  [47] = "/",
  [98] = "\b",
  [102] = "\f",
  [110] = "\n",
  [114] = "\r",
  [116] = "\t",
}

--- Decode `str`. When `members` is a table and the value is an object, it gets each member's value
--- exactly as written in `str` (whitespace inside it included), by key.
---@param str string
---@param members? table<string, string>
---@param opts? ClutchJsonDecodeOptions
---@return any
local function pure_json_decode(str, members, opts)
  local byte, find, sub = string.byte, string.find, string.sub
  local pos = 1
  local strict = opts and opts.strict
  local count = 0
  local path = {}

  local function fail(what)
    error(what .. " at " .. pos, 0)
  end

  local function skip_ws()
    local _, stop = find(str, "^[ \t\r\n]*", pos)
    pos = stop + 1
  end

  --- The value of the four hex digits at `at`, or nil.
  local function hex4(at)
    local digits = sub(str, at, at + 3)
    if not find(digits, "^%x%x%x%x$") then
      return nil
    end
    return tonumber(digits, 16)
  end

  local function parse_string()
    pos = pos + 1 -- the opening quote
    local out, n = nil, 0
    while true do
      local at = find(str, '["\\]', pos)
      if not at then
        fail("Unterminated JSON string")
      end
      -- `fail` raises.
      ---@cast at integer
      if strict and find(sub(str, pos, at - 1), "[%z\1-\31]") then
        fail("Unescaped control character in JSON string")
      end
      if byte(str, at) == 34 then
        local tail = sub(str, pos, at - 1)
        pos = at + 1
        if not out then
          return tail
        end
        n = n + 1
        out[n] = tail
        return table.concat(out, "", 1, n)
      end
      out = out or {}
      n = n + 1
      out[n] = sub(str, pos, at - 1)
      local esc = byte(str, at + 1)
      if esc and JSON_ESCAPES[esc] then
        n = n + 1
        out[n] = JSON_ESCAPES[esc]
        pos = at + 2
      elseif esc == 117 then -- \u
        local cp = hex4(at + 2)
        if not cp then
          pos = at
          fail("Invalid unicode escape")
        end
        pos = at + 6
        if cp >= 0xD800 and cp <= 0xDBFF then
          -- A high surrogate makes one code point with the low surrogate escaped right after it.
          local low = sub(str, pos, pos + 1) == "\\u" and hex4(pos + 2)
          if low and low >= 0xDC00 and low <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
            pos = pos + 6
          else
            cp = nil
          end
        elseif cp >= 0xDC00 and cp <= 0xDFFF then
          cp = nil
        end
        if strict and not cp then
          fail("Unpaired Unicode surrogate")
        end
        n = n + 1
        out[n] = cp and utf8_char(cp) or REPLACEMENT_CHAR
      else
        pos = at
        fail(strict and "Invalid JSON escape" or ("Invalid escape \\" .. (esc and string.char(esc) or "")))
      end
    end
  end

  local parse_value

  local function parse_array(depth)
    pos = pos + 1
    skip_ws()
    local arr, n = {}, 0
    if opts and opts.kinds then
      opts.kinds[arr] = "array"
    end
    if byte(str, pos) == 93 then -- ]
      pos = pos + 1
      return arr
    end
    while true do
      n = n + 1
      path[#path + 1] = n
      arr[n] = parse_value(nil, depth + 1)
      path[#path] = nil
      skip_ws()
      local c = byte(str, pos)
      if c == 93 then
        pos = pos + 1
        return arr
      elseif c == 44 then -- ,
        pos = pos + 1
      else
        fail("Expected ',' or ']'")
      end
    end
  end

  local function parse_object(raw, depth)
    pos = pos + 1
    skip_ws()
    local obj = {}
    local seen = strict and {} or nil
    if opts and opts.kinds then
      opts.kinds[obj] = "object"
    end
    if byte(str, pos) == 125 then -- }
      pos = pos + 1
      return obj
    end
    while true do
      skip_ws()
      if byte(str, pos) ~= 34 then
        fail("Expected string key")
      end
      local key = parse_string()
      if seen then
        if seen[key] then
          fail("Duplicate JSON object key")
        end
        seen[key] = true
      end
      skip_ws()
      if byte(str, pos) ~= 58 then -- :
        fail("Expected ':'")
      end
      pos = pos + 1
      skip_ws()
      local start = pos
      path[#path + 1] = key
      obj[key] = parse_value(nil, depth + 1)
      path[#path] = nil
      if raw then
        raw[key] = sub(str, start, pos - 1)
      end
      skip_ws()
      local c = byte(str, pos)
      if c == 125 then
        pos = pos + 1
        return obj
      elseif c == 44 then
        pos = pos + 1
      else
        fail("Expected ',' or '}'")
      end
    end
  end

  parse_value = function(raw, depth)
    depth = depth or 0
    skip_ws()
    local c = byte(str, pos)
    if opts then
      count = count + 1
      if opts.max_values and count > opts.max_values then
        fail("JSON exceeds " .. opts.max_values .. " values")
      end
      if (c == 123 or c == 91) and opts.max_depth and depth >= opts.max_depth then
        fail("JSON exceeds " .. opts.max_depth .. " container levels")
      end
      if opts.on_value then
        opts.on_value(path, sub(str, pos, pos))
      end
    end
    if c == 34 then
      return parse_string()
    elseif c == 123 then
      return parse_object(raw, depth)
    elseif c == 91 then
      return parse_array(depth)
    elseif c == 116 and sub(str, pos, pos + 3) == "true" then
      pos = pos + 4
      return true
    elseif c == 102 and sub(str, pos, pos + 4) == "false" then
      pos = pos + 5
      return false
    elseif c == 110 and sub(str, pos, pos + 3) == "null" then
      if strict then
        fail("JSON null is not supported")
      end
      pos = pos + 4
      return null_value
    end
    local _, stop = find(str, "^%-?%d+", pos)
    if not stop then
      fail("Unexpected JSON token")
    end
    local _, frac = find(str, "^%.%d+", stop + 1)
    stop = frac or stop
    local _, exp = find(str, "^[eE][%+%-]?%d+", stop + 1)
    stop = exp or stop
    local num = tonumber(sub(str, pos, stop))
    if strict then
      if find(sub(str, pos, stop), "^%-?0%d") then
        fail("Leading zero in JSON number")
      end
      if not num or num ~= num or num == math.huge or num == -math.huge then
        fail("Non-finite JSON number")
      end
    end
    pos = stop + 1
    return num
  end

  local val = parse_value(members)
  skip_ws()
  if pos <= #str then
    fail("Trailing characters in JSON")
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

---@class ClutchJsonDecodeOptions
---@field null? any
---@field members? table<string, string>
---@field strict? boolean Reject duplicate keys, null, malformed strings and non-finite numbers.
---@field max_depth? integer Maximum container nesting, including the root container.
---@field max_values? integer Maximum parsed values, including containers but excluding object keys.
---@field kinds? table<table, string> Receives `object` or `array` for each decoded table.
---@field on_value? fun(path: (string|integer)[], token: string) Called before parsing each value; path is borrowed.

--- JSON `null` decodes as nil, so an object member that is `null` is absent, unless
--- `opts.null` gives a value to stand for it. With `opts.members` (a table) and an object, that
--- table gets each member's value as written in `str`, by key, so it can be written back verbatim.
--- Either option or `strict` selects Lua's decoder; strict decoding never evaluates code.
---@param str string
---@param opts? ClutchJsonDecodeOptions
---@return any
---@return string?
function M.json_decode(str, opts)
  if opts and (opts.null ~= nil or opts.members ~= nil or opts.strict) then
    null_value = opts.null
    local ok, res = pcall(pure_json_decode, str, opts.members, opts)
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
