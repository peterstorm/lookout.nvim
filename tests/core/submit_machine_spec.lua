-- core/submit_machine: LC-1, review submission as a typed reducer (AD-5, AD-6). Pure: states and events
-- are plain tables, time arrives as `queried_at`.
--
-- The table below is the plan's LC-1 transition table, written out independently of the machine, so
-- the properties check the machine against the plan rather than against itself. `claim_lost` is two
-- events (a live record exists: hydrate(existing) = unknown; none: hydrate(nil) = idle), so every row
-- has one destination except `unmatched`, whose destination is the settle-window guard. `unmatched` is
-- its own step, `sm.unmatched(state, queried_at)`, which names the next action; every other event goes
-- through `sm.transition`. `take` below feeds each event to the function LC-1 gives it, so one table
-- judges both.

local sm = require("lookout.core.submit_machine")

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

---Every event `transition` takes: all of LC-1's but unmatched.
local SETTLED_EVENT_KINDS = vim.tbl_filter(function(kind)
  return kind ~= "unmatched"
end, EVENT_KINDS)

---The won claims: a `new` claim (record) and a `replace` claim (replaced). Only they enter `recorded`.
local WON_CLAIM = { record = true, replaced = true }

---States in which the orchestrator has I/O in flight: a send, a reconciling query, a replace claim.
local AWAITING_IO = { sent = true, reconciling = true, replacing = true }

---The failure exits LC-1 gives each state awaiting I/O.
local FAILURE_EVENTS = {
  sent = { "lose" },
  reconciling = { "reconcile_failed" },
  replacing = { "claim_lost_record", "claim_lost_none", "reconcile_failed" },
}

---The fields each state variant carries besides `kind`, by Lua type.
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

---One LC-1 step, through the function the machine gives the event.
local function take(s, e)
  if e.kind == "unmatched" then
    return sm.unmatched(s, e.queried_at)
  end
  return sm.transition(s, e)
end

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
    typed = "looks good",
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

---A fixed well-formed event of the given kind; `queried_at` defaults to just before FIXED_RECORD's window ends.
local function fixed_event(kind, queried_at)
  if kind == "retry" then
    return { kind = "retry", record = FIXED_RECORD }
  elseif kind == "unmatched" then
    return { kind = "unmatched", queried_at = queried_at or FIXED_RECORD.settle_until - 31 }
  elseif kind == "claim_lost_record" then
    return { kind = "claim_lost_record", existing = FIXED_RECORD }
  end
  return { kind = kind }
end

---Fails unless `got` is the step LC-1 declares for (from, event): the illegal step naming both kinds
---when undeclared, else a legal step to a declared destination, carrying `next` exactly when the event
---is unmatched, tied to its state (replace: replacing{the record}; wait: unknown{settle_until}).
local function check_step(from, e, got)
  local event = e.kind
  local what = ("%s --%s-->"):format(tostring(from.kind), tostring(event))
  if not declared(from.kind, event) then
    eq({ ok = false, illegal = { from = from.kind, event = event } }, got, what)
    return
  end
  truthy(got.ok, what .. " refused")
  truthy(vim.tbl_contains(DECLARED[event][from.kind], got.state.kind), ("%s %s is undeclared"):format(what, got.state.kind))
  if event ~= "unmatched" then
    eq(nil, got.next, what .. " names a next action")
    return
  end
  local settle_until = from.record.settle_until
  if e.queried_at >= settle_until then
    eq({ ok = true, next = "replace", state = { kind = "replacing", record = from.record } }, got, what)
  else
    eq({ ok = true, next = "wait", state = { kind = "unknown", wait_until = settle_until } }, got, what)
  end
end

-- Unit tests ---------------------------------------------------------------------------------------

describe("submit_machine.hydrate", function()
  it("is idle with no live record", function()
    eq({ kind = "idle" }, sm.hydrate(nil))
  end)

  it("is unknown with a live record, the same as reloading from recorded", function()
    eq({ kind = "unknown" }, sm.hydrate(record_at(1800000000)))
    eq(sm.transition({ kind = "recorded" }, { kind = "reload" }), { ok = true, state = sm.hydrate(record_at(1800000000)) })
  end)
end)

