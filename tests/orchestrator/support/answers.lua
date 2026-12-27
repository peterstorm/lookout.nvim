-- Callbacks that record what an orchestrator answers, for the orchestrator specs.
--
--   local answers = require("orchestrator.support.answers")
--   local got, cb = answers.collect()            -- every answer cb is given, in order
--   eq(ok(nil), answers.answer(function(cb) checkouts:release(142, cb) end, "release, pinned"))
--   eq(ok(nil), answers.call(checkouts, "release", 142))   -- the same, labelled by the method's name
--
-- One contract replaces the per-spec copies (round-2 review, s21 code-simplifier-2/3):
--   collect()             history_spec's collector() and object_store_spec's answers().
--   answer(start, what)   checkouts_spec's and reviewed_spec's answer(start, what), unchanged.
--   call(obj, op, ...)    answer(function(cb) obj:op(..., cb) end, op): the method call those specs
--                         wrote out at every site.
-- `await` and `eq` are the runner's globals.

local M = {}

---A callback that collects every answer it is given, and the list it collects into.
---@return any[] got
---@return fun(r: any) cb
function M.collect()
  local got = {}
  return got, function(r)
    got[#got + 1] = r
  end
end

---Calls `start(cb)`, runs the loop until cb is answered, and checks it was answered once.
---@param start fun(cb: fun(r: any))
---@param what string   names the call in a failure
---@return any
function M.answer(start, what)
  local got, cb = M.collect()
  start(cb)
  await(function()
    return #got > 0
  end, nil, what)
  eq(1, #got, what .. ": answers")
  return got[1]
end

---`obj:op(...)` with a callback appended, answered once (see answer); the call is named `op`.
---@param obj table
---@param op string
---@return any
function M.call(obj, op, ...)
  local args, n = { ... }, select("#", ...)
  return M.answer(function(cb)
    args[n + 1] = cb
    obj[op](obj, unpack(args, 1, n + 1))
  end, op)
end

return M
