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

  it("records the timeout the run was armed with", function()
    local log = require("lookout.core.log")
    local l = log.empty()
    for _, armed in ipairs({ 30000, 120000, 10000, 1234 }) do
      l = log.append(l, entry(armed, { timeout_ms = armed }))
    end
    eq(
      { 30000, 120000, 10000, 1234 },
      vim.tbl_map(function(e)
        return e.timeout_ms
      end, log.entries(l))
    )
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
