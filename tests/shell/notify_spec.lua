-- shell/notify: the single way a line reaches vim.notify (AD-8), and the once-per-kind background notice
-- (AD-13, FR-072). vim.notify is replaced by a capturing stand-in per testcase, after the module is
-- loaded, so each testcase also proves the module looks vim.notify up at call time. A fresh Neovim
-- session is a fresh load of the module: its seen set is the process-wide one.

local text = require("lookout.core.text")
local result = require("lookout.core.result")

local MODULE = "lookout.shell.notify"

---Runs `fn` with vim.notify replaced by a stand-in that records each call; returns the records.
---@param fn fun()
---@return { msg: any, level: any, n: integer }[]
local function captured(fn)
  local real, calls = vim.notify, {}
  vim.notify = function(...)
    calls[#calls + 1] = { msg = select(1, ...), level = select(2, ...), n = select("#", ...) }
  end
  local ok, e = xpcall(fn, debug.traceback)
  vim.notify = real
  if not ok then
    error(e, 0)
  end
  return calls
end

---A control character other than `\t` (C0, DEL, C1) or a Unicode line/paragraph separator.
---@param s string
---@return boolean
local function breaks_line(s)
  return s:find("[%z\1-\8\10-\31\127]") ~= nil or s:find("\194[\128-\159]") ~= nil or s:find("\226\128[\168\169]") ~= nil
end

local WARN = vim.log.levels.WARN

describe("line", function()
  it("hands vim.notify the message cleaned to one line, with the level unchanged", function()
    local notify = require("support.fresh").module(MODULE)
    local calls = captured(function()
      notify.line("lookout: first\nsecond\r\n\27[31mred\27[0m\0 \194\155x \194\133nel\226\128\168ls\ttab  end \n", vim.log.levels.ERROR)
    end)
    eq({ { msg = "lookout: first second [31mred[0m x nel ls tab end", level = vim.log.levels.ERROR, n = 2 } }, calls)
  end)

  it("leaves a clean line as it is", function()
    local notify = require("support.fresh").module(MODULE)
    local calls = captured(function()
      notify.line("lookout: PR #12 was not found in this repository", vim.log.levels.INFO)
    end)
    eq({ { msg = "lookout: PR #12 was not found in this repository", level = vim.log.levels.INFO, n = 2 } }, calls)
  end)

  it("looks vim.notify up at each call, so a stand-in installed after loading receives the line", function()
    local notify = require("support.fresh").module(MODULE)
    local first = captured(function()
      notify.line("one", WARN)
    end)
    local second = captured(function()
      notify.line("two", WARN)
    end)
    eq("one", first[1].msg)
    eq("two", second[1].msg)
  end)

  it("never shows a line break or a control character other than \\t, for any message", function()
    local notify = require("support.fresh").module(MODULE)
    local alphabet = { "a", "Z", " ", "\t", "\n", "\r", "\v", "\f", "\0", "\27", "\127", "\194\133", "\194\155", "\226\128\168", "\226\128\169", "é", "[" }
    property(function(rand)
      local parts = {}
      for i = 1, rand(0, 24) do
        parts[i] = alphabet[rand(#alphabet)]
      end
      return table.concat(parts)
    end, function(msg)
      local calls = captured(function()
        notify.line(msg, WARN)
      end)
      eq(1, #calls)
      local shown = calls[1].msg
      eq(false, breaks_line(shown), ("shown %q"):format(shown))
      eq(text.single_line(text.sanitize(msg)), shown)
      eq(shown, vim.trim(shown), "trimmed")
      eq(nil, shown:find("  ", 1, true), "whitespace collapsed")
    end)
  end)
end)

describe("background", function()
  local fetch = { kind = "fetch_failed", from = "github", op = "pr list", detail = "HTTP 502" }

  it("shows the first failure of a kind as its described line, at WARN", function()
    local notify = require("support.fresh").module(MODULE)
    local calls = captured(function()
      notify.background(fetch)
    end)
    eq({ { msg = result.describe(fetch), level = WARN, n = 2 } }, calls)
  end)

  it("shows nothing for a second failure of the same kind, whatever its fields", function()
    local notify = require("support.fresh").module(MODULE)
    local calls = captured(function()
      notify.background(fetch)
      notify.background(fetch)
      notify.background({ kind = "fetch_failed", from = "remote", op = "fetch", detail = "other" })
    end)
    eq(1, #calls)
    eq(result.describe(fetch), calls[1].msg)
  end)

  it("keeps kinds apart: each kind shows once", function()
    local notify = require("support.fresh").module(MODULE)
    local missing = { kind = "object_missing", sha = "abc123", pr = 7 }
    local calls = captured(function()
      notify.background(fetch)
      notify.background(missing)
      notify.background(missing)
      notify.background(fetch)
    end)
    eq({ result.describe(fetch), result.describe(missing) }, vim.tbl_map(function(c)
      return c.msg
    end, calls))
  end)

  it("a new Neovim session shows the kind again", function()
    local first = captured(function()
      require("support.fresh").module(MODULE).background(fetch)
    end)
    local second = captured(function()
      require("support.fresh").module(MODULE).background(fetch)
    end)
    eq(1, #first)
    eq(1, #second)
  end)

  it("cleans hostile fields to one line", function()
    local notify = require("support.fresh").module(MODULE)
    local calls = captured(function()
      notify.background({ kind = "local_failed", op = "store\nsave", detail = "disk\27[2J full\r\n" })
    end)
    eq(1, #calls)
    eq("lookout: local operation store save failed: disk[2J full", calls[1].msg)
  end)

  it("remembers nothing it did not show: a kind whose notification raised shows on the next failure", function()
    local notify = require("support.fresh").module(MODULE)
    local real = vim.notify
    vim.notify = function()
      error("notify failed")
    end
    local ok = pcall(notify.background, fetch)
    vim.notify = real
    eq(false, ok, "the failure of vim.notify propagates")
    local calls = captured(function()
      notify.background(fetch)
    end)
    eq(1, #calls)
  end)

  it("refuses a quiet error as a defect and notifies nothing", function()
    local notify = require("support.fresh").module(MODULE)
    for _, quiet in ipairs({
      { kind = "not_git_repo", cwd = "/tmp" },
      { kind = "no_github_remote", remotes = {} },
      { kind = "gh_missing" },
    }) do
      local ok, e
      local calls = captured(function()
        ok, e = pcall(notify.background, quiet)
      end)
      eq(false, ok, quiet.kind)
      truthy(tostring(e):find("quiet", 1, true), tostring(e))
      eq({}, calls, quiet.kind)
    end
  end)

  it("refuses an error outside the closed set and notifies nothing", function()
    local notify = require("support.fresh").module(MODULE)
    local ok
    local calls = captured(function()
      ok = pcall(notify.background, { kind = "made_up" })
    end)
    eq(false, ok)
    eq({}, calls)
  end)
end)
