-- shell/wait: a bounded wait on the event loop, for the few callers that must answer synchronously (a send
-- through relay, :checkhealth). wait(ms, done) runs the loop until done() is true and says how the wait ended, so a
-- wait the user broke off with Ctrl-C is never told as one that ran out of time.

---How a wait ended: `done` answered true, `ms` passed first, or the user pressed Ctrl-C.
---@alias lookout.WaitEnd "done" | "timed_out" | "interrupted"

local STEP_MS = 10

---What vim.wait answers beside false when Ctrl-C ended it (-1: the time passed).
local INTERRUPTED = -2

---@param ms integer
---@param done fun(): boolean
---@return lookout.WaitEnd
return function(ms, done)
  local reached, why = vim.wait(ms, done, STEP_MS)
  if reached then
    return "done"
  end
  return why == INTERRUPTED and "interrupted" or "timed_out"
end
