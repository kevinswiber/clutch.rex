-- Data-only metadata: strict JSON/schema and bounded parsing, with no filesystem authority.
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Manifest = require("clutch.core.manifest")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("manifest")

---@param bytes string
---@return table
local function decode(bytes)
  local result, err = Manifest.decode(bytes)
  T.assert_true(result ~= nil, tostring(err))
  T.assert_eq(err, nil)
  ---@cast result table
  return result
end

---@param bytes string
---@param reason? string
local function reject(bytes, reason)
  local result, err = Manifest.decode(bytes)
  T.assert_eq(result, nil, "invalid manifest must not produce a partial spec")
  T.assert_true(type(err) == "string" and err ~= "", "refusal needs an actionable diagnostic")
  ---@cast err string
  if reason then
    T.assert_true(err:find(reason, 1, true) ~= nil, err)
  end
end

T.test("the structured-plugin defaults are plain data", function()
  local result = decode('{"name":"scratchpad.rex","opts":{"window_label":"Scratchpad"}}')
  T.assert_eq(result.name, "scratchpad.rex")
  T.assert_eq(result.opts.window_label, "Scratchpad")
  T.assert_eq(next(decode("{}")), nil, "a plugin may declare no defaults")
end)

T.test("source translates to shorthand throughout nested helper specs", function()
  local result = decode([=[{
    "source":"owner/root.rex", "main":"root", "dependencies":[
      "owner/plain.rex",
      {"source":"owner/helper.rex", "name":"helper", "main":"helper", "opts":{},
       "shell":{"fish":"hooks/helper.fish"}, "dependencies":[{"name":"child"}]}
    ]
  }]=])
  T.assert_eq(result[1], "owner/root.rex")
  T.assert_eq(result.source, nil)
  T.assert_eq(result.main, "root")
  T.assert_eq(result.dependencies[1], "owner/plain.rex")
  local helper = result.dependencies[2]
  T.assert_eq(helper[1], "owner/helper.rex")
  T.assert_eq(helper.source, nil)
  T.assert_eq(helper.name, "helper")
  T.assert_eq(helper.main, "helper")
  T.assert_eq(helper.shell.fish, "hooks/helper.fish")
  T.assert_eq(helper.dependencies[1].name, "child")
  T.assert_eq(decode('{"dependencies":"owner/helper.rex"}').dependencies, "owner/helper.rex")
end)

T.test("opts retain JSON data while shell and source policy remain with the sanitizer", function()
  local result = decode([=[{
    "source":"https://example.invalid/a.git", "opts":{
      "list":[true,false,0,-1.25e2,{},[]], "build":"ordinary option", "source":"option"
    }, "shell":{"custom":"../policy-is-checked-by-the-caller"}
  }]=])
  T.assert_eq(result.opts.list[1], true)
  T.assert_eq(result.opts.list[2], false)
  T.assert_eq(result.opts.list[4], -125)
  T.assert_eq(result.opts.build, "ordinary option")
  T.assert_eq(result.shell.custom, "../policy-is-checked-by-the-caller")
  T.assert_eq(result[1], "https://example.invalid/a.git")
end)

T.test("schema rejects unknown fields and executable or malformed declarations", function()
  for _, input in ipairs({
    "[]",
    '"root"',
    "false",
    "123",
    '{"1":"owner/helper"}',
    '{"url":"https://example.invalid"}',
    '{"build":"run"}',
    '{"config":true}',
    '{"name":false}',
    '{"main":[]}',
    '{"source":{}}',
    '{"source":""}',
    '{"name":""}',
    '{"opts":false}',
    '{"shell":[]}',
    '{"shell":{"fish":false}}',
    '{"dependencies":{}}',
    '{"dependencies":true}',
    '{"dependencies":""}',
    '{"dependencies":[""]}',
    '{"dependencies":[false]}',
    '{"dependencies":[[]]}',
    '{"dependencies":[{}]}',
    '{"dependencies":[{"opts":{}}]}',
    '{"dependencies":[{"source":"owner/helper","build":"run"}]}',
  }) do
    reject(input)
  end
end)

T.test("strict JSON rejects malformed syntax, null, duplicate keys and invalid numbers", function()
  for _, input in ipairs({
    "",
    " ",
    "return {}",
    "{} {}",
    "{",
    "{} trailing",
    "{/* comment */}",
    '{"opts":{"x":null}}',
    '{"ignored":null}',
    '{"dependencies":[null]}',
    '{"opts":{"x":01}}',
    '{"opts":{"x":-01}}',
    '{"opts":{"x":.5}}',
    '{"opts":{"x":+1}}',
    '{"opts":{"x":1.}}',
    '{"opts":{"x":1e}}',
    '{"opts":{"x":NaN}}',
    '{"opts":{"x":1e999}}',
    '{"opts":{"x":-1e999}}',
    '{"opts":{},}',
    '{"opts":[1,]}',
    '{"opts" {}}',
    '{"opts":{x:1}}',
    '{"opts":{"x":"raw\nline"}}',
    '{"opts":{"x":"raw\0byte"}}',
    '{"opts":{"x":"\\x"}}',
    '{"opts":{"x":"\\u12g4"}}',
    '{"name":"one","name":"two"}',
    '{"opts":{"x":1,"\\u0078":2}}',
    '{"opts":{"x":"unterminated}}',
  }) do
    reject(input)
  end
end)

