-- LC-2: the PR index's freshness (AD-18), a pure typed reducer.
--
-- transition(state, event) accepts exactly LC-2's table and answers every other step as illegal,
-- including a quiet `fail` and a loud `switch_off` (AD-27); an illegal step whose event carries no error,
-- or one outside the closed set, names that cause, so the Session's raise of it says what was wrong.
-- failure_event(e, at) is the event a failure drives. decide(state, reason, now, ttl_s) says whether a
-- refresh trigger may call gh; good_index(state) is the index a fresh or stale state holds,
-- open_heads(index) the PRs an index holds open, each with its head;
-- age_minutes(state, now) feeds the statusline's `stale Nm`.
-- Time arrives as a parameter (INV-1). Types: lookout.IndexState, lookout.IndexEvent and
-- lookout.RefreshDecision in types/overlay.lua.

local result = require("lookout.core.result")

local M = {}

---The half of AD-27's split `e` falls in, as result.split decides: quiet errors switch the overlay off,
---loud ones make it stale or failing. nil, with the cause, when `e` is no Error of the closed set: split
---raises that as a defect, but here it only makes the step illegal, and the cause travels with it.
---@param e any
---@return "quiet"|"loud"|nil half
---@return string? cause  set iff half is nil
local function half_of(e)
  if type(e) ~= "table" then
    return nil, "the event carries no error"
  end
  local ok, split = pcall(result.split, e)
  if not ok then
    return nil, "error kind outside the closed set: " .. tostring(e.kind)
  end
  return split.kind
end

---LC-2's table: event kind -> from kind -> the step building the next state. Absent means illegal.
---@type table<string, table<string, fun(s: lookout.IndexState, e: lookout.IndexEvent): lookout.IndexState>>
local STEPS = {}

local function to_fresh(_, e)
  return { kind = "fresh", index = e.index, at = e.at, tried_at = e.at }
end
STEPS.succeed = { empty = to_fresh, fresh = to_fresh, stale = to_fresh, failing = to_fresh }

local function to_stale(s, e)
  return { kind = "stale", index = s.index, at = s.at, tried_at = e.at, error = e.error }
end
local function to_failing(_, e)
  return { kind = "failing", tried_at = e.at, error = e.error }
end
STEPS.fail = { fresh = to_stale, stale = to_stale, empty = to_failing, failing = to_failing }

local function to_off(_, e)
  return { kind = "off", reason = e.reason }
end
STEPS.switch_off = { empty = to_off, fresh = to_off, stale = to_off, failing = to_off }

STEPS.reset = {
  off = function()
    return { kind = "empty" }
  end,
}

---The half of the split each event kind's error must fall in, and the field that carries it.
---@type table<string, { field: string, half: "quiet"|"loud" }>
local CARRIES = {
  fail = { field = "error", half = "loud" },
  switch_off = { field = "reason", half = "quiet" },
}

---@param s lookout.IndexState
---@param e lookout.IndexEvent
---@return { ok: true, state: lookout.IndexState } | { ok: false, illegal: { from: string, event: string, cause: string? } }
function M.transition(s, e)
  local step = (STEPS[e.kind] or {})[s.kind]
  local carries = CARRIES[e.kind]
  local half, cause
  if carries then
    half, cause = half_of(e[carries.field])
  end
  if not step or (carries and half ~= carries.half) then
    return { ok = false, illegal = { from = s.kind, event = e.kind, cause = cause } }
  end
  return { ok = true, state = step(s, e) }
end

---The LC-2 event a failure drives: a quiet error switches the overlay off, a loud one fails the index.
---An error outside the closed set drives `fail`, which transition refuses, naming that cause.
---@param e lookout.Error
---@param at integer  epoch seconds
---@return lookout.IndexEvent
function M.failure_event(e, at)
  if half_of(e) == "quiet" then
    return { kind = "switch_off", reason = e }
  end
  return { kind = "fail", error = e, at = at }
end

---@param s lookout.IndexState
---@param now integer
---@return integer? reset_at  set while a rate_limited failure's gate is closed (AD-13)
local function closed_gate(s, now)
  local err = (s.kind == "stale" or s.kind == "failing") and s.error or nil
  if err and err.kind == "rate_limited" and now < err.reset_at then
    return err.reset_at
  end
  return nil
end

---@param s lookout.IndexState
---@param reason "focus"|"enter"|"manual"
---@param now integer epoch seconds
---@param ttl_s integer
---@return lookout.RefreshDecision
function M.decide(s, reason, now, ttl_s)
  if s.kind == "off" then
    return reason == "manual" and { kind = "go", reset = true } or { kind = "skip" }
  end
  local reset_at = closed_gate(s, now)
  if reset_at then
    return { kind = "gated", reset_at = reset_at }
  end
  if reason == "enter" and s.tried_at and now - s.tried_at < ttl_s then
    return { kind = "skip" }
  end
  return { kind = "go", reset = false }
end

---The last good index a state holds: a fresh state's, or the one a stale state keeps; nil in empty,
---failing and off. The one place that says which states hold a good index.
---@param s lookout.IndexState
---@return lookout.PrIndex?
function M.good_index(s)
  return (s.kind == "fresh" or s.kind == "stale") and s.index or nil
end

---The PRs an index holds open, by number, each with its head.
---@param index lookout.PrIndex
---@return table<integer, lookout.Sha>
function M.open_heads(index)
  local heads = {}
  for _, pr in ipairs(index.prs) do
    heads[pr.number] = pr.head_oid
  end
  return heads
end

---Whole minutes since the last good index, for the statusline's `stale Nm`; nil unless stale.
---@param s lookout.IndexState
---@param now integer epoch seconds
---@return integer?
function M.age_minutes(s, now)
  if s.kind ~= "stale" then
    return nil
  end
  return math.floor(math.max(0, now - s.at) / 60)
end

return M
