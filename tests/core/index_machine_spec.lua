-- core/index_machine: LC-2, the PR index's freshness (AD-18). A pure reducer over IndexState and
-- IndexEvent, plus decide (go / skip / gated) and age_minutes for the statusline.

local QUIET_KINDS = { "not_git_repo", "no_github_remote", "gh_missing" }
local LOUD_KINDS = {
  "gh_unauthenticated",
  "rate_limited",
  "fetch_failed",
  "pr_not_found",
  "object_missing",
  "submit_rejected",
  "submit_unknown",
  "worktree_failed",
  "reply_refused",
  "local_failed",
}
local STATE_KINDS = { "empty", "fresh", "stale", "failing", "off" }
local EVENT_KINDS = { "succeed", "fail", "switch_off", "reset" }
local REASONS = { "focus", "enter", "manual" }

-- LC-2's transition table, as the plan declares it: event -> from -> to. Anything absent is illegal.
local DECLARED = {
  succeed = { empty = "fresh", fresh = "fresh", stale = "fresh", failing = "fresh" },
  fail = { fresh = "stale", stale = "stale", empty = "failing", failing = "failing" },
  switch_off = { empty = "off", fresh = "off", stale = "off", failing = "off" },
  reset = { off = "empty" },
}

---A deterministic stand-in for the property generator's `rand`, for example tests.
local function fixed(m, n)
  return n or m
end