T.test("UTF-8 and escaped Unicode must describe valid Unicode", function()
  local result = decode('{"opts":{"raw":"caf\195\169","escaped":"caf\\u00e9","astral":"\\ud83d\\ude00"}}')
  T.assert_eq(result.opts.raw, "caf\195\169")
  T.assert_eq(result.opts.escaped, result.opts.raw)
  T.assert_eq(result.opts.astral, "\240\159\152\128")
  for _, invalid in ipairs({ "\128", "\192\128", "\237\160\128", "\244\144\128\128", "\226\130" }) do
    reject('{"opts":{"x":"' .. invalid .. '"}}', "UTF-8")
  end
  for _, escaped in ipairs({ "\\ud800", "\\udc00", "\\ud800\\u0041" }) do
    reject('{"opts":{"x":"' .. escaped .. '"}}', "surrogate")
  end
end)

T.test("byte and container limits accept the boundary and refuse the next step", function()
  T.assert_eq(Manifest.MAX_BYTES, 16384)
  decode("{}" .. string.rep(" ", Manifest.MAX_BYTES - 2))
  reject("{}" .. string.rep(" ", Manifest.MAX_BYTES - 1), "16384 bytes")
  decode('{"opts":' .. string.rep("[", 15) .. "0" .. string.rep("]", 15) .. "}")
  reject('{"opts":' .. string.rep("[", 16) .. "0" .. string.rep("]", 16) .. "}", "16 container levels")
end)

T.test("value limit includes containers but excludes object keys", function()
  local values = {}
  for i = 1, 1022 do
    values[i] = "0"
  end
  decode('{"opts":[' .. table.concat(values, ",") .. "]}")
  values[#values + 1] = "0"
  reject('{"opts":[' .. table.concat(values, ",") .. "]}", "1024 values")
end)

T.test("dependency bound is document-wide and distinguishes ordinary opts data", function()
  local values = {}
  for i = 1, 128 do
    values[i] = '"owner/helper"'
  end
  decode('{"dependencies":[' .. table.concat(values, ",") .. "]}")
  values[#values + 1] = '"owner/helper"'
  reject('{"dependencies":[' .. table.concat(values, ",") .. "]}", "128 dependencies")
  decode('{"opts":{"dependencies":[' .. table.concat(values, ",") .. "]}}")
  values[129] = nil
  values[128] = '{"name":"parent","dependencies":"owner/child"}'
  reject('{"dependencies":[' .. table.concat(values, ",") .. "]}", "128 dependencies")
  values[127] = nil
  values[128] = nil
  values[127] = '{"name":"parent","dependencies":"owner/child"}'
  decode('{"dependencies":[' .. table.concat(values, ",") .. "]}")
  -- The 129th declaration must stop before its malformed contents are parsed.
  values[127] = '"owner/helper"'
  values[128] = '"owner/helper"'
  reject('{"dependencies":[' .. table.concat(values, ",") .. ',{"bad":]}]}', "128 dependencies")
end)

T.test("diagnostics never echo unknown keys, source URLs or option values", function()
  local secret = "https://user:credential@example.invalid/private"
  for _, input in ipairs({
    '{"' .. secret .. '":true}',
    '{"source":"' .. secret .. '","source":"other"}',
    '{"opts":{"' .. secret .. '":1,"' .. secret .. '":2}}',
    '{"source":"' .. secret .. '","opts":null}',
  }) do
    local result, err = Manifest.decode(input)
    T.assert_eq(result, nil)
    assert(err)
    T.assert_eq(err:find(secret, 1, true), nil)
    T.assert_eq(err:find("credential", 1, true), nil)
  end
end)

T.test("strict decoding bypasses native JSON and preserves legacy behavior", function()
  local saved_rex = rex
  rex = { json = {
    decode = function()
      error("native JSON must not parse a manifest")
    end,
  } }
  local ok, err = pcall(function()
    decode('{"opts":{"x":true}}')
    local null = {}
    local old = assert(Util.json_decode('{"x":null,"n":01,"duplicate":1,"duplicate":2}', { null = null }))
    T.assert_eq(old.x, null)
    T.assert_eq(old.n, 1)
    T.assert_eq(old.duplicate, 2)
    T.assert_eq(assert(Util.json_decode('"\\ud800"', { null = null })), "\239\191\189")
  end)
  rex = saved_rex
  assert(ok, err)
end)

T.finish()
