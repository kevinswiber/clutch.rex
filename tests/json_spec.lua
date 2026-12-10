-- The pure-Lua JSON decoder (`Util.json_decode` with `null` or `members`), which reads the
-- lockfile: strings decode to the UTF-8 they stand for, values keep their shape, and `members`
-- gives each top-level member's text exactly as written.
--
--   tests/run.sh rex tests/json_spec.lua
--   luajit tests/json_spec.lua
--   lua5.4 tests/json_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Util = require("clutch.core.util")
local T = require("helpers.build").new("json")

io.stderr:write("Running clutch.rex JSON decoder tests in " .. _VERSION .. "...\n")

local NULL = setmetatable({}, {
  __tostring = function()
    return "null"
  end,
})

--- Decode with our own decoder (as the lockfile is read), failing the test on an error.
local function decode(str, members)
  local val, err = Util.json_decode(str, { null = NULL, members = members })
  T.assert_true(err == nil, "decoding " .. str .. ": " .. tostring(err))
  return val
end

T.test("\\u escapes decode to UTF-8", function()
  T.assert_eq(decode('"caf\\u00e9"'), "caf\195\169")
  T.assert_eq(decode('"\\u0041\\u007f"'), "A\127")
  T.assert_eq(decode('"\\u00A9"'), "\194\169", "upper-case hex")
  T.assert_eq(decode('"\\u20ac"'), "\226\130\172", "three bytes")
  T.assert_eq(decode('"\\uffff"'), "\239\191\191")
  T.assert_eq(decode('"\\u0000"'), "\0")
  T.assert_eq(decode('"caf\195\169"'), "caf\195\169", "raw UTF-8 passes through")
end)

T.test("surrogate pairs decode to one four-byte character", function()
  T.assert_eq(decode('"\\ud83d\\ude00"'), "\240\159\152\128", "U+1F600")
  T.assert_eq(decode('"\\uD800\\uDC00"'), "\240\144\128\128", "U+10000")
  T.assert_eq(decode('"\\udbff\\udfff"'), "\244\143\191\191", "U+10FFFF")
end)

T.test("a lone surrogate decodes to U+FFFD", function()
  local fffd = "\239\191\189"
  T.assert_eq(decode('"a\\ud83db"'), "a" .. fffd .. "b", "high alone")
  T.assert_eq(decode('"a\\ude00b"'), "a" .. fffd .. "b", "low alone")
  T.assert_eq(decode('"\\ud83d\\u0041"'), fffd .. "A", "high then not a low")
  T.assert_eq(decode('"\\ud83d"'), fffd, "high at the end")
  T.assert_eq(decode('"\\ude00\\ud83d"'), fffd .. fffd, "low then high")
end)

T.test("escapes", function()
  T.assert_eq(decode('"\\"\\\\\\/\\b\\f\\n\\r\\t"'), '"\\/\b\f\n\r\t')
  T.assert_eq(decode('"a\\nb\\u0063"'), "a\nbc")
  T.assert_eq(decode('""'), "")
  for _, bad in ipairs({ '"\\x"', '"\\u12"', '"\\u12g4"', '"abc', '"\\' }) do
    local val, err = Util.json_decode(bad, { null = NULL })
    T.assert_true(val == nil and err ~= nil, bad .. " must fail: " .. Util.inspect(val))
  end
end)

T.test("nested arrays and objects keep their shape", function()
  local v = decode('{ "a": [1, [2, 3], { "b": [] }], "c": { "d": { "e": null } }, "f": [] , "g": {} }')
  T.assert_eq(#v.a, 3)
  T.assert_eq(v.a[2][2], 3)
  T.assert_eq(type(v.a[3].b), "table")
  T.assert_eq(next(v.a[3].b), nil)
  T.assert_eq(v.c.d.e, NULL)
  T.assert_eq(decode("[]") ~= nil and next(decode("[]")), nil)
  T.assert_eq(next(decode("{}")), nil)
  T.assert_eq(decode("[null, true, false]")[1], NULL)
  T.assert_eq(decode(" \n\t[ 1 , 2 ]\r\n ")[2], 2)
  for _, bad in ipairs({ "[1,", "[1 2]", '{"a" 1}', '{"a":1,}', "{1:2}", "[1] x", "", "nul" }) do
    local val, err = Util.json_decode(bad, { null = NULL })
    T.assert_true(val == nil and err ~= nil, bad .. " must fail: " .. Util.inspect(val))
  end
end)

T.test("numbers", function()
  T.assert_eq(decode("0"), 0)
  T.assert_eq(decode("-12"), -12)
  T.assert_eq(decode("3.25"), 3.25)
  T.assert_eq(decode("-0.5"), -0.5)
  T.assert_eq(decode("1e3"), 1000)
  T.assert_eq(decode("2E-2"), 0.02)
  T.assert_eq(decode("1.5e+2"), 150)
  T.assert_eq(decode("9007199254740993") > 9007199254740990, true, "beyond 2^53 is still a number")
  T.assert_eq(type(decode("123456789012345678901234567890")), "number")
  for _, bad in ipairs({ "-", "1.", ".5", "1e", "+1", "1e+" }) do
    local val, err = Util.json_decode(bad, { null = NULL })
    T.assert_true(val == nil and err ~= nil, bad .. " must fail: " .. Util.inspect(val))
  end
end)

T.test("members gives each top-level member's text as written", function()
  local src = '{ "a": [ ], "b" :{"x": 12345678901234567890123, "y": "caf\\u00e9"} ,\n'
    .. '  "c": null, "d": "s\\"q", "e": -1.5e10, "f": {\n    "g": []\n  } }'
  local members = {}
  local v = decode(src, members)
  T.assert_eq(members.a, "[ ]")
  T.assert_eq(members.b, '{"x": 12345678901234567890123, "y": "caf\\u00e9"}')
  T.assert_eq(members.c, "null")
  T.assert_eq(members.d, '"s\\"q"')
  T.assert_eq(members.e, "-1.5e10")
  T.assert_eq(members.f, '{\n    "g": []\n  }')
  T.assert_eq(members.g, nil, "only the top level")
  T.assert_eq(v.b.y, "caf\195\169")
  -- Not an object: nothing to fill in.
  local none = {}
  decode('[{ "a": 1 }]', none)
  T.assert_eq(next(none), nil)
end)

T.finish()
