-- support/runner_core.lua: the pure half of tests/run.lua, checked directly (runner_spec checks the
-- whole runner through a child Neovim).

local core = require("support.runner_core")

---Decodes one UTF-8 character at `i` (the lead byte gives the length); nil when the bytes do not form one.
---@return integer? codepoint
---@return integer length
local function decode(s, i)
  local c = s:byte(i)
  local len = c < 0x80 and 1 or c < 0xE0 and 2 or c < 0xF0 and 3 or 4
  if i + len - 1 > #s then
    return nil, 1
  end
  local cp = len == 1 and c or len == 2 and c % 0x20 or len == 3 and c % 0x10 or c % 0x08
  for k = 1, len - 1 do
    cp = cp * 0x40 + s:byte(i + k) % 0x40
  end
  return cp, len
end

---The independent oracle: every character of `s` is in XML 1.0's Char production and written in
---shortest form (nr2char re-encodes the code point to the same bytes).
local function xml_chars_only(s)
  local i = 1
  while i <= #s do
    local cp, len = decode(s, i)
    if cp == nil then
      return false, ("truncated sequence at byte %d"):format(i)
    end
    local allowed = cp == 0x09 or cp == 0x0A or cp == 0x0D or (cp >= 0x20 and cp <= 0xD7FF)
      or (cp >= 0xE000 and cp <= 0xFFFD) or (cp >= 0x10000 and cp <= 0x10FFFF)
    if not allowed then
      return false, ("U+%04X at byte %d"):format(cp, i)
    end
    if vim.fn.nr2char(cp) ~= s:sub(i, i + len - 1) then
      return false, ("non-shortest form of U+%04X at byte %d"):format(cp, i)
    end
    i = i + len
  end
  return true
end

describe("runner_core.xml_safe_text", function()
  it("keeps text XML allows: ASCII, tab, line breaks and shortest-form UTF-8 of every length", function()
    local s = "a b\t\n\r ~ é € 𝄞 \u{D7FF} \u{E000} \u{FFFD} \u{10FFFF}"
    eq(s, core.xml_safe_text(s))
  end)

  it("escapes each byte of a control character, an overlong form, a surrogate or a noncharacter", function()
    local cases = {
      { "\0", "\\x00" },
      { "a\27b", "a\\x1bb" },
      { "\xC0\x80", "\\xc0\\x80" }, -- overlong NUL, two bytes
      { "\xE0\x80\x80", "\\xe0\\x80\\x80" }, -- overlong NUL, three bytes
      { "\xF0\x80\x80\x80", "\\xf0\\x80\\x80\\x80" }, -- overlong, four bytes
      { "\xED\xA0\x80", "\\xed\\xa0\\x80" }, -- U+D800, a UTF-16 surrogate
      { "\xED\xBF\xBF", "\\xed\\xbf\\xbf" }, -- U+DFFF
      { "\xEF\xBF\xBE", "\\xef\\xbf\\xbe" }, -- U+FFFE
      { "\xEF\xBF\xBF", "\\xef\\xbf\\xbf" }, -- U+FFFF
      { "\xF4\x90\x80\x80", "\\xf4\\x90\\x80\\x80" }, -- past U+10FFFF
      { "\xF5\x80\x80\x80", "\\xf5\\x80\\x80\\x80" }, -- a lead byte no sequence starts with
      { "\xE2\x82", "\\xe2\\x82" }, -- a sequence cut short
      { "\x80x", "\\x80x" }, -- a stray continuation byte
    }
    for _, c in ipairs(cases) do
      eq(c[2], core.xml_safe_text(c[1]), vim.inspect(c[1]))
    end
  end)

  it("answers only XML 1.0 characters in shortest form for any byte string, and keeps a safe one whole", function()
    property(function(rand)
      local bytes = {}
      for i = 1, rand(0, 24) do
        -- bias toward the bytes that open and continue multi-byte sequences
        bytes[i] = rand() < 0.5 and rand(0x80, 0xFF) or rand(0, 0x7F)
      end
      return string.char(unpack(bytes))
    end, function(s)
      local out = core.xml_safe_text(s)
      local ok, why = xml_chars_only(out)
      truthy(ok, why)
      eq(out, core.xml_safe_text(out), "a safe text passes through unchanged")
    end)
  end)
end)

