-- The in-memory ring of the last CAPACITY process runs (AD-12). Pure: `append` answers a new log and
-- never changes the one it is given; shell/process.lua holds the current log and appends every run with
-- the timeout it armed. An entry keeps only its declared fields, so no output, stdin or body is ever
-- stored (AD-8); nothing is written to disk.

---@alias lookout.LogOutcome "ok" | "failed" | "timed_out"

---@class lookout.LogEntry
---@field at integer               when the run started, on the clock the shell passes
---@field op string                the op name, never argv or a body
---@field argv_summary string
---@field ms integer               how long the run took
---@field timeout_ms integer       the timeout the run was armed with
---@field outcome lookout.LogOutcome   ok: it ended with an exit that is an answer (process's `answers`)
---@field error_kind string?       a lookout.Error kind; only on a run that did not end ok

---@class lookout.Log
---@field package ring lookout.LogEntry[]   oldest first, at most CAPACITY

local M = {}

M.CAPACITY = 200

local OUTCOMES = { ok = true, failed = true, timed_out = true }

local function is_count(v)
  return type(v) == "number" and v >= 0 and v == math.floor(v)
end

local function is_name(v)
  return type(v) == "string" and v ~= ""
end

---The declared fields of `e`, copied; raises naming the first malformed field (a caller's bug).
---@param e lookout.LogEntry
---@return lookout.LogEntry
local function parse_entry(e)
  local function check(ok, field)
    if not ok then
      error(("log entry: %s is malformed: %s"):format(field, vim.inspect(e[field])), 4) -- blame append's caller
    end
  end
  check(is_count(e.at), "at")
  check(is_name(e.op), "op")
  check(type(e.argv_summary) == "string", "argv_summary")
  check(is_count(e.ms), "ms")
  check(is_count(e.timeout_ms) and e.timeout_ms > 0, "timeout_ms")
  check(OUTCOMES[e.outcome] == true, "outcome")
  check(e.error_kind == nil or (e.outcome ~= "ok" and is_name(e.error_kind)), "error_kind")
  return {
    at = e.at,
    op = e.op,
    argv_summary = e.argv_summary,
    ms = e.ms,
    timeout_ms = e.timeout_ms,
    outcome = e.outcome,
    error_kind = e.error_kind,
  }
end

---@return lookout.Log
function M.empty()
  return { ring = {} }
end

---A new log holding `log`'s entries and `entry`, the oldest evicted past CAPACITY.
---@param log lookout.Log
---@param entry lookout.LogEntry
---@return lookout.Log
function M.append(log, entry)
  local kept = parse_entry(entry)
  local ring = log.ring
  local out = {}
  for i = math.max(1, #ring - M.CAPACITY + 2), #ring do
    out[#out + 1] = ring[i]
  end
  out[#out + 1] = kept
  return { ring = out }
end

---The entries, oldest first, as copies the caller may change.
---@param log lookout.Log
---@return lookout.LogEntry[]
function M.entries(log)
  return vim.tbl_map(vim.deepcopy, log.ring)
end

return M
