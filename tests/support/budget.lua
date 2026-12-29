-- tests/support/budget: the time budgets the environment declares, for specs that do not load the world.
--
--   WAIT_MS          the bounded wait of every spec's wait_for (LOOKOUT_WAIT_MS; 1500 by default, CI sets
--                    5000 for its loaded runners). support.world re-exports it.
--   nfr001(delay_ms) NFR-001's limits for a case whose slow process answers after `delay_ms`.
--   timeout_ms(limit_ms, slow_ms)
--                    the timeout for a case whose other processes of that kind must answer within it.
--   answer_bound(due_ms, slack_ms, slow_ms)
--                    the latest a stopped or failed run may answer: due plus scaled slack, below `slow_ms`.

local M = {}

---How much a loaded host stretches dispatch and ticks: WAIT_MS against its 1500 ms default, at least 1.
---@return number
function M.load()
  return math.max(1, M.WAIT_MS / 1500)
end

M.WAIT_MS = tonumber(vim.env.LOOKOUT_WAIT_MS) or 1500

---NFR-001's limits, 50 ms for a dispatch to return and 100 ms for the longest block of the loop (support.loop_monitor),
---hold on an idle editor; a loaded host stretches every dispatch and tick without any lookout
---regression. The slack scales with WAIT_MS against its 1500 ms default (CI's 5000 gives 166 and 333 ms)
---and is capped at a quarter and a half of `delay_ms`, the slow process's answer time. A dispatch that
---waited for that process synchronously takes at least `delay_ms`, so it fails under any budget: the
---cases still tell blocking from non-blocking.
---@param delay_ms integer
---@return { return_ms: integer, gap_ms: integer }
function M.nfr001(delay_ms)
  local load = M.load()
  return {
    return_ms = math.floor(math.min(50 * load, delay_ms / 4)),
    gap_ms = math.floor(math.min(100 * load, delay_ms / 2)),
  }
end

---The timeout to configure for a kind of process in a case that has one of them answer only after
---`slow_ms`, past the timeout, and needs the others to answer within it: `limit_ms` scaled by load(),
---as a loaded host takes longer to start each process, and capped at three quarters of `slow_ms`, so
---the slow process is stopped under any budget.
---@param limit_ms integer
---@param slow_ms integer
---@return integer
function M.timeout_ms(limit_ms, slow_ms)
  return math.floor(math.min(limit_ms * M.load(), slow_ms * 3 / 4))
end

---The latest a run may answer that is due at `due_ms` (its timeout, plus a kill grace), where a run that
---waited for its slow process instead would answer at `slow_ms` or later: `due_ms` plus `slack_ms`
---scaled by load(), capped at `slow_ms`. A spec asserts `ms < answer_bound(...)`, so the case still tells
---a run that was stopped on time from one that waited, under any budget.
---@param due_ms integer
---@param slack_ms integer
---@param slow_ms integer
---@return integer
function M.answer_bound(due_ms, slack_ms, slow_ms)
  return math.floor(math.min(due_ms + slack_ms * M.load(), slow_ms))
end

return M
