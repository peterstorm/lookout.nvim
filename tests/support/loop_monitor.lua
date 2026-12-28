-- tests/support/loop_monitor: how long the editor's event loop was blocked while a case ran (NFR-001).
--
--   local monitor = require("support.loop_monitor").start()
--   ...                                      -- dispatch, then run the event loop
--   local gap_ms, ticks = monitor.stop()     -- hold gap_ms to support.budget's nfr001().gap_ms
--
-- A TICK_MS timer on the loop shows when it went without running. By itself that cannot tell lookout blocking
-- the loop from the machine stopping the whole process, which a shared CI runner does for hundreds of ms. So a
-- second thread, the witness, naps beside the loop: code that blocks the loop leaves the witness running, a
-- stopped machine stops both. Only the time the witness was stopped too is taken off a gap, so a block still counts
-- in full, also one that a stall falls into.
--
-- A nap is no measure of a stall until it is far too long: macOS stretches a background thread's 5 ms nap to 45 ms
-- on a busy runner (measured 2026-12-28). Hence STALL_MS, well above that.

local M = {}

---The timer's period: the gap a running editor never exceeds by much.
M.TICK_MS = 10

---The shortest pause of the witness that counts as the machine's stall.
M.STALL_MS = 100

local NAP_MS = 5
local WITNESS_LIFE_MS = 60000 -- a case that fails before stop() leaves its witness behind; it ends by itself

---@class loop_monitor.Span
---@field from number  vim.uv.hrtime() nanoseconds
---@field to number

---Pure: the longest of `gaps` once the time each shares with `stalls` is taken off it, in ns.
---@param gaps loop_monitor.Span[]    the loop's waits between ticks
---@param stalls loop_monitor.Span[]  the witness's, none overlapping another
---@return number
function M.longest_block(gaps, stalls)
  local longest = 0
  for _, gap in ipairs(gaps) do
    local blocked = gap.to - gap.from
    for _, stall in ipairs(stalls) do
      blocked = blocked - math.max(0, math.min(gap.to, stall.to) - math.max(gap.from, stall.from))
    end
    longest = math.max(longest, blocked)
  end
  return longest
end

---The witness thread's body: naps until a byte comes through `quit_fd`, and writes each stall to `stalls_fd` as
---"<from> <to>\n". It runs in a Lua state of its own, so it takes everything it needs as an argument. Both pipes are
---non-blocking: a stall it cannot write is not taken off anything.
local function witness(from, nap_ms, stall_ns, life_ns, stalls_fd, quit_fd)
  local uv = vim.uv
  local last = from
  repeat
    uv.sleep(nap_ms)
    local now = uv.hrtime()
    if now - last >= stall_ns then
      uv.fs_write(stalls_fd, ("%.0f %.0f\n"):format(last, now))
    end
    last = now
  until uv.fs_read(quit_fd, 1) or now - from > life_ns
end

---@param text string  what the witness wrote
---@return loop_monitor.Span[]
local function parse_stalls(text)
  local stalls = {}
  for from, to in text:gmatch("(%d+) (%d+)\n") do
    stalls[#stalls + 1] = { from = tonumber(from), to = tonumber(to) }
  end
  return stalls
end

---Starts the timer and its witness. `stop()` ends both and answers the longest the loop was blocked, in ms, from the
---start up to the stop, and how often the timer fired.
---@return { stop: fun(): number, integer }
function M.start()
  local uv = vim.uv
  local started = uv.hrtime()
  local nonblock = { nonblock = true }
  local stalls_pipe, quit_pipe = assert(uv.pipe(nonblock, nonblock)), assert(uv.pipe(nonblock, nonblock))
  local thread = assert(uv.new_thread(witness, started, NAP_MS, M.STALL_MS * 1e6, WITNESS_LIFE_MS * 1e6, stalls_pipe.write, quit_pipe.read))

  local gaps, last, ticks = {}, started, 0 ---@type loop_monitor.Span[], number, integer
  local function passed()
    local now = uv.hrtime()
    gaps[#gaps + 1] = { from = last, to = now }
    last = now
  end
  local timer = assert(uv.new_timer())
  timer:start(M.TICK_MS, M.TICK_MS, function()
    ticks = ticks + 1
    passed()
  end)

  return {
    stop = function()
      passed()
      timer:stop()
      timer:close()
      assert(uv.fs_write(quit_pipe.write, "q"))
      thread:join()
      local stalls = parse_stalls(uv.fs_read(stalls_pipe.read, 65536) or "")
      for _, fd in ipairs({ stalls_pipe.read, stalls_pipe.write, quit_pipe.read, quit_pipe.write }) do
        uv.fs_close(fd)
      end
      return M.longest_block(gaps, stalls) / 1e6, ticks
    end,
  }
end

return M
