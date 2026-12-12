-- SHA-256 of a short text, in plain Lua arithmetic.
--
-- For the one place that needs a digest while the config loads, where no command may be
-- started: the name of the record Rex reads (`clutch.core.source`, docs/decisions.md 32).
-- Lua 5.1 has no bitwise operators, so a 32-bit word is a number here, and `and` and `xor` go
-- through a table four bits at a time. That takes about 4 ms for each 1000 bytes under Rex.
-- Anything large, and any file, is hashed with the system's tool instead (`Shell.sha256`).
local floor = math.floor

---@class ClutchCoreSha256
local M = {}

-- `a xor b` and `a and b` for two numbers of four bits, at `a * 16 + b + 1`.
local XOR4, AND4 = {}, {}
for a = 0, 15 do
  for b = 0, 15 do
    local xor, both, bit, x, y = 0, 0, 1, a, b
    for _ = 1, 4 do
      local xb, yb = x % 2, y % 2
      if xb ~= yb then
        xor = xor + bit
      end
      if xb == 1 and yb == 1 then
        both = both + bit
      end
      x, y, bit = (x - xb) / 2, (y - yb) / 2, bit * 2
    end
    XOR4[a * 16 + b + 1], AND4[a * 16 + b + 1] = xor, both
  end
end

--- `a and b` for two 32-bit words.
local function band(a, b)
  local result, place = 0, 1
  for _ = 1, 8 do
    local x, y = a % 16, b % 16
    result = result + AND4[x * 16 + y + 1] * place
    a, b, place = (a - x) / 16, (b - y) / 16, place * 16
  end
  return result
end

--- `a xor b xor c` for three 32-bit words.
local function xor3(a, b, c)
  local result, place = 0, 1
  for _ = 1, 8 do
    local x, y, z = a % 16, b % 16, c % 16
    result = result + XOR4[XOR4[x * 16 + y + 1] * 16 + z + 1] * place
    a, b, c, place = (a - x) / 16, (b - y) / 16, (c - z) / 16, place * 16
  end
  return result
end

--- `x` rotated right by `n` bits.
local function rotr(x, n)
  local low = x % 2 ^ n
  return (x - low) / 2 ^ n + low * 2 ^ (32 - n)
end

local K = {
  0x428a2f98,
  0x71374491,
  0xb5c0fbcf,
  0xe9b5dba5,
  0x3956c25b,
  0x59f111f1,
  0x923f82a4,
  0xab1c5ed5,
  0xd807aa98,
  0x12835b01,
  0x243185be,
  0x550c7dc3,
  0x72be5d74,
  0x80deb1fe,
  0x9bdc06a7,
  0xc19bf174,
  0xe49b69c1,
  0xefbe4786,
  0x0fc19dc6,
  0x240ca1cc,
  0x2de92c6f,
  0x4a7484aa,
  0x5cb0a9dc,
  0x76f988da,
  0x983e5152,
  0xa831c66d,
  0xb00327c8,
  0xbf597fc7,
  0xc6e00bf3,
  0xd5a79147,
  0x06ca6351,
  0x14292967,
  0x27b70a85,
  0x2e1b2138,
  0x4d2c6dfc,
  0x53380d13,
  0x650a7354,
  0x766a0abb,
  0x81c2c92e,
  0x92722c85,
  0xa2bfe8a1,
  0xa81a664b,
  0xc24b8b70,
  0xc76c51a3,
  0xd192e819,
  0xd6990624,
  0xf40e3585,
  0x106aa070,
  0x19a4c116,
  0x1e376c08,
  0x2748774c,
  0x34b0bcb5,
  0x391c0cb3,
  0x4ed8aa4a,
  0x5b9cca4f,
  0x682e6ff3,
  0x748f82ee,
  0x78a5636f,
  0x84c87814,
  0x8cc70208,
  0x90befffa,
  0xa4506ceb,
  0xbef9a3f7,
  0xc67178f2,
}

local WORD = 2 ^ 32

--- The SHA-256 of `text`, in lowercase hexadecimal.
---@param text string
---@return string
function M.hex(text)
  local len = #text
  -- A 1 bit, zeros up to 8 bytes short of a block, and the length in bits. Its upper half is
  -- always zero here: this is for texts of some thousands of bytes.
  text = text
    .. "\128"
    .. ("\0"):rep((55 - len) % 64 + 4)
    .. string.char(floor(len / 2 ^ 21) % 256, floor(len / 2 ^ 13) % 256, floor(len / 2 ^ 5) % 256, len * 8 % 256)

  local h = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
  local w = {}
  for at = 1, #text, 64 do
    for i = 1, 16 do
      local b1, b2, b3, b4 = text:byte(at + i * 4 - 4, at + i * 4 - 1)
      w[i] = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
    end
    for i = 17, 64 do
      local x, y = w[i - 15], w[i - 2]
      local s0 = xor3(rotr(x, 7), rotr(x, 18), floor(x / 8))
      local s1 = xor3(rotr(y, 17), rotr(y, 19), floor(y / 1024))
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % WORD
    end

    local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
    for i = 1, 64 do
      -- ch is (e and f) xor ((not e) and g). The two parts share no bit, so xor is a sum.
      local ch = band(e, f) + band(WORD - 1 - e, g)
      local t1 = hh + xor3(rotr(e, 6), rotr(e, 11), rotr(e, 25)) + ch + K[i] + w[i]
      -- maj is (a and b) xor (c and (a xor b)), again a sum; a xor b is a + b - 2 (a and b).
      local ab = band(a, b)
      local t2 = xor3(rotr(a, 2), rotr(a, 13), rotr(a, 22)) + ab + band(c, a + b - 2 * ab)
      hh, g, f, e, d, c, b, a = g, f, e, (d + t1) % WORD, c, b, a, (t1 + t2) % WORD
    end
    h[1], h[2], h[3], h[4] = (h[1] + a) % WORD, (h[2] + b) % WORD, (h[3] + c) % WORD, (h[4] + d) % WORD
    h[5], h[6], h[7], h[8] = (h[5] + e) % WORD, (h[6] + f) % WORD, (h[7] + g) % WORD, (h[8] + hh) % WORD
  end

  local out = {}
  for i = 1, 8 do
    out[i] = ("%04x%04x"):format(floor(h[i] / 65536), h[i] % 65536)
  end
  return table.concat(out)
end

return M
