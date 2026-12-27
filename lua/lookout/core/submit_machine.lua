-- LC-1: review submission as a typed reducer (AD-5, AD-6). Pure: states and events are plain tables,
-- time arrives as `queried_at`, and the orchestrator does every claim, send and query this machine
-- names. The shapes (lookout.SubmitState, SettledState, SubmitSettledEvent, SubmitStep, UnmatchedStep)
-- are declared in types/submit.lua.
--
-- Exactly once: `send` leaves only `recorded`, entered only by `record` (a won `new` claim) and
-- `replaced` (a won `replace` claim). `replacing` is entered only by the unmatched step from a query
-- started at or after the record's `settle_until`, so a premature replace cannot be expressed.
--
-- Two step functions. `unmatched` is its own, and only its step names what the orchestrator does next
-- (replace or wait), each action tied to the state that goes with it; `transition` takes every other
-- event, and since only `unmatched` enters `replacing`, its step never carries it. So the orchestrator
-- branches on the step it took and never probes the machine to learn where it went (FR-036).

local M = {}

local function to(kind)
  return function()
    return { kind = kind }
  end
end

---@param record lookout.SubmissionRecord
---@param what string
---@return lookout.SubmissionRecord
local function require_record(record, what)
  assert(type(record) == "table" and type(record.settle_until) == "number", what .. " needs a SubmissionRecord")
  return record
end

---@param from string
---@param event string
---@return lookout.Illegal
local function illegal(from, event)
  return { ok = false, illegal = { from = from, event = event } }
end

---event kind -> { from: set of state kinds, to: fun(state, event): SettledState }; every event but unmatched
---@type table<string, { from: table<string, true>, to: fun(s: lookout.SubmitState, e: lookout.SubmitSettledEvent): lookout.SettledState }>
local RULES = {
  record = { from = { idle = true }, to = to("recorded") },
  send = { from = { recorded = true }, to = to("sent") },
  succeed = { from = { sent = true }, to = to("posted") },
  reject = { from = { sent = true }, to = to("rejected") },
  lose = { from = { sent = true }, to = to("unknown") },
  reload = { from = { recorded = true, sent = true, unknown = true }, to = to("unknown") },
  retry = {
    from = { unknown = true },
    to = function(_, e)
      return { kind = "reconciling", record = require_record(e.record, "retry") }
    end,
  },
  match = { from = { reconciling = true }, to = to("posted") },
  replaced = { from = { replacing = true }, to = to("recorded") },
  claim_lost_record = {
    from = { idle = true, replacing = true },
    to = function(_, e)
      return M.hydrate(require_record(e.existing, "claim_lost_record"))
    end,
  },
  claim_lost_none = {
    from = { idle = true, replacing = true },
    to = function()
      return M.hydrate(nil)
    end,
  },
  reconcile_failed = { from = { reconciling = true, replacing = true }, to = to("unknown") },
  clear = { from = { posted = true, rejected = true }, to = to("idle") },
}

---One LC-1 step on any event but `unmatched`. An undeclared (state, event) pair is an illegal step, not
---an error: `s` pressed while a submission is in flight is one, and does nothing. A declared event with
---a malformed payload, and an `unmatched` event (it has its own step), are programming errors and raise.
---@param s lookout.SubmitState
---@param e lookout.SubmitSettledEvent
---@return lookout.SubmitStep
function M.transition(s, e)
  assert(e.kind ~= "unmatched", "unmatched is its own step: submit_machine.unmatched(state, queried_at)")
  local rule = RULES[e.kind]
  if rule == nil or not rule.from[s.kind] then
    return illegal(tostring(s.kind), tostring(e.kind))
  end
  return { ok = true, state = rule.to(s, e) }
end

---LC-1's unmatched step: the reconciling query, started at `queried_at`, found no review. From the
---record's `settle_until` on the next action is replace (state replacing{record}); before it, wait (state
---unknown{wait_until = settle_until}). From any state but reconciling it is the illegal step.
---@param s lookout.SubmitState
---@param queried_at integer  read just before the query started
---@return lookout.UnmatchedStep
function M.unmatched(s, queried_at)
  if s.kind ~= "reconciling" then
    return illegal(tostring(s.kind), "unmatched")
  end
  assert(type(queried_at) == "number", "unmatched needs queried_at")
  local record = s.record
  if queried_at >= record.settle_until then
    return { ok = true, next = "replace", state = { kind = "replacing", record = record } }
  end
  return { ok = true, next = "wait", state = { kind = "unknown", wait_until = record.settle_until } }
end

---The state a tab starts in, after any number of restarts: `idle` with no live record, else what a
---reload of `recorded` gives (`unknown`), from which `retry` reconciles before anything is sent.
---@param record lookout.SubmissionRecord?
---@return lookout.SettledState
function M.hydrate(record)
  if record == nil then
    return { kind = "idle" }
  end
  return M.transition({ kind = "recorded" }, { kind = "reload" }).state
end

return M
