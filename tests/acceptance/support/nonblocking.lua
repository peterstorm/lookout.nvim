-- NFR-001's non-blocking observer, reusable: run a dispatch with a repeating timer going, then the event
-- loop until the delayed process the dispatch started has exited; answer how long the dispatch took to
-- return and the longest the timer went without firing. assert_non_blocking holds those to the limits
-- (support/budget.lua's nfr001, scaled for a loaded host).
--
--   local nb = require("acceptance.support.nonblocking")
--   local o = nb.observe(function() review("7") end, exits_at, ":Review 7", { delay_ms = 1000 })
--   nb.assert_non_blocking(o, ":Review 7", require("support.budget").nfr001(1000))
--
-- For a spec that waits for something of its own: tick_monitor() is that timer, timed(fn) a dispatch's time.

local world = require("support.world")

local M = {}

---The timer's period: the gap a running editor never exceeds by much.
M.TICK_MS = 10

---@class nonblocking.Observation
---@field returned_ms number   how long the dispatch call took to return
---@field exits_at number      wall-clock ms by which the delayed process exits (at the earliest)
---@field returned_at number   wall-clock ms at which the dispatch returned
---@field gap_ms number        the longest the timer went without firing until that process exited

---Wall-clock milliseconds (the clock the stand-ins log their calls on).
---@return number
function M.wall_ms()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1000 + usec / 1000
end

---Milliseconds one dispatch call took to return.
---@param fn fun()
---@return number
function M.timed(fn)
  local t0 = vim.uv.hrtime()
  fn()
  return (vim.uv.hrtime() - t0) / 1e6
end

---Starts a TICK_MS repeating timer. `stop()` ends it and answers the longest it went without firing, in ms, from the
---start and up to the stop, and how often it fired.
---@return { stop: fun(): number, integer }
function M.tick_monitor()
  local last, gap, ticks = vim.uv.hrtime(), 0, 0
  local function passed()
    local now = vim.uv.hrtime()
    gap, last = math.max(gap, now - last), now
  end
  local timer = assert(vim.uv.new_timer())
  timer:start(M.TICK_MS, M.TICK_MS, function()
    ticks = ticks + 1
    passed()
  end)
  return {
    stop = function()
      passed()
      timer:stop()
      timer:close()
      return gap / 1e6, ticks
    end,
  }
end

---Runs `dispatch` with a TICK_MS repeating timer going, then the event loop until the delayed process
---has exited (`exits_at()` answers its exit time, nil until known) and 50 ms more, for at most
---`opts.delay_ms` + the wait budget.
---@param dispatch fun()
---@param exits_at fun(): number?
---@param what string
---@param opts { delay_ms: integer }
---@return nonblocking.Observation
function M.observe(dispatch, exits_at, what, opts)
  local monitor = M.tick_monitor()
  local t0 = vim.uv.hrtime()
  local ok, e = pcall(dispatch)
  local returned, returned_at = vim.uv.hrtime(), M.wall_ms()
  local exit
  if ok then
    vim.wait(opts.delay_ms + world.WAIT_MS, function()
      exit = exits_at()
      return exit ~= nil and M.wall_ms() >= exit + 50
    end, 5)
  end
  local gap_ms = monitor.stop()
  if not ok then
    error(e, 0)
  end
  truthy(exit, what .. ": the delayed process never ran")
  return { returned_ms = (returned - t0) / 1e6, returned_at = returned_at, exits_at = exit, gap_ms = gap_ms }
end

---NFR-001: the dispatch returned at once, before its process exited, and the editor kept running.
---@param o nonblocking.Observation
---@param what string
---@param limits { return_ms: number, gap_ms: number }
function M.assert_non_blocking(o, what, limits)
  truthy(o.returned_ms <= limits.return_ms, ("%s took %.1f ms to return (at most %d)"):format(what, o.returned_ms, limits.return_ms))
  truthy(o.returned_at < o.exits_at, ("%s returned %.0f ms after its process exited"):format(what, o.returned_at - o.exits_at))
  truthy(o.gap_ms <= limits.gap_ms, ("the %d ms timer went %.1f ms without firing after %s (at most %d)"):format(M.TICK_MS, o.gap_ms, what, limits.gap_ms))
end

return M
