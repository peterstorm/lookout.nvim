-- core/submit_machine: LC-1, review submission as a typed reducer (AD-5). Pure: states and events are
-- plain tables, time arrives as `queried_at`.
--
-- The table below is the plan's LC-1 transition table, written out independently of the machine, so
-- the properties check the machine against the plan rather than against itself. With the accepted
-- review advisory applied: `claim_lost` is split into `claim_lost_record` (a live record exists, to
-- hydrate(existing) = unknown) and `claim_lost_none` (no record, to hydrate(nil) = idle), so every row
-- has one destination except `unmatched`, whose destination is the reducer's settle-window guard.

local STATES = { "idle", "recorded", "sent", "posted", "rejected", "unknown", "reconciling", "replacing" }

---event kind -> { from-state kind -> destination kind(s) }
local DECLARED = {
  record = { idle = { "recorded" } },
  send = { recorded = { "sent" } },
  succeed = { sent = { "posted" } },
  reject = { sent = { "rejected" } },
  lose = { sent = { "unknown" } },
  reload = { recorded = { "unknown" }, sent = { "unknown" }, unknown = { "unknown" } },
  retry = { unknown = { "reconciling" } },
  match = { reconciling = { "posted" } },
  unmatched = { reconciling = { "replacing", "unknown" } },
  replaced = { replacing = { "recorded" } },
  claim_lost_record = { idle = { "unknown" }, replacing = { "unknown" } },
  claim_lost_none = { idle = { "idle" }, replacing = { "idle" } },
  reconcile_failed = { reconciling = { "unknown" }, replacing = { "unknown" } },
  clear = { posted = { "idle" }, rejected = { "idle" } },
}

local EVENT_KINDS = vim.tbl_keys(DECLARED)
table.sort(EVENT_KINDS)

---States in which the orchestrator has I/O in flight: a send, a reconciling query, a replace claim.
local AWAITING_IO = { sent = true, reconciling = true, replacing = true }

---The failure exits LC-1 gives each state awaiting I/O.
local FAILURE_EVENTS = {
  sent = { "lose" },
  reconciling = { "reconcile_failed" },
  replacing = { "claim_lost_record", "claim_lost_none", "reconcile_failed" },
}

-- Generators ---------------------------------------------------------------------------------------

