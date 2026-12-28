-- core/peek_card: what the peek float shows of a PR on a line (AS-012, AS-013, FR-011) or of a blame answer (FR-060,
-- AS-053, AS-054), what its keys do, and its size.
--   of_peek, of_blame  the card: title, lines, and where `o` leads and what `y` copies
--   step               which PR of the line is next, wrapping
--   frame              the float's size, title and footer

local peek_card = require("lookout.core.peek_card")

local SHA = "0123456789abcdef0123456789abcdef01234567"
local REPO = { host = "github.com", owner = "acme", name = "app" }
local KEYS = { next = "<Tab>", prev = "<S-Tab>", open = "o", yank = "y", close = "q" }
local ROOM = { width = 200, height = 60 }

---PR #142's Peek, the i-th of `count` on the line.
---@param over table?
---@return lookout.Peek
local function peek(over)
  return vim.tbl_extend("force", {
    pr = { number = 142 },
    index = 1,
    count = 1,
    title = "#142 change",
    diff = { "@@ -1 +1 @@", "-a", "+b" },
    url = "https://github.com/acme/app/pull/142",
    line = 41,
  }, over or {})
end

---@param over table?
---@return lookout.PeekCard
local function card(over)
  return peek_card.of_peek(peek(over), "src/auth.lua")
end

---@param state lookout.PrRefState
---@return lookout.BlameAnswer
local function blamed(state)
  return { kind = "pr", commit = SHA, pr = { number = 120, title = "Add login\nform", author = { kind = "user", login = "bob" }, base_ref = "main", state = state } }
end

describe("peek_card.of_peek", function()
  it("shows the PR's diff under its title; its review opens at the file and the model's line", function()
    eq({
      title = "#142 evil]52;c;x title",
      lines = { "@@ -1 +1 @@", "-a", "+b" },
      filetype = "diff",
      link = { kind = "review", request = { kind = "pr", number = 142 }, at = { path = "src/auth.lua", line = 41 }, url = "https://github.com/acme/app/pull/142" },
      index = 1,
      count = 1,
    }, card({ title = "#142 evil\27]52;c;x\7\n title" }))
  end)
end)

describe("peek_card.of_blame", function()
  it("a PR: #<n> and its title on one line, its author, state and commit, the PR's review and URL (AS-053)", function()
    eq({
      title = "#120 Add login form",
      lines = { "by bob · merged into main", "commit 0123456" },
      filetype = "",
      link = { kind = "review", request = { kind = "pr", number = 120 }, url = "https://github.com/acme/app/pull/120" },
      index = 1,
      count = 1,
    }, peek_card.of_blame(blamed({ kind = "merged", at = 0 }), REPO))
    eq("by bob · closed without merging into main", peek_card.of_blame(blamed({ kind = "closed" }), REPO).lines[1])
    eq("by bob · open against main", peek_card.of_blame(blamed({ kind = "open" }), REPO).lines[1])
  end)

  it("a commit: its short SHA and subject, its author, no PR, the commit's review and URL (AS-054)", function()
    local got = peek_card.of_blame({ kind = "commit", commit = SHA, summary = "Trim the old module", git_author = "Carol" }, REPO)
    eq({ "0123456 Trim the old module", { "by Carol", "pushed directly, without a pull request" } }, { got.title, got.lines })
    eq({ kind = "review", request = { kind = "commit", rev = { kind = "full", sha = SHA } }, url = "https://github.com/acme/app/commit/" .. SHA }, got.link)
  end)

  it("an uncommitted line: says so, with no review and no URL", function()
    local got = peek_card.of_blame({ kind = "uncommitted" }, REPO)
    eq({ "not committed yet", { kind = "none" } }, { got.title, got.link })
  end)
end)

describe("peek_card.step", function()
  it("answers the next or previous PR on the line, wrapping at both ends; nil when it is the only one", function()
    eq({ 2, 3 }, { peek_card.step(card({ index = 1, count = 3 }), 1), peek_card.step(card({ index = 1, count = 3 }), -1) })
    eq({ 1, 2 }, { peek_card.step(card({ index = 3, count = 3 }), 1), peek_card.step(card({ index = 3, count = 3 }), -1) })
    eq(nil, peek_card.step(card(), 1))
  end)

  it("stepping forward as often as there are PRs visits each once and ends where it began", function()
    property(function(rand)
      local count = rand(2, 9)
      return { count = count, index = rand(1, count), by = rand(0, 1) == 0 and -1 or 1 }
    end, function(case)
      local seen, at = {}, case.index
      for _ = 1, case.count do
        at = peek_card.step(card({ index = at, count = case.count }), case.by)
        seen[at] = true
      end
      eq({ case.index, case.count }, { at, vim.tbl_count(seen) })
    end)
  end)
end)

describe("peek_card.frame", function()
  local width_of = vim.fn.strdisplaywidth

  ---A diff of `rows` lines, the first `width` wide.
  ---@param rows integer
  ---@param width integer
  ---@return string[]
  local function diff(rows, width)
    local out = { "+" .. ("x"):rep(width - 1) }
    for i = 2, rows do
      out[i] = "+" .. i
    end
    return out
  end

  ---@param over table
  ---@param room lookout.peek_card.Room?
  ---@param keys table<string, string>?
  local function frame(over, room, keys)
    return peek_card.frame(card(vim.tbl_extend("keep", over, { title = "#1" })), keys or KEYS, room or ROOM, width_of)
  end

  ---@param over table
  ---@param room lookout.peek_card.Room?
  ---@param keys table<string, string>?
  ---@return integer[]  width, height
  local function size(over, room, keys)
    local f = frame(over, room, keys)
    return { f.width, f.height }
  end

  it("the footer names the position among several PRs and each bound key that does something", function()
    eq("1/2 · <Tab> next · <S-Tab> prev · o review · y copy URL · q close", frame({ count = 2 }).footer)
    eq("o review · y copy URL · q close", frame({}).footer)
    eq("o review", frame({}, nil, { open = "o" }).footer)
    eq("q close", peek_card.frame(peek_card.of_blame({ kind = "uncommitted" }, REPO), KEYS, ROOM, width_of).footer)
  end)

  it("is as wide as its widest line, title or footer, and never narrower than 30 or wider than 100", function()
    eq({ 30, 3 }, size({ diff = diff(3, 10) }, nil, { close = "q" }))
    local two = { diff = diff(3, 10), count = 2 }
    eq({ width_of(frame(two).footer), 3 }, size(two), "the footer")
    eq({ 60, 3 }, size({ diff = diff(3, 10), title = ("t"):rep(60) }), "the title")
    eq({ 64, 5 }, size({ diff = diff(5, 64) }), "a line")
    eq({ 100, 20 }, size({ diff = diff(50, 300) }), "at most 100 by 20")
  end)

  it("never takes more than the room, nor less than one column and one row", function()
    eq({ 8, 5 }, size({ diff = diff(50, 300) }, { width = 8, height = 5 }))
    eq({ 1, 1 }, size({ diff = diff(50, 300) }, { width = -2, height = 0 }))
  end)
end)
