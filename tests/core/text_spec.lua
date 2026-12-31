-- core/text: the pure text cleaners behind every screen and notification line (AD-8).
--   sanitize   strips control characters but \t (C0, DEL, C1); line breaks become one space each
--   single_line one line: every whitespace run, line breaks included, becomes one space, ends trimmed
--   clean       sanitize, then single_line
--   short_sha   a commit id's first 7 characters
--   fence_for  a backtick fence longer than any backtick run in the text
--   range      the lines of a place: `n`, or `first-last`
--   key_hints, key_title  how a float names its bound keys

---Whether s holds a control character (C0, DEL, a UTF-8 C1); these checks pass { tab = true }, as text
---keeps its tabs.
local has_control = require("support.display").has_control

---True when s holds a line break single_line must remove (LF, CR, VT, FF, NEL, U+2028, U+2029).
local function has_break(s)
  return s:find("[\n\r\v\f]") ~= nil or s:find("\194\133", 1, true) ~= nil or s:find("\226\128[\168\169]") ~= nil
end

-- Pieces with no control character and no line break; any concatenation is already clean.
local SAFE = { "a", "Z", "0", " ", "\t", "é", "→", "⎇", "`", "```", "-", "#", "€", "\194\160" }
-- Control characters that are not line breaks: sanitize deletes them.
local DELETED = { "\0", "\1", "\7", "\8", "\27", "\r", "\31", "\127", "\194\128", "\194\155", "\194\159" }
-- Hostile pieces: everything above plus line breaks, escape sequences and raw bytes.
local HOSTILE = vim.list_extend(vim.list_extend(vim.deepcopy(SAFE), DELETED), {
  "\n",
  "\r\n",
  "\v",
  "\f",
  "\194\133",
  "\226\128\168",
  "\226\128\169",
  "\27[31m",
  "\27]8;;http://x\7",
  "\194",
  "\226\128",
})