describe("runner_core.parse_args", function()
  it("reads --all, files, --junit and --filter", function()
    eq({ junit = "r.xml", filter = "x", selection = { kind = "all" } }, core.parse_args({ "--junit", "r.xml", "--filter", "x", "--all" }))
    eq({ selection = { kind = "files", files = { "a_spec.lua", "b_spec.lua" } } }, core.parse_args({ "a_spec.lua", "b_spec.lua" }))
    eq({ selection = { kind = "none" } }, core.parse_args({}))
  end)

  it("names the usage error", function()
    local cases = {
      { { "--junit" }, "--junit needs a value" },
      { { "--filter", "" }, "--filter needs a value" },
      { { "--junit", "a", "--junit", "b" }, "--junit given twice" },
      { { "-x" }, "unknown option -x" },
      { { "--all", "a_spec.lua" }, "pass --all or spec files, not both" },
    }
    for _, c in ipairs(cases) do
      local invocation, e = core.parse_args(c[1])
      eq(nil, invocation)
      eq(c[2], e)
    end
  end)
end)

describe("runner_core.parse_count", function()
  it("answers the default when unset or empty, the integer otherwise, and an error below min or fractional", function()
    eq(7, core.parse_count("N", nil, 7, 1))
    eq(7, core.parse_count("N", "", 7, 1))
    eq(3, core.parse_count("N", "3", 7, 1))
    local n, e = core.parse_count("N", "0", 7, 1)
    eq({ nil, 'N must be an integer >= 1, got "0"' }, { n, e })
    eq({ nil, 'N must be an integer >= 0, got "1.5"' }, { core.parse_count("N", "1.5", 7, 0) })
    eq({ nil, 'N must be an integer >= 0, got "x"' }, { core.parse_count("N", "x", 7, 0) })
  end)
end)

describe("runner_core.junit_xml", function()
  it("is the empty report for no suite", function()
    eq(core.EMPTY_REPORT, core.junit_xml({}))
  end)

  it("counts a load error as an error, a failure as a failure and a pending case as skipped, per suite and in total", function()
    local xml = core.junit_xml({
      {
        file = "tests/a_spec.lua",
        seconds = 1,
        cases = {
          { name = "ok", seconds = 0, outcome = "passed" },
          { name = "bad", seconds = 0, outcome = "failed", message = "boom\ntrace" },
          { name = "later", seconds = 0, outcome = "pending", message = "root" },
        },
      },
      { file = "tests/b_spec.lua", seconds = 0, cases = { { name = "tests/b_spec.lua", seconds = 0, outcome = "load_error", message = "nope" } } },
    })
    truthy(xml:find('<testsuites tests="4" failures="1" errors="1" skipped="1"', 1, true), xml)
    truthy(xml:find('name="tests/a_spec.lua" file="tests/a_spec.lua" tests="3" failures="1" errors="0" skipped="1"', 1, true), xml)
    truthy(xml:find('name="tests/b_spec.lua" file="tests/b_spec.lua" tests="1" failures="0" errors="1" skipped="0"', 1, true), xml)
    truthy(xml:find('<failure message="boom">boom\ntrace</failure>', 1, true), xml)
    truthy(xml:find('<error message="nope">nope</error>', 1, true), xml)
    truthy(xml:find('<skipped message="root"/>', 1, true), xml)
  end)

  it("escapes markup and control bytes in names and messages", function()
    local xml = core.junit_xml({
      { file = "t", seconds = 0, cases = { { name = 'a<b>&"\'', seconds = 0, outcome = "failed", message = "x\27<y>" } } },
    })
    truthy(xml:find('name="a&lt;b&gt;&amp;&quot;&apos;"', 1, true), xml)
    truthy(xml:find('<failure message="x\\x1b&lt;y&gt;">x\\x1b&lt;y&gt;</failure>', 1, true), xml)
  end)
end)

describe("runner_core paths", function()
  it("makes a path in the checkout repo-relative and leaves one outside it", function()
    eq("tests/a_spec.lua", core.display_path("/r", "/r/tests/a_spec.lua"))
    eq("/rx/tests/a_spec.lua", core.display_path("/r", "/rx/tests/a_spec.lua"))
  end)

  it("collects specs under tests/ outside tests/deps and tests/support", function()
    eq(true, core.collectable("tests/core/a_spec.lua"))
    eq(false, core.collectable("tests/deps/x/a_spec.lua"))
    eq(false, core.collectable("tests/support/a_spec.lua"))
    eq(false, core.collectable("lua/a_spec.lua"))
  end)
end)
