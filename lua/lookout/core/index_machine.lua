-- LC-2: the PR index's freshness (AD-18), a pure typed reducer.
--
-- transition(state, event) accepts exactly LC-2's table and answers every other step as illegal,
-- including a quiet `fail` and a loud `switch_off` (AD-27). decide(state, reason, now, ttl_s) says
-- whether a refresh trigger may call gh; good_index(state) is the index a fresh or stale state holds;
-- age_minutes(state, now) feeds the statusline's `stale Nm`.
-- Time arrives as a parameter (INV-1). Types: lookout.IndexState, lookout.IndexEvent and
-- lookout.RefreshDecision in types/overlay.lua.

local result = require("lookout.core.result")

local M = {}

---The half of AD-27's split `e` falls in, as result.split decides: quiet errors switch the overlay off,
---loud ones make it stale or failing. nil when `e` is not an Error of the closed set: split raises that
---as a defect, but here it only makes the step illegal.
---@param e any
---@return "quiet"|"loud"|nil
local function half_of(e)
  if type(e) ~= "table" then
    return nil
  end
  local ok, split = pcall(result.split, e)
  return ok and split.kind or nil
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

---The error class each event kind must carry, when it carries one.
local CARRIES = {
  fail = function(e)
    return half_of(e.error) == "loud"
  end,
  switch_off = function(e)
    return half_of(e.reason) == "quiet"
  end,
}

---@param s lookout.IndexState
---@param e lookout.IndexEvent
---@return { ok: true, state: lookout.IndexState } | { ok: false, illegal: { from: string, event: string } }
function M.transition(s, e)
  local step = (STEPS[e.kind] or {})[s.kind]
  local carries = CARRIES[e.kind]
  if not step or (carries and not carries(e)) then
    return { ok = false, illegal = { from = s.kind, event = e.kind } }
  end
  return { ok = true, state = step(s, e) }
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