---@param rand fun(m?: integer, n?: integer): number
---@param pool string[]
---@param max integer
local function gen_from(rand, pool, max)
  local parts = {}
  for i = 1, rand(0, max) do
    parts[i] = pool[rand(1, #pool)]
  end
  return table.concat(parts)
end

---Any byte string, including invalid UTF-8.
local function gen_bytes(rand)
  local parts = {}
  for i = 1, rand(0, 30) do
    parts[i] = rand(1, 3) == 1 and string.char(rand(0, 255)) or HOSTILE[rand(1, #HOSTILE)]
  end
  return table.concat(parts)
end

describe("text.sanitize", function()
  it("deletes ESC, CR, NUL, DEL and C1 controls", function()
    local text = require("lookout.core.text")
    eq("a[31mb", text.sanitize("a\27[31mb"))
    eq("ab", text.sanitize("a\rb"))
    eq("ab", text.sanitize("a\0b"))
    eq("ab", text.sanitize("a\127b"))
    eq("ab", text.sanitize("a\194\155b"))
    eq("ab", text.sanitize("a\194\128\194\159b"))
  end)

  it("keeps tabs", function()
    local text = require("lookout.core.text")
    eq("a\tb\t", text.sanitize("a\tb\t"))
  end)

  it("turns each line break into one space, CRLF included", function()
    local text = require("lookout.core.text")
    eq("a b", text.sanitize("a\nb"))
    eq("a b", text.sanitize("a\r\nb"))
    eq("a b c d", text.sanitize("a\vb\fc\194\133d"))
    eq("a  b", text.sanitize("a\n\nb"))
  end)

  it("drops a CR left at the end of a CRLF line", function()
    local text = require("lookout.core.text")
    eq("local x = 1", text.sanitize("local x = 1\r"))
  end)

  it("keeps multi-byte characters whose continuation bytes fall in 0x80..0x9F", function()
    local text = require("lookout.core.text")
    -- → is E2 86 92, ⎇ is E2 8E 87, € is E2 82 AC: continuation bytes a naive C1 strip would eat
    eq("→ ⎇ € é", text.sanitize("→ ⎇ € é"))
  end)

  it("strips a C1 control formed only after removing another one", function()
    local text = require("lookout.core.text")
    eq("", text.sanitize("\194\194\128\128"))
    eq("", text.sanitize("\194\1\155"))
  end)

  it("property: leaves no control character but \\t", function()
    local text = require("lookout.core.text")
    property(gen_bytes, function(s)
      truthy(not has_control(text.sanitize(s), { tab = true }), "control character left in " .. vim.inspect(text.sanitize(s)))
    end)
  end)

  it("property: is idempotent", function()
    local text = require("lookout.core.text")
    property(gen_bytes, function(s)
      local once = text.sanitize(s)
      eq(once, text.sanitize(once))
    end)
  end)

  it("property: changes nothing in clean text", function()
    local text = require("lookout.core.text")
    property(function(rand)
      return gen_from(rand, SAFE, 20)
    end, function(s)
      eq(s, text.sanitize(s))
    end)
  end)

  it("property: deleting a control character joins its neighbours untouched", function()
    local text = require("lookout.core.text")
    property(function(rand)
      return { gen_from(rand, SAFE, 10), DELETED[rand(1, #DELETED)], gen_from(rand, SAFE, 10) }
    end, function(case)
      eq(case[1] .. case[3], text.sanitize(case[1] .. case[2] .. case[3]))
    end)
  end)
end)

describe("text.clean", function()
  it("makes text one line without control characters, at any length", function()
    local text = require("lookout.core.text")
    eq("refused because[2J locked", text.clean("refused\nbecause\27[2J\tlocked\r\n"))
    local long = ("x"):rep(1000)
    eq(long, text.clean(long))
  end)

  it("property: is single_line of sanitize, and idempotent", function()
    local text = require("lookout.core.text")
    property(gen_bytes, function(s)
      local once = text.clean(s)
      eq(text.single_line(text.sanitize(s)), once)
      eq(once, text.clean(once))
    end)
  end)
end)

describe("text.short_sha", function()
  it("is a commit id's first 7 characters, of either hash", function()
    local text = require("lookout.core.text")
    eq({ "abcdef0", "abcdef0" }, { text.short_sha("abcdef0" .. ("1"):rep(33)), text.short_sha("abcdef0" .. ("1"):rep(57)) })
  end)
end)

describe("text.single_line", function()
  it("joins lines with one space and trims the ends", function()
    local text = require("lookout.core.text")
    eq("fix the parser and the tests", text.single_line("  fix the parser\n\n  and the tests\r\n"))
  end)

  it("treats CR, VT, FF, NEL, U+2028 and U+2029 as line breaks", function()
    local text = require("lookout.core.text")
    eq("a b c d e f g", text.single_line("a\rb\vc\fd\194\133e\226\128\168f\226\128\169g"))
  end)

  it("collapses each whitespace run to one space", function()
    local text = require("lookout.core.text")
    eq("a b c", text.single_line("a  b\t\tc"))
    eq("a b", text.single_line(text.sanitize("a\r\n  b")))
  end)

  it("gives the empty string for blank text", function()
    local text = require("lookout.core.text")
    eq("", text.single_line(" \n\t\r\n "))
  end)

  it("property: leaves no line break and no whitespace at either end", function()
    local text = require("lookout.core.text")
    property(gen_bytes, function(s)
      local line = text.single_line(s)
      truthy(not has_break(line), "line break left in " .. vim.inspect(line))
      truthy(not line:find("^%s") and not line:find("%s$"), "untrimmed " .. vim.inspect(line))
      truthy(not line:find("%s%s"), "whitespace run left in " .. vim.inspect(line))
    end)
  end)

  it("property: is idempotent", function()
    local text = require("lookout.core.text")
    property(gen_bytes, function(s)
      local once = text.single_line(s)
      eq(once, text.single_line(once))
    end)
  end)

  it("property: after sanitize, one line with no control character but \\t", function()
    local text = require("lookout.core.text")
    property(gen_bytes, function(s)
      local line = text.single_line(text.sanitize(s))
      truthy(not has_control(line, { tab = true }) and not has_break(line), "unclean " .. vim.inspect(line))
    end)
  end)
end)

describe("text.fence_for", function()
  it("is three backticks for text without a backtick run of three", function()
    local text = require("lookout.core.text")
    eq("```", text.fence_for(""))
    eq("```", text.fence_for("use `x` and ``y``"))
  end)

  it("is one backtick longer than the longest run", function()
    local text = require("lookout.core.text")
    eq("````", text.fence_for("```lua\nx\n```"))
    eq("```````", text.fence_for("a ``` b `````` c"))
  end)

  it("property: only backticks, at least three, never found inside the text", function()
    local text = require("lookout.core.text")
    property(function(rand)
      local parts = {}
      for i = 1, rand(0, 12) do
        parts[i] = rand(1, 2) == 1 and ("`"):rep(rand(1, 9)) or HOSTILE[rand(1, #HOSTILE)]
      end
      return table.concat(parts)
    end, function(s)
      local fence = text.fence_for(s)
      truthy(fence:find("^```+$"), "not a fence: " .. vim.inspect(fence))
      truthy(not s:find(fence, 1, true), "fence " .. fence .. " occurs in the text")
    end)
  end)
end)

describe("text.range", function()
  it("is the line of a one-line range, and first-last of any other", function()
    local text = require("lookout.core.text")
    eq({ "7", "7-9" }, { text.range({ first = 7, last = 7 }), text.range({ first = 7, last = 9 }) })
  end)
end)

describe("text.key_hints and key_title", function()
  local ACTIONS = { { "send", "send" }, { "resolve", "unresolve" }, { "close", "close" } }

  it("name each bound key and what it does, in the actions' order, after the float's name", function()
    local text = require("lookout.core.text")
    local hints = text.key_hints({ close = "q", send = "<C-s>", resolve = "<C-r>" }, ACTIONS)
    eq({ "<C-s> send", "<C-r> unresolve", "q close" }, hints)
    eq("reply  <C-s> send · <C-r> unresolve · q close", text.key_title("reply", hints))
  end)

  it("leave out a key that is off; with every key off the title is the name alone", function()
    local text = require("lookout.core.text")
    eq({ "q close" }, text.key_hints({ close = "q" }, ACTIONS))
    eq("reply", text.key_title("reply", text.key_hints({}, ACTIONS)))
  end)
end)
