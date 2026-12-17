-- LC-1: review submission as a typed reducer (AD-5). Pure: states and events are plain tables, time
-- arrives as `queried_at`, and the orchestrator does every claim, send and query this machine names.
--
-- Exactly once: `send` leaves only `recorded`, entered only by `record` (a won `new` claim) and
-- `replaced` (a won `replace` claim). `replacing` is entered only by `unmatched` from a query started
-- at or after the record's `settle_until`, so a premature replace cannot be expressed.
--
-- Shape (the plan's LC-1 with the accepted review advisory): `reconciling` and `replacing` carry the
-- record, `unknown` carries its `wait_until`, and `claim_lost` is two named events, so every row has
-- one destination except `unmatched`, whose destination is the settle-window guard.

---@alias lookout.SubmitState
---| { kind: "idle" }
---| { kind: "recorded" }                                       -- a won claim; sending is next
---| { kind: "sent" }                                           -- addPullRequestReview in flight
---| { kind: "posted" }                                         -- settle posted, then clear
---| { kind: "rejected" }                                       -- settle rejected, then clear
---| { kind: "unknown", wait_until: integer? }                  -- a live record, outcome not known
---| { kind: "reconciling", record: lookout.SubmissionRecord }  -- my_reviews query in flight
---| { kind: "replacing", record: lookout.SubmissionRecord }    -- replace claim of `record` in flight

---@alias lookout.SubmitEvent
---| { kind: "record"|"send"|"succeed"|"reject"|"lose"|"reload"|"match"|"replaced"|"reconcile_failed"|"clear" }
---| { kind: "retry", record: lookout.SubmissionRecord }                 -- the live record to reconcile
---| { kind: "unmatched", queried_at: integer }                          -- read just before the query
---| { kind: "claim_lost_record", existing: lookout.SubmissionRecord }   -- another live record won
---| { kind: "claim_lost_none" }                                         -- lost, and no record is live

---@alias lookout.SubmitStep
---| { ok: true, state: lookout.SubmitState }
---| { ok: false, illegal: { from: string, event: string } }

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

---event kind -> { from: set of state kinds, to: fun(state, event): SubmitState }
---@type table<string, { from: table<string, true>, to: fun(s: lookout.SubmitState, e: lookout.SubmitEvent): lookout.SubmitState }>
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
  unmatched = {
    from = { reconciling = true },
    to = function(s, e)
      assert(type(e.queried_at) == "number", "unmatched needs queried_at")
      if e.queried_at >= s.record.settle_until then
        return { kind = "replacing", record = s.record }
      end
      return { kind = "unknown", wait_until = s.record.settle_until }
    end,
  },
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

---One step of LC-1. An undeclared (state, event) pair is an illegal step, not an error: `s` pressed
---while a submission is in flight is one, and does nothing. A declared event with a malformed payload
---is a programming error and raises.
---@param s lookout.SubmitState
---@param e lookout.SubmitEvent
---@return lookout.SubmitStep
function M.transition(s, e)
  local rule = RULES[e.kind]
  if rule == nil or not rule.from[s.kind] then
    return { ok = false, illegal = { from = tostring(s.kind), event = tostring(e.kind) } }
  end
  return { ok = true, state = rule.to(s, e) }
end

---The state a tab starts in, after any number of restarts: `idle` with no live record, else what a
---reload of `recorded` gives (`unknown`), from which `retry` reconciles before anything is sent.
---@param record lookout.SubmissionRecord?
---@return lookout.SubmitState
function M.hydrate(record)
  if record == nil then
    return { kind = "idle" }
  end
  return M.transition({ kind = "recorded" }, { kind = "reload" }).state
end

return M