local function pick(rand, list)
  return list[rand(#list)]
end

local function error_of(kind, rand)
  rand = rand or fixed
  local by_kind = {
    not_git_repo = { kind = "not_git_repo", cwd = "/tmp/x" },
    no_github_remote = { kind = "no_github_remote", remotes = { "origin" } },
    gh_missing = { kind = "gh_missing" },
    gh_unauthenticated = { kind = "gh_unauthenticated", host = "github.com" },
    rate_limited = { kind = "rate_limited", reset_at = rand(1, 2000) },
    fetch_failed = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "timeout" },
    pr_not_found = { kind = "pr_not_found", number = rand(1, 999) },
    object_missing = { kind = "object_missing", sha = "abc123" },
    submit_rejected = { kind = "submit_rejected", per_thread = {} },
    submit_unknown = { kind = "submit_unknown", pr = 7 },
    worktree_failed = { kind = "worktree_failed", detail = "dirty" },
    reply_refused = { kind = "reply_refused", action = "reply", reason = "locked" },
    local_failed = { kind = "local_failed", op = "write", detail = "EACCES" },
  }
  return assert(by_kind[kind], kind)
end

local function index_of(n)
  return { prs = { { number = n } }, total_open = n, shown = n }
end

local function gen_loud(rand)
  return error_of(pick(rand, LOUD_KINDS), rand)
end

local function gen_quiet(rand)
  return error_of(pick(rand, QUIET_KINDS), rand)
end

---Any well-formed IndexState: times in [0, 2000], tried_at never before at.
local function gen_state(rand, kind)
  kind = kind or pick(rand, STATE_KINDS)
  local at = rand(0, 1000)
  local tried_at = at + rand(0, 1000)
  if kind == "empty" then
    return { kind = "empty" }
  elseif kind == "fresh" then
    return { kind = "fresh", index = index_of(rand(1, 50)), at = at, tried_at = at }
  elseif kind == "stale" then
    return { kind = "stale", index = index_of(rand(1, 50)), at = at, tried_at = tried_at, error = gen_loud(rand) }
  elseif kind == "failing" then
    return { kind = "failing", tried_at = tried_at, error = gen_loud(rand) }
  end
  return { kind = "off", reason = gen_quiet(rand) }
end

---Any event, legal or not: fail and switch_off carry either class of error.
local function gen_event(rand, kind)
  kind = kind or pick(rand, EVENT_KINDS)
  local at = rand(0, 3000)
  local any_error = rand(2) == 1 and gen_loud(rand) or gen_quiet(rand)
  if kind == "succeed" then
    return { kind = "succeed", index = index_of(rand(1, 50)), at = at }
  elseif kind == "fail" then
    return { kind = "fail", error = any_error, at = at }
  elseif kind == "switch_off" then
    return { kind = "switch_off", reason = any_error }
  end
  return { kind = "reset" }
end

local function is_quiet(e)
  return vim.tbl_contains(QUIET_KINDS, e.kind)
end

---What LC-2 declares for this step: the target kind, or nil when the step is illegal.
local function declared_target(s, e)
  if e.kind == "fail" and is_quiet(e.error) then
    return nil
  end
  if e.kind == "switch_off" and not is_quiet(e.reason) then
    return nil
  end
  return (DECLARED[e.kind] or {})[s.kind]
end

local function gated_state(rand)
  local s = gen_state(rand, rand(2) == 1 and "stale" or "failing")
  s.error = { kind = "rate_limited", reset_at = rand(0, 2000) }
  return s
end

describe("index_machine.transition", function()
  local m = require("lookout.core.index_machine")

  it("succeed from empty records the index, at and tried_at", function()
    local idx = index_of(3)
    eq(
      { ok = true, state = { kind = "fresh", index = idx, at = 100, tried_at = 100 } },
      m.transition({ kind = "empty" }, { kind = "succeed", index = idx, at = 100 })
    )
  end)

  it("succeed from stale replaces the old index and clears the error", function()
    local old, new = index_of(1), index_of(2)
    local s = { kind = "stale", index = old, at = 10, tried_at = 50, error = error_of("fetch_failed") }
    eq(
      { ok = true, state = { kind = "fresh", index = new, at = 90, tried_at = 90 } },
      m.transition(s, { kind = "succeed", index = new, at = 90 })
    )
  end)

  it("succeed from failing lands in fresh", function()
    local idx = index_of(4)
    local s = { kind = "failing", tried_at = 20, error = error_of("gh_unauthenticated") }
    eq(
      { ok = true, state = { kind = "fresh", index = idx, at = 30, tried_at = 30 } },
      m.transition(s, { kind = "succeed", index = idx, at = 30 })
    )
  end)

  it("fail from fresh goes stale, keeping the last good index and at", function()
    local idx = index_of(3)
    local err = error_of("fetch_failed")
    local s = { kind = "fresh", index = idx, at = 100, tried_at = 100 }
    eq(
      { ok = true, state = { kind = "stale", index = idx, at = 100, tried_at = 640, error = err } },
      m.transition(s, { kind = "fail", error = err, at = 640 })
    )
  end)

  it("fail from stale keeps the good index and at, recording the newest error and attempt", function()
    local idx = index_of(3)
    local s = { kind = "stale", index = idx, at = 100, tried_at = 200, error = error_of("fetch_failed") }
    local err = { kind = "rate_limited", reset_at = 900 }
    eq(
      { ok = true, state = { kind = "stale", index = idx, at = 100, tried_at = 300, error = err } },
      m.transition(s, { kind = "fail", error = err, at = 300 })
    )
  end)

  it("fail from empty goes failing, with no index", function()
    local err = { kind = "rate_limited", reset_at = 500 }
    eq(
      { ok = true, state = { kind = "failing", tried_at = 10, error = err } },
      m.transition({ kind = "empty" }, { kind = "fail", error = err, at = 10 })
    )
  end)

  it("fail from failing stays failing with the newest error", function()
    local err = error_of("gh_unauthenticated")
    local s = { kind = "failing", tried_at = 10, error = error_of("fetch_failed") }
    eq(
      { ok = true, state = { kind = "failing", tried_at = 70, error = err } },
      m.transition(s, { kind = "fail", error = err, at = 70 })
    )
  end)

  it("switch_off carries each quiet reason into off", function()
    local fresh = { kind = "fresh", index = index_of(1), at = 1, tried_at = 1 }
    for _, kind in ipairs(QUIET_KINDS) do
      local reason = error_of(kind)
      eq({ ok = true, state = { kind = "off", reason = reason } }, m.transition(fresh, { kind = "switch_off", reason = reason }))
    end
  end)

  it("reset from off goes back to empty", function()
    eq({ ok = true, state = { kind = "empty" } }, m.transition({ kind = "off", reason = error_of("gh_missing") }, { kind = "reset" }))
  end)

  it("a quiet fail is illegal", function()
    local fresh = { kind = "fresh", index = index_of(1), at = 1, tried_at = 1 }
    for _, kind in ipairs(QUIET_KINDS) do
      eq(
        { ok = false, illegal = { from = "fresh", event = "fail" } },
        m.transition(fresh, { kind = "fail", error = error_of(kind), at = 5 })
      )
    end
  end)

  it("a loud switch_off is illegal, rate_limited included", function()
    for _, kind in ipairs(LOUD_KINDS) do
      eq(
        { ok = false, illegal = { from = "empty", event = "switch_off" } },
        m.transition({ kind = "empty" }, { kind = "switch_off", reason = error_of(kind) })
      )
    end
  end)

  it("every event but reset is illegal in off", function()
    local off = { kind = "off", reason = error_of("gh_missing") }
    eq(
      { ok = false, illegal = { from = "off", event = "succeed" } },
      m.transition(off, { kind = "succeed", index = index_of(1), at = 1 })
    )
    eq(
      { ok = false, illegal = { from = "off", event = "fail" } },
      m.transition(off, { kind = "fail", error = error_of("fetch_failed"), at = 1 })
    )
    eq(
      { ok = false, illegal = { from = "off", event = "switch_off" } },
      m.transition(off, { kind = "switch_off", reason = error_of("gh_missing") })
    )
  end)

  it("reset outside off is illegal", function()
    for _, kind in ipairs({ "empty", "fresh", "stale", "failing" }) do
      eq({ ok = false, illegal = { from = kind, event = "reset" } }, m.transition(gen_state(fixed, kind), { kind = "reset" }))
    end
  end)

  it("an undeclared event or state kind is illegal", function()
    eq({ ok = false, illegal = { from = "empty", event = "refresh" } }, m.transition({ kind = "empty" }, { kind = "refresh" }))
    eq({ ok = false, illegal = { from = "loading", event = "reset" } }, m.transition({ kind = "loading" }, { kind = "reset" }))
  end)

  it("a fail or switch_off without an error, or with an unknown error kind, is illegal and names why", function()
    local none, outside = "the event carries no error", "error kind outside the closed set: oops"
    eq({ ok = false, illegal = { from = "empty", event = "fail", cause = none } }, m.transition({ kind = "empty" }, { kind = "fail", at = 1 }))
    eq({ ok = false, illegal = { from = "empty", event = "switch_off", cause = none } }, m.transition({ kind = "empty" }, { kind = "switch_off" }))
    eq(
      { ok = false, illegal = { from = "empty", event = "fail", cause = outside } },
      m.transition({ kind = "empty" }, { kind = "fail", error = { kind = "oops" }, at = 1 })
    )
    eq(
      { ok = false, illegal = { from = "empty", event = "switch_off", cause = outside } },
      m.transition({ kind = "empty" }, { kind = "switch_off", reason = { kind = "oops" } })
    )
  end)

  it("an undeclared step with an unknown error kind still names the error as its cause", function()
    local off = { kind = "off", reason = error_of("gh_missing") }
    eq(
      { ok = false, illegal = { from = "off", event = "fail", cause = "error kind outside the closed set: oops" } },
      m.transition(off, { kind = "fail", error = { kind = "oops" }, at = 1 })
    )
  end)

  it("failure_event switches the overlay off for a quiet error and fails the index for a loud one", function()
    for _, kind in ipairs(QUIET_KINDS) do
      eq({ kind = "switch_off", reason = error_of(kind) }, m.failure_event(error_of(kind), 9))
    end
    for _, kind in ipairs(LOUD_KINDS) do
      eq({ kind = "fail", error = error_of(kind), at = 9 }, m.failure_event(error_of(kind), 9))
    end
  end)

  it("failure_event: an error outside the closed set drives a fail LC-2 refuses with that cause", function()
    local e = m.failure_event({ kind = "oops" }, 9)
    eq({ kind = "fail", error = { kind = "oops" }, at = 9 }, e)
    eq(
      { ok = false, illegal = { from = "fresh", event = "fail", cause = "error kind outside the closed set: oops" } },
      m.transition({ kind = "fresh", index = index_of(1), at = 1, tried_at = 1 }, e)
    )
  end)

  it("property: failure_event of any error in the closed set is a legal step from every state but off", function()
    property(300, function(rand)
      local kind = pick(rand, { "empty", "fresh", "stale", "failing" })
      local e = rand(2) == 1 and gen_loud(rand) or gen_quiet(rand)
      return { s = gen_state(rand, kind), e = e, at = rand(0, 3000) }
    end, function(c)
      local got = m.transition(c.s, m.failure_event(c.e, c.at))
      eq(true, got.ok, vim.inspect(got))
      eq(is_quiet(c.e) and "off" or (c.s.index and "stale" or "failing"), got.state.kind)
    end)
  end)

  it("property: accepts exactly the declared transitions and lands on the declared target", function()
    property(300, function(rand)
      return { s = gen_state(rand), e = gen_event(rand) }
    end, function(c)
      local got = m.transition(c.s, c.e)
      local to = declared_target(c.s, c.e)
      if to then
        eq(true, got.ok, "declared step refused")
        eq(to, got.state.kind)
      else
        eq({ ok = false, illegal = { from = c.s.kind, event = c.e.kind } }, got)
      end
    end)
  end)

  it("property: every accepted state carries what its kind promises", function()
    property(300, function(rand)
      return { s = gen_state(rand), e = gen_event(rand) }
    end, function(c)
      local got = m.transition(c.s, c.e)
      if not got.ok then
        return
      end
      local s = got.state
      if s.kind == "fresh" then
        eq({ kind = "fresh", index = c.e.index, at = c.e.at, tried_at = c.e.at }, s)
      elseif s.kind == "stale" then
        eq(c.s.index, s.index, "stale keeps the last good index")
        eq(c.s.at, s.at, "stale keeps the last good at")
        eq(c.e.at, s.tried_at)
        eq(c.e.error, s.error)
        truthy(not is_quiet(s.error), "stale holds a loud error")
      elseif s.kind == "failing" then
        eq({ kind = "failing", tried_at = c.e.at, error = c.e.error }, s, "failing has no index")
        truthy(not is_quiet(s.error), "failing holds a loud error")
      elseif s.kind == "off" then
        truthy(is_quiet(s.reason), "off holds a quiet reason")
      else
        eq({ kind = "empty" }, s)
      end
    end)
  end)

  it("property: never mutates its inputs", function()
    property(function(rand)
      return { s = gen_state(rand), e = gen_event(rand) }
    end, function(c)
      local s0, e0 = vim.deepcopy(c.s), vim.deepcopy(c.e)
      m.transition(c.s, c.e)
      eq(s0, c.s)
      eq(e0, c.e)
    end)
  end)

  it("property: any run of events from empty visits only declared states, by declared steps", function()
    property(function(rand)
      local events = {}
      for i = 1, rand(1, 20) do
        events[i] = gen_event(rand)
      end
      return events
    end, function(events)
      local s = { kind = "empty" }
      for _, e in ipairs(events) do
        local got = m.transition(s, e)
        eq(declared_target(s, e) ~= nil, got.ok, ("%s in %s"):format(e.kind, s.kind))
        if got.ok then
          s = got.state
        end
        truthy(vim.tbl_contains(STATE_KINDS, s.kind), "undeclared state " .. tostring(s.kind))
      end
    end)
  end)
end)

describe("index_machine.decide", function()
  local m = require("lookout.core.index_machine")

  it("off: a manual refresh goes with reset, focus and enter skip", function()
    local off = { kind = "off", reason = error_of("gh_missing") }
    eq({ kind = "go", reset = true }, m.decide(off, "manual", 100, 60))
    eq({ kind = "skip" }, m.decide(off, "focus", 100, 60))
    eq({ kind = "skip" }, m.decide(off, "enter", 100, 60))
  end)

  it("a closed rate gate answers gated for every reason", function()
    local s = { kind = "stale", index = index_of(1), at = 0, tried_at = 10, error = { kind = "rate_limited", reset_at = 600 } }
    for _, reason in ipairs(REASONS) do
      eq({ kind = "gated", reset_at = 600 }, m.decide(s, reason, 599, 60))
    end
    local f = { kind = "failing", tried_at = 10, error = { kind = "rate_limited", reset_at = 600 } }
    eq({ kind = "gated", reset_at = 600 }, m.decide(f, "manual", 100, 60))
  end)

  it("the gate opens at reset_at", function()
    local s = { kind = "failing", tried_at = 10, error = { kind = "rate_limited", reset_at = 600 } }
    eq({ kind = "go", reset = false }, m.decide(s, "manual", 600, 60))
    eq({ kind = "go", reset = false }, m.decide(s, "focus", 601, 60))
  end)

  it("enter skips within the TTL since the last attempt, then goes", function()
    local s = { kind = "fresh", index = index_of(1), at = 100, tried_at = 100 }
    eq({ kind = "skip" }, m.decide(s, "enter", 159, 60))
    eq({ kind = "go", reset = false }, m.decide(s, "enter", 160, 60))
    local stale = { kind = "stale", index = index_of(1), at = 0, tried_at = 100, error = error_of("fetch_failed") }
    eq({ kind = "skip" }, m.decide(stale, "enter", 120, 60))
  end)

  it("focus and manual ignore the TTL", function()
    local s = { kind = "fresh", index = index_of(1), at = 100, tried_at = 100 }
    eq({ kind = "go", reset = false }, m.decide(s, "focus", 101, 60))
    eq({ kind = "go", reset = false }, m.decide(s, "manual", 100, 60))
  end)

  it("empty goes for every reason", function()
    for _, reason in ipairs(REASONS) do
      eq({ kind = "go", reset = false }, m.decide({ kind = "empty" }, reason, 0, 60))
    end
  end)

  it("property: gated exactly while a rate_limited error's gate is closed", function()
    property(300, function(rand)
      local s = rand(2) == 1 and gated_state(rand) or gen_state(rand)
      return { s = s, reason = pick(rand, REASONS), now = rand(0, 3000), ttl = rand(0, 600) }
    end, function(c)
      local d = m.decide(c.s, c.reason, c.now, c.ttl)
      local closed = (c.s.kind == "stale" or c.s.kind == "failing")
        and c.s.error.kind == "rate_limited"
        and c.now < c.s.error.reset_at
      if closed then
        eq({ kind = "gated", reset_at = c.s.error.reset_at }, d)
      else
        truthy(d.kind ~= "gated", "gated with an open gate: " .. vim.inspect(d))
      end
    end)
  end)

  it("property: off goes only on manual, and only off ever resets", function()
    property(300, function(rand)
      return { s = gen_state(rand), reason = pick(rand, REASONS), now = rand(0, 3000), ttl = rand(0, 600) }
    end, function(c)
      local d = m.decide(c.s, c.reason, c.now, c.ttl)
      if c.s.kind == "off" then
        eq(c.reason == "manual" and { kind = "go", reset = true } or { kind = "skip" }, d)
      else
        truthy(not (d.kind == "go" and d.reset), "reset outside off")
      end
    end)
  end)

  it("property: outside off and a closed gate, only enter within the TTL skips", function()
    property(300, function(rand)
      return { s = gen_state(rand), reason = pick(rand, REASONS), now = rand(0, 3000), ttl = rand(0, 600) }
    end, function(c)
      local d = m.decide(c.s, c.reason, c.now, c.ttl)
      if c.s.kind == "off" or d.kind == "gated" then
        return
      end
      local within = c.s.tried_at ~= nil and c.now - c.s.tried_at < c.ttl
      if c.reason == "enter" and within then
        eq({ kind = "skip" }, d)
      else
        eq({ kind = "go", reset = false }, d)
      end
    end)
  end)

  it("property: once enter goes, every later enter goes too", function()
    property(function(rand)
      return { s = gen_state(rand), now = rand(0, 3000), later = rand(0, 600), ttl = rand(0, 600) }
    end, function(c)
      if m.decide(c.s, "enter", c.now, c.ttl).kind == "go" then
        eq("go", m.decide(c.s, "enter", c.now + c.later, c.ttl).kind)
      end
    end)
  end)

  it("property: never mutates the state", function()
    property(function(rand)
      return { s = gen_state(rand), reason = pick(rand, REASONS), now = rand(0, 3000) }
    end, function(c)
      local s0 = vim.deepcopy(c.s)
      m.decide(c.s, c.reason, c.now, 60)
      eq(s0, c.s)
    end)
  end)
end)

describe("index_machine.age_minutes", function()
  local m = require("lookout.core.index_machine")

  it("a good refresh 9 minutes before a failure reads 9 (AS-015's stale 9m)", function()
    local fresh = m.transition({ kind = "empty" }, { kind = "succeed", index = index_of(3), at = 1000 }).state
    local stale = m.transition(fresh, { kind = "fail", error = error_of("fetch_failed"), at = 1000 + 9 * 60 }).state
    eq(9, m.age_minutes(stale, 1000 + 9 * 60))
  end)

  it("counts whole minutes since the last good index, rounding down", function()
    local s = { kind = "stale", index = index_of(1), at = 100, tried_at = 400, error = error_of("fetch_failed") }
    eq(0, m.age_minutes(s, 159))
    eq(1, m.age_minutes(s, 160))
    eq(1, m.age_minutes(s, 219))
  end)

  it("is nil for every state but stale", function()
    for _, kind in ipairs({ "empty", "fresh", "failing", "off" }) do
      eq(nil, m.age_minutes(gen_state(fixed, kind), 5000))
    end
  end)

  it("property: never negative, even with a clock behind at", function()
    property(function(rand)
      return { s = gen_state(rand, "stale"), now = rand(0, 3000) }
    end, function(c)
      truthy(m.age_minutes(c.s, c.now) >= 0)
    end)
  end)

  it("property: monotone in now, within a minute of the seconds elapsed", function()
    property(function(rand)
      return { s = gen_state(rand, "stale"), now = rand(0, 3000), later = rand(0, 3000) }
    end, function(c)
      local a, b = m.age_minutes(c.s, c.now), m.age_minutes(c.s, c.now + c.later)
      truthy(a <= b, ("age went back: %d then %d"):format(a, b))
      truthy(a * 60 <= math.max(0, c.now - c.s.at), "age exceeds elapsed time")
      truthy((a + 1) * 60 > c.now - c.s.at, "age short by a whole minute")
    end)
  end)
end)

describe("index_machine.good_index", function()
  local m = require("lookout.core.index_machine")

  it("a fresh state's index is good", function()
    local idx = index_of(3)
    eq(idx, m.good_index({ kind = "fresh", index = idx, at = 1, tried_at = 1 }))
  end)

  it("a stale state keeps its last good index", function()
    local idx = index_of(5)
    eq(idx, m.good_index({ kind = "stale", index = idx, at = 1, tried_at = 9, error = error_of("fetch_failed") }))
  end)

  it("empty, failing and off hold no good index", function()
    for _, kind in ipairs({ "empty", "failing", "off" }) do
      eq(nil, m.good_index(gen_state(fixed, kind)))
    end
  end)

  it("property: over every IndexState kind, the index exactly when fresh or stale", function()
    property(300, function(rand)
      return gen_state(rand)
    end, function(s)
      local holds = s.kind == "fresh" or s.kind == "stale"
      eq(holds and s.index or nil, m.good_index(s), s.kind)
    end)
  end)

  it("property: the good index survives a failed refresh and is replaced by a good one", function()
    property(300, function(rand)
      return { s = gen_state(rand), e = gen_event(rand) }
    end, function(c)
      local got = m.transition(c.s, c.e)
      if not got.ok then
        return
      end
      if c.e.kind == "fail" then
        eq(m.good_index(c.s), m.good_index(got.state), "a failure keeps the good index it had")
      elseif c.e.kind == "succeed" then
        eq(c.e.index, m.good_index(got.state))
      else
        eq(nil, m.good_index(got.state), c.e.kind .. " leaves no good index")
      end
    end)
  end)

  it("property: never mutates the state", function()
    property(function(rand)
      return gen_state(rand)
    end, function(s)
      local s0 = vim.deepcopy(s)
      m.good_index(s)
      eq(s0, s)
    end)
  end)
end)

describe("index_machine.open_heads", function()
  it("answers each PR the index holds open with its head, and none for an index of none", function()
    local m = require("lookout.core.index_machine")
    local idx = { prs = { { number = 7, head_oid = "a" }, { number = 12, head_oid = "b" } }, total_open = 9, shown = 2 }
    eq({ [7] = "a", [12] = "b" }, m.open_heads(idx))
    eq({}, m.open_heads({ prs = {}, total_open = 0, shown = 0 }))
  end)
end)
