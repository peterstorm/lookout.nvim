-- tests/support/budget: the time budgets the environment declares, for specs that do not load the world.
--
--   WAIT_MS          the bounded wait of every spec's wait_for (LOOKOUT_WAIT_MS; 1500 by default, CI sets
--                    5000 for its loaded runners). support.world re-exports it.
--   nfr001(delay_ms) NFR-001's limits for a case whose slow process answers after `delay_ms`.

local M = {}

M.WAIT_MS = tonumber(vim.env.LOOKOUT_WAIT_MS) or 1500

---NFR-001's limits, 50 ms for a dispatch to return and 100 ms for the longest wait of a 10 ms timer,
---hold on an idle editor; a loaded host stretches every dispatch and tick without any lookout
---regression. The slack scales with WAIT_MS against its 1500 ms default (CI's 5000 gives 166 and 333 ms)
---and is capped at a quarter and a half of `delay_ms`, the slow process's answer time. A dispatch that
---waited for that process synchronously takes at least `delay_ms`, so it fails under any budget: the
---cases still tell blocking from non-blocking.
---@param delay_ms integer
---@return { return_ms: integer, gap_ms: integer }
function M.nfr001(delay_ms)
  local load = math.max(1, M.WAIT_MS / 1500)
  return {
    return_ms = math.floor(math.min(50 * load, delay_ms / 4)),
    gap_ms = math.floor(math.min(100 * load, delay_ms / 2)),
  }
end

return M
