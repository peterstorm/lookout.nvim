-- core/sha256: SHA-256 (FIPS 180-4) in pure Lua over LuaJIT's `bit`. Branch-derived review keys take
-- their 8-hex suffix from it (AD-8); INV-1 keeps Neovim's built-in sha256() out of the core.
--
-- Arithmetic: `bit` works on signed 32-bit integers, and `bit.tobit` reduces any exact double modulo
-- 2^32, so a sum of a few words wrapped by `tobit` is addition mod 2^32.

local bit = require("bit")
local band, bnot, bor, bxor, lshift, rshift, ror, tobit, tohex =
  bit.band, bit.bnot, bit.bor, bit.bxor, bit.lshift, bit.rshift, bit.ror, bit.tobit, bit.tohex
local byte, char, rep = string.byte, string.char, string.rep

local M = {}

-- Round constants: the first 32 bits of the fractional parts of the cube roots of the first 64 primes.
local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

-- Initial hash value: the first 32 bits of the fractional parts of the square roots of the first 8 primes.
local H0 = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }

---The message followed by FIPS 180-4 §5.1.1 padding: 0x80, zeros, and the bit length as a 64-bit
---big-endian integer, so the result is a whole number of 64-byte blocks.
---@param message string
---@return string
local function pad(message)
  local bits = #message * 8
  local high, low = math.floor(bits / 0x100000000), bits % 0x100000000
  local zeros = (55 - #message) % 64
  return message
    .. "\128"
    .. rep("\0", zeros)
    .. char(
      band(rshift(high, 24), 0xff), band(rshift(high, 16), 0xff), band(rshift(high, 8), 0xff), band(high, 0xff),
      band(rshift(low, 24), 0xff), band(rshift(low, 16), 0xff), band(rshift(low, 8), 0xff), band(low, 0xff)
    )
end

---Runs the compression function over the 64-byte block at `offset` (1-based), updating `h` in place.
---@param h integer[] the eight working hash words
---@param w integer[] scratch for the 64-word message schedule
---@param s string the padded message
---@param offset integer
local function compress(h, w, s, offset)
  for i = 1, 16 do
    local a, b, c, d = byte(s, offset + (i - 1) * 4, offset + i * 4 - 1)
    w[i] = bor(lshift(a, 24), lshift(b, 16), lshift(c, 8), d)
  end
  for i = 17, 64 do
    local w15, w2 = w[i - 15], w[i - 2]
    local s0 = bxor(ror(w15, 7), ror(w15, 18), rshift(w15, 3))
    local s1 = bxor(ror(w2, 17), ror(w2, 19), rshift(w2, 10))
    w[i] = tobit(w[i - 16] + s0 + w[i - 7] + s1)
  end

  local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
  for i = 1, 64 do
    local S1 = bxor(ror(e, 6), ror(e, 11), ror(e, 25))
    local ch = bxor(band(e, f), band(bnot(e), g))
    local t1 = hh + S1 + ch + K[i] + w[i]
    local S0 = bxor(ror(a, 2), ror(a, 13), ror(a, 22))
    local maj = bxor(band(a, b), band(a, c), band(b, c))
    hh, g, f, e = g, f, e, tobit(d + t1)
    d, c, b, a = c, b, a, tobit(t1 + S0 + maj)
  end

  h[1], h[2], h[3], h[4] = tobit(h[1] + a), tobit(h[2] + b), tobit(h[3] + c), tobit(h[4] + d)
  h[5], h[6], h[7], h[8] = tobit(h[5] + e), tobit(h[6] + f), tobit(h[7] + g), tobit(h[8] + hh)
end

---The SHA-256 digest of `message` (any bytes) as 64 lowercase hex digits.
---@param message string
---@return string
function M.hex(message)
  if type(message) ~= "string" then
    error(("sha256.hex expects a string, got %s"):format(type(message)), 2)
  end
  local s = pad(message)
  local h, w = { unpack(H0) }, {}
  for offset = 1, #s, 64 do
    compress(h, w, s, offset)
  end
  local out = {}
  for i = 1, 8 do
    out[i] = tohex(h[i], 8)
  end
  return table.concat(out)
end

return M