local function pick(rand, list)
  return list[rand(1, #list)]
end

---A SubmissionRecord as a claim stores it: settle_until = started_at + ceil(submit_ms / 1000) + 30.
local function gen_record(rand)
  local started_at = rand(1700000000, 1900000000)
  local submit_ms = rand(1, 120000)
  return {
    id = ("rec-%d"):format(rand(1, 1e6)),
    login = "octocat",
    pr = rand(1, 5000),
    commit = ("%040x"):format(rand(0, 2 ^ 31)),
    event = pick(rand, { "COMMENT", "APPROVE", "REQUEST_CHANGES" }),
    body = "looks good",
    inline_count = rand(0, 20),
    draft_revs = { ["d-" .. rand(1, 99)] = "r" .. rand(1, 99) },
    fingerprint = ("fp-%d"):format(rand(1, 1e6)),
    started_at = started_at,
    settle_until = started_at + math.ceil(submit_ms / 1000) + 30,
  }
end

---A well-formed state of the given kind, its variant fields generated.
local function gen_state(rand, kind)
  if kind == "unknown" then
    return { kind = "unknown", wait_until = rand(0, 1) == 1 and rand(1700000000, 1900000000) or nil }
  elseif kind == "reconciling" or kind == "replacing" then
    return { kind = kind, record = gen_record(rand) }
  end
  return { kind = kind }
end

---A well-formed event of the given kind, its payload generated; `around` centres `queried_at`.
local function gen_event(rand, kind, around)
  if kind == "retry" then
    return { kind = "retry", record = gen_record(rand) }
  elseif kind == "unmatched" then
    return { kind = "unmatched", queried_at = (around or 1800000000) + rand(-120, 120) }
  elseif kind == "claim_lost_record" then
    return { kind = "claim_lost_record", existing = gen_record(rand) }
  end
  return { kind = kind }
end

local function declared(from, event)
  return DECLARED[event] ~= nil and DECLARED[event][from] ~= nil
end

local function record_at(settle_until)
  return { id = "rec-1", login = "octocat", started_at = settle_until - 31, settle_until = settle_until }
end

local FIXED_RECORD = record_at(1800000031)

---A fixed well-formed state of the given kind, so a failure outside property() names the exact state.
local function fixed_state(kind)
  if kind == "reconciling" or kind == "replacing" then
    return { kind = kind, record = FIXED_RECORD }
  end
  return { kind = kind }
end

---A fixed well-formed event of the given kind; an unmatched query starts just before FIXED_RECORD's window ends.
local function fixed_event(kind)
  if kind == "retry" then
    return { kind = "retry", record = FIXED_RECORD }
  elseif kind == "unmatched" then
    return { kind = "unmatched", queried_at = FIXED_RECORD.settle_until - 31 }
  elseif kind == "claim_lost_record" then
    return { kind = "claim_lost_record", existing = FIXED_RECORD }
  end
  return { kind = kind }
end

-- Unit tests ---------------------------------------------------------------------------------------

describe("submit_machine.hydrate", function()
  it("is idle with no live record", function()
    local sm = require("lookout.core.submit_machine")
    eq({ kind = "idle" }, sm.hydrate(nil))
  end)

  it("is unknown with a live record, the same as reloading from recorded", function()
    local sm = require("lookout.core.submit_machine")
    eq({ kind = "unknown" }, sm.hydrate(record_at(1800000000)))
    eq(sm.transition({ kind = "recorded" }, { kind = "reload" }), { ok = true, state = sm.hydrate(record_at(1800000000)) })
  end)
end)

describe("submit_machine.transition", function()
  it("walks a first submission: record, send, succeed, clear", function()
    local sm = require("lookout.core.submit_machine")
    local s = { kind = "idle" }
    for _, step in ipairs({ { "record", "recorded" }, { "send", "sent" }, { "succeed", "posted" }, { "clear", "idle" } }) do
      local got = sm.transition(s, { kind = step[1] })
      eq({ ok = true, state = { kind = step[2] } }, got, step[1])
      s = got.state
    end
  end)

  it("settles a rejection and clears it", function()
    local sm = require("lookout.core.submit_machine")
    eq({ ok = true, state = { kind = "rejected" } }, sm.transition({ kind = "sent" }, { kind = "reject" }))
    eq({ ok = true, state = { kind = "idle" } }, sm.transition({ kind = "rejected" }, { kind = "clear" }))
  end)

  it("a lost send leaves the record unknown, with no wait", function()
    local sm = require("lookout.core.submit_machine")
    eq({ ok = true, state = { kind = "unknown" } }, sm.transition({ kind = "sent" }, { kind = "lose" }))
  end)

  it("reload makes recorded, sent and unknown unknown", function()
    local sm = require("lookout.core.submit_machine")
    for _, from in ipairs({ { kind = "recorded" }, { kind = "sent" }, { kind = "unknown", wait_until = 1800000031 } }) do
      eq({ ok = true, state = { kind = "unknown" } }, sm.transition(from, { kind = "reload" }), from.kind)
    end
  end)

  it("retry always enters reconciling with the record, inside the wait or not", function()
    local sm = require("lookout.core.submit_machine")
    local record = record_at(1800000031)
    for _, from in ipairs({ { kind = "unknown" }, { kind = "unknown", wait_until = 1800000031 } }) do
      eq({ ok = true, state = { kind = "reconciling", record = record } }, sm.transition(from, { kind = "retry", record = record }))
    end
  end)

  it("a match settles posted", function()
    local sm = require("lookout.core.submit_machine")
    local s = { kind = "reconciling", record = record_at(1800000031) }
    eq({ ok = true, state = { kind = "posted" } }, sm.transition(s, { kind = "match" }))
  end)

  it("unmatched before settle_until waits until settle_until", function()
    local sm = require("lookout.core.submit_machine")
    local record = record_at(1800000031)
    local got = sm.transition({ kind = "reconciling", record = record }, { kind = "unmatched", queried_at = 1800000030 })
    eq({ ok = true, state = { kind = "unknown", wait_until = 1800000031 } }, got)
  end)

  it("unmatched at settle_until enters replacing with the record", function()
    local sm = require("lookout.core.submit_machine")
    local record = record_at(1800000031)
    local got = sm.transition({ kind = "reconciling", record = record }, { kind = "unmatched", queried_at = 1800000031 })
    eq({ ok = true, state = { kind = "replacing", record = record } }, got)
  end)

  it("unmatched after settle_until enters replacing with the record", function()
    local sm = require("lookout.core.submit_machine")
    local record = record_at(1800000031)
    local got = sm.transition({ kind = "reconciling", record = record }, { kind = "unmatched", queried_at = 1800009999 })
    eq({ ok = true, state = { kind = "replacing", record = record } }, got)
  end)

  it("a won replace claim returns to recorded, from which send is legal", function()
    local sm = require("lookout.core.submit_machine")
    local got = sm.transition({ kind = "replacing", record = record_at(1800000031) }, { kind = "replaced" })
    eq({ ok = true, state = { kind = "recorded" } }, got)
    eq({ ok = true, state = { kind = "sent" } }, sm.transition(got.state, { kind = "send" }))
  end)

  it("a lost claim with a live record goes to hydrate(existing): unknown", function()
    local sm = require("lookout.core.submit_machine")
    local existing = record_at(1800000099)
    for _, from in ipairs({ { kind = "idle" }, { kind = "replacing", record = record_at(1800000031) } }) do
      local got = sm.transition(from, { kind = "claim_lost_record", existing = existing })
      eq({ ok = true, state = sm.hydrate(existing) }, got, from.kind)
      eq({ kind = "unknown" }, got.state, from.kind)
    end
  end)

  it("a lost claim without a record goes to hydrate(nil): idle", function()
    local sm = require("lookout.core.submit_machine")
    for _, from in ipairs({ { kind = "idle" }, { kind = "replacing", record = record_at(1800000031) } }) do
      eq({ ok = true, state = { kind = "idle" } }, sm.transition(from, { kind = "claim_lost_none" }), from.kind)
    end
  end)

  it("a failed query or claim falls back to unknown", function()
    local sm = require("lookout.core.submit_machine")
    for _, kind in ipairs({ "reconciling", "replacing" }) do
      local got = sm.transition({ kind = kind, record = record_at(1800000031) }, { kind = "reconcile_failed" })
      eq({ ok = true, state = { kind = "unknown" } }, got, kind)
    end
  end)

  it("s (retry) while recorded, sent, reconciling or replacing is an illegal step naming from and event", function()
    local sm = require("lookout.core.submit_machine")
    local record = record_at(1800000031)
    for _, from in ipairs({
      { kind = "recorded" },
      { kind = "sent" },
      { kind = "reconciling", record = record },
      { kind = "replacing", record = record },
    }) do
      eq({ ok = false, illegal = { from = from.kind, event = "retry" } }, sm.transition(from, { kind = "retry", record = record }))
    end
  end)

  it("send is reached only from recorded", function()
    local sm = require("lookout.core.submit_machine")
    for _, kind in ipairs(STATES) do
      local got = sm.transition(fixed_state(kind), { kind = "send" })
      eq(kind == "recorded", got.ok, kind)
    end
  end)

  it("an undeclared event kind or state kind is illegal", function()
    local sm = require("lookout.core.submit_machine")
    eq({ ok = false, illegal = { from = "idle", event = "claim_lost" } }, sm.transition({ kind = "idle" }, { kind = "claim_lost" }))
    eq({ ok = false, illegal = { from = "settled", event = "clear" } }, sm.transition({ kind = "settled" }, { kind = "clear" }))
  end)

  it("a malformed payload is a programming error, not a step", function()
    local sm = require("lookout.core.submit_machine")
    truthy(not pcall(sm.transition, { kind = "unknown" }, { kind = "retry" }), "retry without a record")
    truthy(not pcall(sm.transition, { kind = "reconciling", record = record_at(1) }, { kind = "unmatched" }), "unmatched without queried_at")
    truthy(not pcall(sm.transition, { kind = "idle" }, { kind = "claim_lost_record" }), "claim_lost_record without existing")
  end)

  it("leaves its inputs untouched", function()
    local sm = require("lookout.core.submit_machine")
    local record = record_at(1800000031)
    local s = { kind = "reconciling", record = record }
    local e = { kind = "unmatched", queried_at = 1800000000 }
    local s_copy, e_copy = vim.deepcopy(s), vim.deepcopy(e)
    sm.transition(s, e)
    eq(s_copy, s)
    eq(e_copy, e)
  end)
end)

-- Property tests -----------------------------------------------------------------------------------

describe("submit_machine properties", function()
  it("over every state and event pair, accepts exactly the declared rows", function()
    local sm = require("lookout.core.submit_machine")
    for _, from in ipairs(STATES) do
      for _, event in ipairs(EVENT_KINDS) do
        local got = sm.transition(fixed_state(from), fixed_event(event))
        if declared(from, event) then
          truthy(got.ok and vim.tbl_contains(DECLARED[event][from], got.state.kind), ("%s --%s--> not as declared"):format(from, event))
        else
          eq({ ok = false, illegal = { from = from, event = event } }, got, ("%s --%s-->"):format(from, event))
        end
      end
    end
  end)

  it("accepts exactly the declared transitions, each to its declared destination", function()
    local sm = require("lookout.core.submit_machine")
    local bogus_events = { "claim_lost", "submit", "settle", "", "RECORD" }
    local bogus_states = { "settled", "pending", "", "IDLE" }
    property(300, function(rand)
      local from = rand(1, 10) == 1 and pick(rand, bogus_states) or pick(rand, STATES)
      local event = rand(1, 10) == 1 and pick(rand, bogus_events) or pick(rand, EVENT_KINDS)
      local s = vim.tbl_contains(STATES, from) and gen_state(rand, from) or { kind = from }
      local around = s.record and s.record.settle_until
      return { state = s, event = DECLARED[event] and gen_event(rand, event, around) or { kind = event } }
    end, function(case)
      local got = sm.transition(case.state, case.event)
      local from, event = case.state.kind, case.event.kind
      if declared(from, event) then
        truthy(got.ok, ("declared %s --%s--> refused"):format(from, event))
        truthy(vim.tbl_contains(DECLARED[event][from], got.state.kind), ("%s --%s--> %s is undeclared"):format(from, event, got.state.kind))
      else
        eq({ ok = false, illegal = { from = from, event = event } }, got)
      end
    end)
  end)

  it("every reachable state is a declared variant with exactly its fields", function()
    local sm = require("lookout.core.submit_machine")
    local FIELDS = {
      idle = {},
      recorded = {},
      sent = {},
      posted = {},
      rejected = {},
      unknown = { wait_until = "number" },
      reconciling = { record = "table" },
      replacing = { record = "table" },
    }
    property(300, function(rand)
      local walk = {}
      for i = 1, rand(1, 25) do
        walk[i] = pick(rand, EVENT_KINDS)
      end
      return { start = rand(0, 1) == 1 and gen_record(rand) or false, walk = walk }
    end, function(case)
      local rand = math.random -- payloads depend on the state reached; property() seeded the sequence
      local s = sm.hydrate(case.start or nil)
      for _, kind in ipairs(case.walk) do
        local got = sm.transition(s, gen_event(rand, kind, s.record and s.record.settle_until))
        if got.ok then
          s = got.state
        end
        local fields = truthy(FIELDS[s.kind], "undeclared state " .. tostring(s.kind))
        for k, v in pairs(s) do
          truthy(k == "kind" or type(v) == fields[k], ("%s carries undeclared field %s"):format(s.kind, k))
        end
        for k, t in pairs(fields) do
          if t == "table" then
            truthy(type(s[k]) == "table", ("%s lacks %s"):format(s.kind, k))
          end
        end
      end
    end)
  end)

  it("hydrate, repeated as restarts do, lands where retry is legal, and hydrate(nil) is idle", function()
    local sm = require("lookout.core.submit_machine")
    property(function(rand)
      local restarts = {}
      for i = 1, rand(1, 6) do
        restarts[i] = rand(0, 3) > 0 and gen_record(rand) or false
      end
      return restarts
    end, function(restarts)
      for _, r in ipairs(restarts) do
        local record = r or nil
        local s = sm.hydrate(record)
        if record then
          -- a restart re-hydrates, and so does a reload of what it hydrated: both stay put
          eq(s, sm.hydrate(record))
          eq({ ok = true, state = s }, sm.transition(s, { kind = "reload" }))
          eq({ ok = true, state = { kind = "reconciling", record = record } }, sm.transition(s, { kind = "retry", record = record }))
        else
          eq({ kind = "idle" }, s)
        end
      end
    end)
  end)

  it("unmatched never yields replacing before record.settle_until", function()
    local sm = require("lookout.core.submit_machine")
    property(500, function(rand)
      local record = gen_record(rand)
      return { record = record, queried_at = record.settle_until + rand(-3600, 3600) }
    end, function(case)
      local got = sm.transition({ kind = "reconciling", record = case.record }, { kind = "unmatched", queried_at = case.queried_at })
      if case.queried_at < case.record.settle_until then
        eq({ ok = true, state = { kind = "unknown", wait_until = case.record.settle_until } }, got)
      else
        eq({ ok = true, state = { kind = "replacing", record = case.record } }, got)
      end
    end)
  end)

  it("replacing is entered only by unmatched at or after settle_until", function()
    local sm = require("lookout.core.submit_machine")
    property(300, function(rand)
      local from = pick(rand, STATES)
      local s = gen_state(rand, from)
      return { state = s, event = gen_event(rand, pick(rand, EVENT_KINDS), s.record and s.record.settle_until) }
    end, function(case)
      local got = sm.transition(case.state, case.event)
      if got.ok and got.state.kind == "replacing" then
        eq("unmatched", case.event.kind)
        truthy(case.event.queried_at >= case.state.record.settle_until, "replacing before settle_until")
      end
    end)
  end)

  it("from sent, reconciling and replacing every failure event is legal and leaves no state awaiting I/O", function()
    local sm = require("lookout.core.submit_machine")
    property(function(rand)
      local from = pick(rand, vim.tbl_keys(FAILURE_EVENTS))
      return { state = gen_state(rand, from), event = gen_event(rand, pick(rand, FAILURE_EVENTS[from])) }
    end, function(case)
      local got = sm.transition(case.state, case.event)
      truthy(got.ok, ("failure exit %s --%s--> refused"):format(case.state.kind, case.event.kind))
      truthy(not AWAITING_IO[got.state.kind], ("%s --%s--> %s still awaits I/O"):format(case.state.kind, case.event.kind, got.state.kind))
    end)
  end)
end)
