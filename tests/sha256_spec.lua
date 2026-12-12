-- `clutch.core.sha256`: SHA-256 in plain Lua arithmetic, for the name of the record a config
-- load has Rex read (`clutch.core.source`), where no command may be started to hash it.
--
--   tests/run.sh rex tests/sha256_spec.lua
--   luajit tests/sha256_spec.lua
--   lua5.4 tests/sha256_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Sha256 = require("clutch.core.sha256")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("sha256")

io.stderr:write("Running clutch.rex sha256 tests in " .. _VERSION .. "...\n")

T.test("the digests of the standard's own examples", function()
  -- FIPS 180-4's examples, and the empty text.
  T.assert_eq(Sha256.hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
  T.assert_eq(Sha256.hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  T.assert_eq(
    Sha256.hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
  )
  T.assert_eq(
    Sha256.hex(
      "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"
    ),
    "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"
  )
  T.assert_eq(Sha256.hex(("a"):rep(1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
end)

-- The padding changes shape where a text fills a 64-byte block to within 9 bytes, and the
-- bytes are every value there is. The system's tool is the judge.
T.test("the same digest as the system's tool, for every length around a block and every byte", function()
  local path = Util.join(T.tmp, "text")
  assert(Fs.write_file(path, "probe"))
  if not Shell.sha256(path) then
    io.stderr:write("  SKIP  no SHA-256 tool on this system\n")
    return
  end
  local bytes = {}
  for i = 0, 255 do
    bytes[#bytes + 1] = string.char(i)
  end
  local all = table.concat(bytes)
  local texts = { all, all:rep(5) }
  for _, len in ipairs({ 1, 54, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 200 }) do
    texts[#texts + 1] = all:rep(2):sub(7, 6 + len)
  end
  for _, text in ipairs(texts) do
    assert(Fs.write_file(path, text))
    T.assert_eq(Sha256.hex(text), Shell.sha256(path), "a text of " .. #text .. " bytes")
  end
end)

T.finish()
