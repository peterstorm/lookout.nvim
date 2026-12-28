-- The in-memory ring of the last CAPACITY process runs (AD-12). Pure: `append` answers a new log and
-- never changes the one it is given; shell/process.lua holds the current log and appends every run with
-- the timeout it armed. An entry keeps only its declared fields, so no output, stdin or body is ever
-- stored (AD-8); nothing is written to disk. `rows` is what `:Lookout log` shows of the runs and of a Session's log
-- notes (shell/log_view).

local text = require("lookout.core.text")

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

-- What :Lookout log shows (FR-100) ------------------------------------------------------------------------

---@param s string
---@return string
local function one_line(s)
  return text.single_line(text.sanitize(s))
end

---@param e lookout.LogEntry
---@return string
local function outcome(e)
  return one_line(e.error_kind and (e.outcome .. " " .. e.error_kind) or e.outcome)
end

---One row per run: when it started, its outcome (and kind) padded to the widest, its duration
---right-aligned to the widest against the timeout it was armed with, its op and its argv summary.
---@param entries lookout.LogEntry[]
---@param stamp fun(at: integer): string
---@return { at: integer, line: string }[]
local function run_rows(entries, stamp)
  local outcomes, outcome_width, ms_width = {}, 0, 0
  for i, e in ipairs(entries) do
    outcomes[i] = outcome(e)
    outcome_width = math.max(outcome_width, #outcomes[i])
    ms_width = math.max(ms_width, #tostring(e.ms))
  end
  local row = ("%%s  %%-%ds  %%%dd ms / %%d ms  %%s  %%s"):format(outcome_width, ms_width)
  local out = {}
  for i, e in ipairs(entries) do
    out[i] = { at = e.at, line = row:format(stamp(e.at), outcomes[i], e.ms, e.timeout_ms, one_line(e.op), one_line(e.argv_summary)) }
  end
  return out
end

---The runs' rows and the notes' (when, then the line), merged by time, oldest first; on a tie the run
---first, since a note is logged after what it reports. One row says so when there is neither.
---@param entries lookout.LogEntry[]  oldest first
---@param notes lookout.LogNote[]     oldest first
---@param stamp fun(at: integer): string   a time as the rows show it
---@return string[]
function M.rows(entries, notes, stamp)
  if #entries == 0 and #notes == 0 then
    return { "no git or gh run logged yet" }
  end
  local runs, out, r, n = run_rows(entries, stamp), {}, 1, 1
  while runs[r] or notes[n] do
    if runs[r] and (not notes[n] or runs[r].at <= notes[n].at) then
      out[#out + 1] = runs[r].line
      r = r + 1
    else
      out[#out + 1] = ("%s  %s"):format(stamp(notes[n].at), one_line(notes[n].line))
      n = n + 1
    end
  end
  return out
end

return M