describe("submit_machine.transition", function()
  it("walks a first submission: record, send, succeed, clear", function()
    local s = { kind = "idle" }
    for _, step in ipairs({ { "record", "recorded" }, { "send", "sent" }, { "succeed", "posted" }, { "clear", "idle" } }) do
      local got = sm.transition(s, { kind = step[1] })
      eq({ ok = true, state = { kind = step[2] } }, got, step[1])
      s = got.state
    end
  end)

  it("settles a rejection and clears it", function()
    eq({ ok = true, state = { kind = "rejected" } }, sm.transition({ kind = "sent" }, { kind = "reject" }))
    eq({ ok = true, state = { kind = "idle" } }, sm.transition({ kind = "rejected" }, { kind = "clear" }))
  end)

  it("a lost send leaves the record unknown, with no wait", function()
    eq({ ok = true, state = { kind = "unknown" } }, sm.transition({ kind = "sent" }, { kind = "lose" }))
  end)

  it("reload makes recorded, sent and unknown unknown", function()
    for _, from in ipairs({ { kind = "recorded" }, { kind = "sent" }, { kind = "unknown", wait_until = 1800000031 } }) do
      eq({ ok = true, state = { kind = "unknown" } }, sm.transition(from, { kind = "reload" }), from.kind)
    end
  end)

  it("retry always enters reconciling with the record, inside the wait or not", function()
    local record = record_at(1800000031)
    for _, from in ipairs({ { kind = "unknown" }, { kind = "unknown", wait_until = 1800000031 } }) do
      eq({ ok = true, state = { kind = "reconciling", record = record } }, sm.transition(from, { kind = "retry", record = record }))
    end
  end)

  it("a match settles posted", function()
    local s = { kind = "reconciling", record = record_at(1800000031) }
    eq({ ok = true, state = { kind = "posted" } }, sm.transition(s, { kind = "match" }))
  end)

  it("a won replace claim returns to recorded, from which send is legal", function()
    local got = sm.transition({ kind = "replacing", record = record_at(1800000031) }, { kind = "replaced" })
    eq({ ok = true, state = { kind = "recorded" } }, got)
    eq({ ok = true, state = { kind = "sent" } }, sm.transition(got.state, { kind = "send" }))
  end)

  it("a lost claim with a live record goes to hydrate(existing): unknown", function()
    local existing = record_at(1800000099)
    for _, from in ipairs({ { kind = "idle" }, { kind = "replacing", record = record_at(1800000031) } }) do
      local got = sm.transition(from, { kind = "claim_lost_record", existing = existing })
      eq({ ok = true, state = sm.hydrate(existing) }, got, from.kind)
      eq({ kind = "unknown" }, got.state, from.kind)
    end
  end)

  it("a lost claim without a record goes to hydrate(nil): idle", function()
    for _, from in ipairs({ { kind = "idle" }, { kind = "replacing", record = record_at(1800000031) } }) do
      eq({ ok = true, state = { kind = "idle" } }, sm.transition(from, { kind = "claim_lost_none" }), from.kind)
    end
  end)

  it("a failed query or claim falls back to unknown", function()
    for _, kind in ipairs({ "reconciling", "replacing" }) do
      local got = sm.transition({ kind = kind, record = record_at(1800000031) }, { kind = "reconcile_failed" })
      eq({ ok = true, state = { kind = "unknown" } }, got, kind)
    end
  end)

  it("s (retry) while recorded, sent, reconciling or replacing is an illegal step naming from and event", function()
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
    for _, kind in ipairs(STATES) do
      local got = sm.transition(fixed_state(kind), { kind = "send" })
      eq(kind == "recorded", got.ok, kind)
    end
  end)

  it("an undeclared event kind or state kind is illegal", function()
    eq({ ok = false, illegal = { from = "idle", event = "claim_lost" } }, sm.transition({ kind = "idle" }, { kind = "claim_lost" }))
    eq({ ok = false, illegal = { from = "settled", event = "clear" } }, sm.transition({ kind = "settled" }, { kind = "clear" }))
    eq({ ok = false, illegal = { from = "settled", event = "unmatched" } }, sm.unmatched({ kind = "settled" }, 1800000000))
  end)

  it("an unmatched event is a defect: it raises from every state, legal there or not, and names its own step", function()
    for _, kind in ipairs(STATES) do
      local ok, msg = pcall(sm.transition, fixed_state(kind), fixed_event("unmatched"))
      truthy(not ok, kind .. " --unmatched--> through transition did not raise")
      truthy(tostring(msg):find("submit_machine.unmatched", 1, true), msg)
    end
  end)

  it("a malformed payload is a programming error, not a step", function()
    truthy(not pcall(sm.transition, { kind = "unknown" }, { kind = "retry" }), "retry without a record")
    truthy(not pcall(sm.unmatched, { kind = "reconciling", record = record_at(1) }, nil), "unmatched without queried_at")
    truthy(not pcall(sm.transition, { kind = "idle" }, { kind = "claim_lost_record" }), "claim_lost_record without existing")
  end)

  it("leaves its inputs untouched, and so does unmatched", function()
    local record = record_at(1800000031)
    local s = { kind = "reconciling", record = record }
    local e = { kind = "match" }
    local s_copy, e_copy = vim.deepcopy(s), vim.deepcopy(e)
    sm.transition(s, e)
    sm.unmatched(s, 1800000000)
    sm.unmatched(s, 1800009999)
    eq(s_copy, s)
    eq(e_copy, e)
  end)
end)

