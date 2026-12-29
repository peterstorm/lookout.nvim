-- async (AD-2, AD-5): sequential flows over callback ports, and the generation tokens that end stale work.
--
-- A port takes a callback and answers it exactly once with a lookout.Result. A flow is a coroutine;
-- `await` suspends it until the port answers, or returns at once when the port answered synchronously;
-- `all` starts several ports together. A second answer is a bug in that port: it raises in the port and
-- never resumes the flow. A port must be a function: `await` and `all` raise at the call for anything else,
-- a callable table included. So must a `dispose`. `view` and `effect` hold their log to the same rule, and `effect`
-- its callback, so a LogPort, which is a callable table, goes in as a function (shell/ports.line_log).
--
-- What `all` cannot see is a nil at the end of its list: to Lua `{ port, nil }` is `{ port }`, so the flow
-- would go on with an answer too few. A list is therefore built from functions written in it, or from a port
-- checked where it is taken (orchestrator/session's facts reader).
--
-- A flow starts as one of two kinds:
--   view    work for a tab or buffer, bound to its lookout.Token. The runtime calls the token as each
--           awaited answer arrives; once one arrives stale the flow is never resumed. It ends there without a
--           word, after the await's `dispose` and the `on_stale` cleanups ran. A defect in it is
--           logged and surfaces, unless its starter takes it (`caught`).
--   effect  work that must finish: it runs to its end whatever any tab does. It answers its caller once, with
--           the Result it returns, or with local_failed on a defect, so no way out of it leaves the caller
--           waiting. Only a port that never answers does.
--
-- `Generations` makes the tokens: one current generation per key (a bufnr, a tab).
--
-- `report` logs a defect and shows it on the next tick; `reporting` calls a function so, for a list of callbacks
-- where one that raises must not keep the others from running. `surface` and `surfacing` are the same without a log:
-- for what runs outside every Session, and for an error that is the user's own.
--
-- `lane` keeps work that must not overlap apart: one turn at a time, in the order asked for.

local result = require("lookout.core.result")

local M = {}

---A started flow. Only a view flow has a token, so only a view flow ends stale.
---@class lookout.async.Flow
---@field co thread
---@field on_error fun(msg: string)
---@field token lookout.Token?
---@field cleanups { fn: fun() }[]  what `on_stale` registered, oldest first

---Each flow by its coroutine. Weak values: an entry lives while something can still resume the flow (the
---flow itself while it runs, or the callback of the port it awaits).
---@type table<thread, lookout.async.Flow>
local flows = setmetatable({}, { __mode = "v" })

---What a flow yields, first: private to this module, so a yield by the flow's own code is told apart.
local WAITING = {} -- a port it awaits has yet to answer
local ENDED_STALE = {} -- it ended at a synchronous answer; its cleanup follows

---Raises, in the caller of the function `name`, unless `value` is of the type `expected`.
---@param name string
---@param value unknown
---@param expected "function" | "string" | "table"
---@param role string
local function expect(name, value, expected, role)
  if type(value) ~= expected then
    error(("async.%s expects a %s as its %s, got %s"):format(name, expected, role, type(value)), 3)
  end
end

---expect, for an argument that may be left out.
---@param name string
---@param value unknown
---@param role string
local function expect_optional(name, value, role)
  if value ~= nil and type(value) ~= "function" then
    error(("async.%s expects a function as its %s, got %s"):format(name, role, type(value)), 3)
  end
end

---The callback, guarded so that a second answer raises in the answering port.
---@generic T
---@param cb fun(r: T)
---@return fun(r: T)
---@return fun(): boolean answered  whether the first answer came
local function once(cb)
  local answered = false
  return function(r)
    if answered then
      error("async: a port answered twice", 2)
    end
    answered = true
    cb(r)
  end, function()
    return answered
  end
end

---Calls `fn` with the arguments after it, handing a raise in it to `on_error` with its traceback.
---@param on_error fun(msg: string)
---@param fn fun(...: any)
local function guarded(on_error, fn, ...)
  local good, msg = xpcall(fn, function(raised)
    return debug.traceback(tostring(raised), 2)
  end, ...)
  if not good then
    on_error(msg)
  end
end

---Runs the flow until it awaits, ends or raises. The cleanup of a flow that ended stale at a synchronous
---answer runs here, because the flow's own code is over. A yield by the flow's own code is a defect: nothing
---would ever resume it.
---@param flow lookout.async.Flow
local function step(flow)
  local good, out, cleanup = coroutine.resume(flow.co)
  if not good then
    flow.on_error(debug.traceback(flow.co, tostring(out)))
  elseif coroutine.status(flow.co) == "dead" or out == WAITING then
    return
  elseif out == ENDED_STALE then
    cleanup()
  else
    flow.on_error(debug.traceback(flow.co, "async: a flow yielded by itself; it may wait only in await and all"))
  end
end

---@param fn fun()
---@param on_error fun(msg: string)
---@param token lookout.Token?
local function start_flow(fn, on_error, token)
  local flow = { co = coroutine.create(fn), on_error = on_error, token = token, cleanups = {} } ---@type lookout.async.Flow
  flows[flow.co] = flow
  step(flow)
end

---@return lookout.async.Flow?
local function running()
  local co = coroutine.running()
  return co and flows[co]
end

---What becomes of a view flow's defect: it is logged, `on_defect` runs, and it surfaces.
---@class lookout.async.Logged
---@field log fun(line: string)      is given each defect with its traceback
---@field on_defect fun()?           lets go of what the flow held; it does not run when the flow ends stale

---Or its starter takes it, with its traceback, and sees to it itself.
---@class lookout.async.Caught
---@field caught fun(msg: string)

---The handler `opts` asks for. One of the two is required, so that no flow can leave its defects unlogged unsaid.
---@param opts lookout.async.Logged | lookout.async.Caught
---@return fun(msg: string)
local function view_handler(opts)
  if opts.caught ~= nil then
    return opts.caught
  end
  return function(msg)
    guarded(M.surface, opts.log, msg)
    if opts.on_defect then
      M.reporting(opts.log, opts.on_defect)
    end
    M.surface(msg)
  end
end

---Starts a flow for a tab or buffer: it goes on only while `token` answers true, and never starts when it
---already answers false. No code in the flow checks the token.
---@param token lookout.Token
---@param fn fun()
---@param opts lookout.async.Logged | lookout.async.Caught
function M.view(token, fn, opts)
  expect("view", token, "function", "token")
  expect("view", fn, "function", "flow")
  expect("view", opts, "table", "options")
  if opts.caught ~= nil then
    expect("view", opts.caught, "function", "taker of its defects")
  else
    expect("view", opts.log, "function", "log")
    expect_optional("view", opts.on_defect, "on_defect")
  end
  if token() then
    start_flow(fn, view_handler(opts), token)
  end
end

---The end of a view flow at an await: its `dispose`, then the flow's cleanups, latest first. A raise in one
---goes to the flow's handler and the others still run.
---@param flow lookout.async.Flow
---@param dispose fun()
local function end_stale(flow, dispose)
  guarded(flow.on_error, dispose)
  while #flow.cleanups > 0 do
    guarded(flow.on_error, table.remove(flow.cleanups).fn) -- removed first: a cleanup may unregister another
  end
end

---Inside `flow`: starts every port and waits for all their answers. The token is called once per answer: as
---it arrives, or for a synchronous one once its port's call returned, so what that call did counts. A flow
---with a stale answer ends when the last one is in, so that `dispose` can release every one of them.
---@generic T
---@param flow lookout.async.Flow
---@param starts (fun(cb: fun(r: T)))[]
---@param dispose fun(answers: T[])?
---@return T[]
local function gather(flow, starts, dispose)
  local answers, left = {}, #starts
  local stale, waiting = false, false

  local function finish()
    end_stale(flow, function()
      if dispose then
        dispose(answers)
      end
    end)
  end

  local function arrived()
    left = left - 1
    if flow.token and not flow.token() then
      stale = true
    end
  end

  for i, start in ipairs(starts) do
    local starting = true
    local cb, answered = once(function(r)
      answers[i] = r
      if starting then
        return
      end
      arrived()
      if left > 0 or not waiting then
        return
      elseif stale then
        finish()
      else
        step(flow)
      end
    end)
    start(cb)
    starting = false
    if answered() then
      arrived()
    end
  end

  if left > 0 then
    waiting = true
    coroutine.yield(WAITING)
  elseif stale then
    coroutine.yield(ENDED_STALE, finish) -- never resumed
  end
  return answers
end

---The running flow; raises, in the caller of `await` or `all`, outside one.
---@return lookout.async.Flow
local function awaiting_flow()
  return running() or error("async: await and all run only inside a flow (async.view or async.effect)", 3)
end

---@generic T
---@param start fun(cb: fun(r: lookout.Result<T>))      the port call; it answers `cb` exactly once
---@param dispose fun(answer: lookout.Result<T>)?       given the answer when the flow ends stale at this await
---@return lookout.Result<T>
function M.await(start, dispose)
  local flow = awaiting_flow()
  expect("await", start, "function", "port")
  expect_optional("await", dispose, "dispose")
  return gather(flow, { start }, dispose and function(answers)
    dispose(answers[1])
  end)[1]
end

---Starts every port at once and waits for all their answers. Every port is checked before the first starts,
---but for a nil at the end of the list, which Lua drops (see the header).
---@generic T
---@param starts (fun(cb: fun(r: lookout.Result<T>)))[]
---@param dispose fun(answers: lookout.Result<T>[])?    given every answer when the flow ends stale at this await
---@return lookout.Result<T>[]  in the order of `starts`
function M.all(starts, dispose)
  local flow = awaiting_flow()
  expect("all", starts, "table", "list of ports")
  for i = 1, vim.tbl_count(starts) do -- counts every entry, so a nil hole, where `#` may stop, is reached
    expect("all", starts[i], "function", "port " .. i)
  end
  expect_optional("all", dispose, "dispose")
  return gather(flow, starts, dispose)
end

---Inside a view flow: registers `fn` to run if the flow ends stale at a later await. It does not run when
---the flow reaches its end or raises.
---@param fn fun()
---@return fun() unregister  call it when what `fn` releases gets another owner; calling it again changes nothing
function M.on_stale(fn)
  local flow = running()
  if not (flow and flow.token) then
    error("async.on_stale runs only inside async.view", 2)
  end
  expect("on_stale", fn, "function", "cleanup")
  local entry = { fn = fn }
  local cleanups = flow.cleanups
  cleanups[#cleanups + 1] = entry
  return function()
    for i, registered in ipairs(cleanups) do
      if registered == entry then
        table.remove(cleanups, i)
        return
      end
    end
  end
end

---Re-raises a defect on the next tick (ADR-0002), so it surfaces without unwinding through the port that resumed
---the flow. It is not logged: `report` does both.
---@param msg string
function M.surface(msg)
  vim.schedule(function()
    error(msg, 0)
  end)
end

---Calls `fn` with the arguments after it; a raise in it surfaces, so what follows the call still runs: the
---other callbacks of a list one of them raised in.
---@param fn fun(...: any)
function M.surfacing(fn, ...)
  guarded(M.surface, fn, ...)
end

---Logs a defect and surfaces it. A log that raises keeps neither from being shown.
---@param log fun(line: string)
---@param msg string  with its traceback
function M.report(log, msg)
  guarded(M.surface, log, msg)
  M.surface(msg)
end

---surfacing, with the raise logged too.
---@param log fun(line: string)
---@param fn fun(...: any)
function M.reporting(log, fn, ...)
  guarded(function(msg)
    M.report(log, msg)
  end, fn, ...)
end

---@param r unknown
---@return boolean
local function is_result(r)
  return type(r) == "table" and type(r.ok) == "boolean"
end

---@class lookout.async.EffectOpts<T>
---@field log fun(line: string)                           is given each defect with its traceback
---@field defect (fun(e: lookout.err.LocalFailed): lookout.Result<T>)?  what a defect answers, when not local_failed{op} as it is

---Starts a flow that runs to its end whatever happens to the tab or buffer that started it, and answers `cb` once
---with the Result `fn` returns. A raise in `fn`, or a return that is no Result, is a defect: it is logged, answered as
---local_failed{op} and surfaced. A raise in `cb` is logged and surfaced too, and answers nothing more. The log is
---required, so that no flow can leave it out: one with none to write to says so by giving a function that drops the line.
---@generic T
---@param op string
---@param fn fun(): lookout.Result<T>
---@param cb fun(r: lookout.Result<T>)
---@param opts lookout.async.EffectOpts<T>
function M.effect(op, fn, cb, opts)
  local log, defect = (opts or {}).log, (opts or {}).defect
  expect("effect", op, "string", "op")
  expect("effect", fn, "function", "flow")
  expect("effect", cb, "function", "callback")
  expect("effect", log, "function", "log")
  expect_optional("effect", defect, "defect")
  local answered = false
  start_flow(function()
    local r = fn()
    if not is_result(r) then
      -- Its type alone: the message goes to the log, which holds no body or source line.
      error(("async.effect: the flow of %s returned a value of type %s, not a Result"):format(op, type(r)), 0)
    end
    answered = true
    cb(r)
  end, function(msg)
    -- Guarded: neither a log nor a caller that raises may hide `msg`, nor a log leave the caller unanswered.
    guarded(M.surface, log, msg)
    if not answered then
      answered = true
      M.reporting(log, function()
        local e = { kind = "local_failed", op = op, detail = vim.split(msg, "\n", { plain = true })[1] }
        cb(defect and defect(e) or result.err(e))
      end)
    end
    M.surface(msg)
  end)
end

---Turns taken one at a time, first come first served. A lane is called with what to do once its turn comes: at
---once when no turn is running, else when the turns asked for before it are over. `start` gets `done`, which it
---calls once when its work is over; the next turn starts inside that call. `start` hands its work to an effect flow,
---whose callback calls `done`: a turn that never ends holds the lane for good.
---@return lookout.Lane
function M.lane()
  local running, waiting = false, {} ---@type boolean, (fun(done: fun()))[]
  local function next_turn()
    local start = table.remove(waiting, 1)
    running = start ~= nil
    if start then
      start((once(next_turn)))
    end
  end
  return function(start)
    expect("lane", start, "function", "turn")
    waiting[#waiting + 1] = start
    if not running then
      next_turn()
    end
  end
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
