-- core/sha256: pure SHA-256 (FIPS 180-4) over LuaJIT `bit`, for branch-derived review keys (AD-8).
-- INV-1 keeps vim.fn.sha256 out of the core; this spec may use it as the oracle.

local sha256 = require("lookout.core.sha256")

---A string of `len` bytes drawn from the full 0..255 range, NUL and high bytes included.
local function bytes(rand, len)
  local out = {}
  for i = 1, len do
    out[i] = string.char(rand(0, 255))
  end
  return table.concat(out)
end

describe("sha256.hex", function()
  describe("NIST FIPS 180-4 / CAVS vectors", function()
    it("hashes the empty message", function()
      eq("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", sha256.hex(""))
    end)

    it('hashes "abc" (one block)', function()
      eq("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", sha256.hex("abc"))
    end)

    it("hashes the 448-bit message (padding spills into a second block)", function()
      eq(
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
        sha256.hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
      )
    end)

    it("hashes the 896-bit message", function()
      eq(
        "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1",
        sha256.hex(
          "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"
        )
      )
    end)

    it('hashes one million "a" (many blocks)', function()
      eq("cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0", sha256.hex(("a"):rep(1000000)))
    end)

    it("hashes the one-byte message 0xbd (CAVS SHA256ShortMsg)", function()
      eq("68325720aabd7c82f30f554b313d0570c95accbb7dc4b5aae11204c08ffe732b", sha256.hex("\189"))
    end)
  end)

  it("hashes the quick brown fox", function()
    eq(
      "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592",
      sha256.hex("The quick brown fox jumps over the lazy dog")
    )
  end)

  it("hashes a git branch name with slashes and UTF-8", function()
    local branch = "feature/løft-x"
    eq(vim.fn.sha256(branch), sha256.hex(branch))
  end)

  it("hashes every length across the padding boundaries (0..130 bytes)", function()
    for len = 0, 130 do
      local s = ("x"):rep(len)
      eq(vim.fn.sha256(s), sha256.hex(s), ("length %d"):format(len))
    end
  end)

  it("always returns 64 lowercase hex digits", function()
    property(function(rand)
      return bytes(rand, rand(0, 200))
    end, function(s)
      local digest = sha256.hex(s)
      truthy(digest:match("^" .. ("[0-9a-f]"):rep(64) .. "$"), "not 64 lowercase hex digits: " .. digest)
    end)
  end)

  it("hashes messages holding NUL bytes", function()
    eq("6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d", sha256.hex("\0"))
    eq("66a2256f272ef4528aa5f2685496a4412d81f1560ad6b1a16bec1560cf23c85d", sha256.hex("a\0b\0\0c"))
  end)

  it("agrees with Neovim's sha256 on arbitrary bytes", function()
    -- Neovim 0.10 hands vim.fn a Lua string holding NUL as a Blob, which its sha256() refuses (E976);
    -- there the oracle sees NUL-free bytes, and the known answers above hold NUL.
    local oracle_takes_nul = pcall(vim.fn.sha256, "\0")
    property(function(rand)
      local s = bytes(rand, rand(0, 300))
      return oracle_takes_nul and s or (s:gsub("%z", "\1"))
    end, function(s)
      eq(vim.fn.sha256(s), sha256.hex(s))
    end)
  end)

  it("is deterministic", function()
    property(function(rand)
      return bytes(rand, rand(0, 100))
    end, function(s)
      eq(sha256.hex(s), sha256.hex(s))
    end)
  end)

  it("refuses a non-string message", function()
    truthy(not pcall(sha256.hex, 42), "accepted a number")
    truthy(not pcall(sha256.hex, nil), "accepted nil")
  end)
end)
