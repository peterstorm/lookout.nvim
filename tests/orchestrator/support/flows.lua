-- Runs a function that awaits, as a review tab's flow does, for the specs of the parts Review calls in its own flows.
--
--   local flows = require("orchestrator.support.flows")
--   eq(ok(span), flows.answer(function() return reads.span(target) end))

local M = {}

---What `fn` returns, run in a live view flow whose awaits are all answered at once.
---@generic T
---@param fn fun(): T
---@return T
function M.answer(fn)
  local got
  require("lookout.async").view(function()
    return true
  end, function()
    got = { fn() }
  end, {
    caught = function(raised)
      error(raised, 0)
    end,
  })
  assert(got, "the flow is still waiting")
  return got[1]
end

return M