describe("submit_machine.unmatched", function()
  it("AS-033: before the settle window ends the next action is wait, in unknown naming settle_until", function()
    local record = record_at(1800000031)
    local got = sm.unmatched({ kind = "reconciling", record = record }, 1800000030)
    eq({ ok = true, next = "wait", state = { kind = "unknown", wait_until = 1800000031 } }, got)
  end)

  it("at settle_until and after it the next action is replace, in replacing with the record", function()
    local record = record_at(1800000031)
    for _, queried_at in ipairs({ 1800000031, 1800009999 }) do
      local got = sm.unmatched({ kind = "reconciling", record = record }, queried_at)
      eq({ ok = true, next = "replace", state = { kind = "replacing", record = record } }, got, queried_at)
    end
  end)

  it("from every state but reconciling it is the illegal step, naming no next action", function()
    for _, kind in ipairs(STATES) do
      if kind ~= "reconciling" then
        eq({ ok = false, illegal = { from = kind, event = "unmatched" } }, sm.unmatched(fixed_state(kind), FIXED_RECORD.settle_until), kind)
      end
    end
  end)
end)

-- Property tests -----------------------------------------------------------------------------------

describe("submit_machine properties", function()
  it("AS-034: over every state and event pair, transition and unmatched accept exactly the declared rows", function()
    for _, from in ipairs(STATES) do
      for _, event in ipairs(EVENT_KINDS) do
        local s = fixed_state(from)
        for _, queried_at in ipairs(event == "unmatched" and { FIXED_RECORD.settle_until - 1, FIXED_RECORD.settle_until } or { false }) do
          local e = fixed_event(event, queried_at or nil)
          check_step(s, e, take(s, e))
        end
      end
    end
  end)

  it("AS-034: over generated walks no undeclared step is accepted, every state is a declared variant, and at most one send follows each won claim", function()
    local bogus_events = { "claim_lost", "submit", "settle", "", "RECORD" }
    property(300, function(rand)
      local walk = {}
      for i = 1, rand(1, 25) do
        walk[i] = rand(1, 10) == 1 and pick(rand, bogus_events) or pick(rand, EVENT_KINDS)
      end
      return { start = rand(0, 1) == 1 and gen_record(rand) or false, walk = walk }
    end, function(case)
      local rand = math.random -- payloads depend on the state reached; property() seeded the sequence
      local s = sm.hydrate(case.start or nil)
      local unsent = false -- a won claim no send has followed yet
      for _, kind in ipairs(case.walk) do
        local e = DECLARED[kind] and gen_event(rand, kind, s.record and s.record.settle_until) or { kind = kind }
        local got = take(s, e)
        check_step(s, e, got)
        if got.ok then
          if WON_CLAIM[kind] then
            unsent = true
          elseif kind == "send" then
            truthy(unsent, "a send no won claim preceded, or a second send after one claim")
            unsent = false
          end
          s = got.state
        end
        local fields = FIELDS[s.kind]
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

  it("transition never answers replacing nor names a next action, from any state on any event it takes", function()
    property(300, function(rand)
      local s = gen_state(rand, pick(rand, STATES))
      return { state = s, event = gen_event(rand, pick(rand, SETTLED_EVENT_KINDS)) }
    end, function(case)
      local got = sm.transition(case.state, case.event)
      eq(nil, got.next)
      truthy(not (got.ok and got.state.kind == "replacing"), "transition entered replacing")
    end)
  end)

  it("AS-033: unmatched answers replace exactly when queried_at >= settle_until, else wait until settle_until", function()
    property(500, function(rand)
      local record = gen_record(rand)
      return { record = record, queried_at = record.settle_until + rand(-3600, 3600) }
    end, function(case)
      local got = sm.unmatched({ kind = "reconciling", record = case.record }, case.queried_at)
      if case.queried_at < case.record.settle_until then
        eq({ ok = true, next = "wait", state = { kind = "unknown", wait_until = case.record.settle_until } }, got)
      else
        eq({ ok = true, next = "replace", state = { kind = "replacing", record = case.record } }, got)
      end
    end)
  end)

  it("hydrate, repeated as restarts do, lands where retry is legal, and hydrate(nil) is idle", function()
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

  it("from sent, reconciling and replacing every failure event is legal and leaves no state awaiting I/O", function()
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
