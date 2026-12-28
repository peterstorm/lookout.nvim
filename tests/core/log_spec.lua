-- core/log: the in-memory ring of the last 200 process runs (AD-12). Pure: every append answers a new
-- log and leaves the old one as it was; shell/process.lua holds the current one.

local function entry(n, over)
  local e = {
    at = 1765400000 + n,
    op = "git.show",
    argv_summary = "git show " .. n,
    ms = n,
    timeout_ms = 10000,
    outcome = "ok",
  }
  for k, v in pairs(over or {}) do
    e[k] = v
  end
  return e
end

local function ops(entries)
  return vim.tbl_map(function(e)
    return e.argv_summary
  end, entries)
end

local function fill(log, from, to)
  local l = log.empty()
  for n = from, to do
    l = log.append(l, entry(n))
  end
  return l
end

describe("log", function()
  it("holds the last 200 entries", function()
    local log = require("lookout.core.log")
    eq(200, log.CAPACITY)
  end)

  it("starts empty", function()
    local log = require("lookout.core.log")
    eq({}, log.entries(log.empty()))
  end)

  it("keeps every field of an entry, oldest first", function()
    local log = require("lookout.core.log")
    local failed = entry(2, { outcome = "failed", error_kind = "fetch_failed", op = "git.fetch", timeout_ms = 120000 })
    local l = log.append(log.append(log.empty(), entry(1)), failed)
    eq({ entry(1), failed }, log.entries(l))
  end)

  it("records a timed-out run with its timeout and the time it took", function()
    local log = require("lookout.core.log")
    local timed_out = entry(1, { outcome = "timed_out", error_kind = "local_failed", ms = 205, timeout_ms = 200 })
    eq({ timed_out }, log.entries(log.append(log.empty(), timed_out)))
  end)

  it("evicts the oldest entry past 200", function()
    local log = require("lookout.core.log")
    local l = fill(log, 1, 201)
    local got = log.entries(l)
    eq(200, #got)
    eq("git show 2", got[1].argv_summary)
    eq("git show 201", got[200].argv_summary)
  end)

  it("keeps exactly 200 at capacity", function()
    local log = require("lookout.core.log")
    local got = log.entries(fill(log, 1, 200))
    eq(200, #got)
    eq("git show 1", got[1].argv_summary)
  end)

  it("append leaves the old log unchanged", function()
    local log = require("lookout.core.log")
    local full = fill(log, 1, 200)
    local before = log.entries(full)
    log.append(full, entry(201))
    eq(before, log.entries(full))
    local empty = log.empty()
    log.append(empty, entry(1))
    eq({}, log.entries(empty))
  end)

  it("hands out copies: changing an answer or the appended entry changes no log", function()
    local log = require("lookout.core.log")
    local e = entry(1)
    local l = log.append(log.empty(), e)
    e.op = "changed"
    local got = log.entries(l)
    got[1].op = "changed too"
    table.insert(got, entry(2))
    eq({ entry(1) }, log.entries(l))
  end)

  it("stores only the declared fields: no output, input or body reaches the ring", function()
    local log = require("lookout.core.log")
    local leaky = entry(1, { stdin = '{"query":"secret"}', stdout = "token ghp_x", stderr = "x", body = "b", env = {} })
    eq({ entry(1) }, log.entries(log.append(log.empty(), leaky)))
  end)

  it("refuses a malformed entry", function()
    local log = require("lookout.core.log")
    local no_at = entry(1)
    no_at.at = nil -- `over` cannot express an absent field: pairs skips a nil value
    local cases = {
      { entry = entry(1, { op = "" }), why = "op" },
      { entry = entry(1, { op = 3 }), why = "op" },
      { entry = entry(1, { argv_summary = false }), why = "argv_summary" },
      { entry = entry(1, { at = 1.5 }), why = "at" },
      { entry = entry(1, { at = "nil" }), why = "at" },
      { entry = no_at, why = "at" },
      { entry = entry(1, { ms = -1 }), why = "ms" },
      { entry = entry(1, { timeout_ms = 0 }), why = "timeout_ms" },
      { entry = entry(1, { timeout_ms = "10000" }), why = "timeout_ms" },
      { entry = entry(1, { outcome = "exploded" }), why = "outcome" },
      { entry = entry(1, { error_kind = "fetch_failed" }), why = "error_kind" }, -- an ok run carries no error kind
      { entry = entry(1, { outcome = "failed", error_kind = "" }), why = "error_kind" },
    }
    for _, case in ipairs(cases) do
      local ok, e = pcall(log.append, log.empty(), case.entry)
      eq(false, ok, case.why .. ": " .. vim.inspect(case.entry))
      truthy(tostring(e):find("log entry: " .. case.why, 1, true), tostring(e))
    end
  end)

  it("accepts a failure with or without an error kind", function()
    local log = require("lookout.core.log")
    local plain = entry(1, { outcome = "failed" })
    local kinded = entry(2, { outcome = "timed_out", error_kind = "fetch_failed" })
    eq({ plain, kinded }, log.entries(log.append(log.append(log.empty(), plain), kinded)))
  end)

  it("is always the last min(n, 200) appended entries in order", function()
    local log = require("lookout.core.log")
    property(function(rand)
      return rand(0, 450)
    end, function(n)
      local got = ops(log.entries(fill(log, 1, n)))
      local want = {}
      for i = math.max(1, n - log.CAPACITY + 1), n do
        want[#want + 1] = "git show " .. i
      end
      eq(want, got)
    end)
  end)
end)

describe("log.rows", function()
  local AT = 1765400000

  ---@param at integer
  ---@return string
  local function stamp(at)
    return ("+%d"):format(at - AT)
  end

  ---@param entries lookout.LogEntry[]
  ---@param notes lookout.LogNote[]
  ---@return string[]
  local function rows(entries, notes)
    return require("lookout.core.log").rows(entries, notes, stamp)
  end

  it("one line per run, oldest first, with when, outcome, duration against its timeout, op and argv", function()
    -- The outcome column is as wide as its widest label (22), each duration right-aligned to the widest (5).
    eq({
      "+1  ok" .. (" "):rep(20) .. "     10 ms / 10000 ms  git.show  git show 1",
      "+2  failed gh_failed" .. (" "):rep(6) .. "    812 ms / 15000 ms  gh.index  gh api graphql",
      "+3  timed_out fetch_failed  30000 ms / 30000 ms  git.fetch  git fetch origin",
    }, rows({
      entry(1, { ms = 10 }),
      entry(2, { op = "gh.index", argv_summary = "gh api graphql", outcome = "failed", error_kind = "gh_failed", ms = 812, timeout_ms = 15000 }),
      entry(3, { op = "git.fetch", argv_summary = "git fetch origin", outcome = "timed_out", error_kind = "fetch_failed", ms = 30000, timeout_ms = 30000 }),
    }, {}))
  end)

  it("says so when there is neither a run nor a note", function()
    eq({ "no git or gh run logged yet" }, rows({}, {}))
  end)

  it("FR-100: a note is among the runs by its time, after a run of the same second", function()
    eq({
      "+0  gh index dropped pr 9: number is not a count",
      "+1  ok  1 ms / 10000 ms  git.show  git show 1",
      "+1  store /c/pr-7.json dropped drafts lookout-bad-draft: commit is not a SHA",
      "+3  ok  3 ms / 10000 ms  git.show  git show 3",
    }, rows({ entry(1), entry(3) }, {
      { at = AT, line = "gh index dropped pr 9: number is not a count" },
      { at = AT + 1, line = "store /c/pr-7.json dropped drafts lookout-bad-draft: commit is not a SHA" },
    }))
  end)

  it("FR-100: control characters are stripped from a note, an op and an argv, line breaks a space each", function()
    eq({ "+0  store x dropped[2J notes n1" }, rows({}, { { at = AT, line = "store x dropped\27[2J\nnotes n1" } }))
    eq({ "+1  ok  1 ms / 10000 ms  git.show  git show [2J xy" }, rows({ entry(1, { argv_summary = "git show \27[2J\nx\194\155y", op = "git.show\r" }) }, {}))
  end)

  it("the outcome column is padded to the label as shown, its control characters stripped", function()
    eq({
      "+1  ok" .. (" "):rep(18) .. "  1 ms / 10000 ms  git.show  git show 1",
      "+2  failed gh_failed[31m  2 ms / 10000 ms  git.show  git show 2",
    }, rows({ entry(1), entry(2, { outcome = "failed", error_kind = "gh_failed\27[31m\n" }) }, {}))
  end)

  it("every run and every note has a row, in time order whatever the two lists hold", function()
    property(function(rand)
      local function times()
        local out, at = {}, 0
        for i = 1, rand(0, 6) do
          at = at + rand(0, 2)
          out[i] = at
        end
        return out
      end
      return { runs = times(), notes = times() }
    end, function(case)
      local got = rows(
        vim.tbl_map(function(at) return entry(at) end, case.runs),
        vim.tbl_map(function(at) return { at = AT + at, line = "note" } end, case.notes)
      )
      if #case.runs + #case.notes == 0 then
        return
      end
      local count, last = { note = 0, run = 0 }, { at = 0, note = false }
      eq(#case.runs + #case.notes, #got)
      for _, row in ipairs(got) do
        local at, note = tonumber(row:match("^%+(%d+)")), row:find("note$") ~= nil
        count[note and "note" or "run"] = count[note and "note" or "run"] + 1
        truthy(at > last.at or (at == last.at and (note or not last.note)), vim.inspect(got))
        last = { at = at, note = note }
      end
      eq({ note = #case.notes, run = #case.runs }, count)
    end)
  end)
end)
