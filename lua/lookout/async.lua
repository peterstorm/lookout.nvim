-- async (AD-2): sequential flows over callback ports, and the generation tokens that discard stale work.
--
-- A port takes a callback and answers it exactly once with a lookout.Result. `run` starts a flow as a
-- coroutine; `await` suspends it until the port answers, or returns at once when the port answered
-- synchronously; `all` starts several ports together. A second answer is a bug in that port: it raises
-- in the port and never resumes the flow.
--
-- After every await an orchestrator calls its lookout.Token and drops the work when it answers false
-- (NFR-006). `Generations` makes those tokens: one current generation per key (a bufnr, a tab).

local M = {}

---How to resume each flow `run` started, by its coroutine. Weak values: an entry lives while something
---can still resume the flow (the flow itself while it runs, or the callback of the port it awaits).
---@type table<thread, fun(...)>
local flows = setmetatable({}, { __mode = "v" })

---The callback, guarded so that a second answer raises in the answering port.
---@param cb fun(r: any)
---@return fun(r: any)
local function once(cb)
  local answered = false
  return function(r)
    if answered then
      error("async: a port answered twice", 2)
    end
    answered = true
    cb(r)
  end
end

---@param fn fun()
---@param on_error fun(msg: string)?  receives the error with the flow's traceback; without it the error is raised
function M.run(fn, on_error)
  if type(fn) ~= "function" then
    error("async.run expects a function, got " .. type(fn), 2)
  end
  local co = coroutine.create(fn)
  local function step(...)
    local ok, err = coroutine.resume(co, ...)
    if ok then
      return
    end
    local msg = debug.traceback(co, tostring(err))
    if on_error then
      on_error(msg)
    else
      error(msg, 0)
    end
  end
  flows[co] = step
  step()
end

---@generic T
---@param start fun(cb: fun(r: lookout.Result<T>))  the port call; it answers `cb` exactly once
---@return lookout.Result<T>
function M.await(start)
  local co = coroutine.running()
  local step = co and flows[co]
  if not step then
    error("async: await and all run only inside async.run", 2)
  end
  local waiting, answered, answer = false, false, nil
  start(once(function(r)
    if waiting then
      step(r)
    else
      answered, answer = true, r
    end
  end))
  if answered then
    return answer
  end
  waiting = true
  return coroutine.yield()
end

---Starts every port at once and waits for all their answers.
---@param starts (fun(cb: fun(r: lookout.Result<any>)))[]
---@return lookout.Result<any>[]  in the order of `starts`
function M.all(starts)
  return M.await(function(cb)
    local results, left = {}, #starts
    if left == 0 then
      return cb(results)
    end
    for i, start in ipairs(starts) do
      start(once(function(r)
        results[i] = r
        left = left - 1
        if left == 0 then
          cb(results)
        end
      end))
    end
  end)
end

---@class lookout.Generations
---@field bump fun(self: lookout.Generations, key: any): lookout.Token  a new current generation of `key`
---@field drop fun(self: lookout.Generations, key: any)                 `key` has no current generation

M.Generations = {}

---Bumping or dropping a key makes every earlier token of it answer false, for good.
---@return lookout.Generations
function M.Generations.new()
  local current = {} ---@type table<any, table>  key -> its current generation, a table unique to one bump
  local gens = {}

  function gens:bump(key)
    if key == nil then
      error("Generations: key must not be nil", 2)
    end
    local generation = {}
    current[key] = generation
    return function()
      return current[key] == generation
    end
  end

  function gens:drop(key)
    if key == nil then
      error("Generations: key must not be nil", 2)
    end
    current[key] = nil
  end

  return gens
end

return M
