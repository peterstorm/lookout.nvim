-- What lookout's own code has in flight, for support.world, whose restart() ends it.
--
-- A restart ends what lookout's code left in flight, as quitting Neovim does: its timers stop, and the
-- callbacks it scheduled and those of its child processes (on_exit, stdout, stderr) never run. The
-- processes themselves run on to their end, as vim.system's children outlive a Neovim that quits (and as
-- the stand-in gh must, to consume its scripted answer). Each stand-in acts only while a lua/lookout/ file
-- is on the call stack, so the harness's own work (support.system's runs, peers, a spec's timers) is
-- never touched: vim.system, vim.uv.spawn, vim.schedule, vim.schedule_wrap and vim.defer_fn wrap the
-- callbacks lookout hands them with while_alive (wrapped where lookout hands them over, since Neovim's
-- own timer callbacks for vim.defer_fn and vim.schedule_wrap later call vim.schedule with no lookout file
-- on the stack), and vim.uv.new_timer registers the timer in the lifetime for restart() to close.
--
-- The file calls lookout makes off the main loop (a vim.uv.fs_ function given a callback, a vim.uv.new_work) are only
-- counted, for settle and settle_processes to wait for: a save's flush takes as long as the disk does. A restart leaves
-- them alone, so that a save under way still lets go of its lock. Their answers run in the lifetime that made the call,
-- so what one starts after a restart (the save's own answer, scheduled) is dropped with that lifetime's other callbacks.
--
-- The stack is asked because lookout reaches these functions as Neovim's globals, looked up at each call: it has no
-- port the harness could hand it a double through, and the harness calls the same globals.

local WAIT_MS = require("support.budget").WAIT_MS
local ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))

local M = {}

local LOOKOUT_SOURCE = "@" .. ROOT .. "/lua/lookout/"

---What one lookout lifetime (from load to restart) left in flight.
---@class lookout.test.Lifetime
---@field alive boolean               false once a restart ended it: its callbacks do nothing
---@field timers uv.uv_timer_t[]
---@field file_calls integer          its file calls off the main loop that have yet to answer

---@return lookout.test.Lifetime
local function new_lifetime()
  return { alive = true, timers = {}, file_calls = 0 }
end

local lifetime = new_lifetime()

---Whether a lookout module is on the call stack of the stand-in that asks.
---@return boolean
local function started_by_lookout()
  local level = 3 -- 1: this function, 2: the stand-in, 3: its caller
  local info = debug.getinfo(level, "S")
  while info do
    if vim.startswith(info.source, LOOKOUT_SOURCE) then
      return true
    end
    level = level + 1
    info = debug.getinfo(level, "S")
  end
  return false
end

---`f` as a callback that does nothing once `owner` has ended; anything but a function stays as it is.
---@generic T
---@param owner lookout.test.Lifetime
---@param f T
---@return T
local function while_alive(owner, f)
  if type(f) ~= "function" then
    return f
  end
  return function(...)
    if owner.alive then
      return f(...)
    end
  end
end

---Ends the current lifetime: closes its timers and turns every callback it left (on_exit, stdout, stderr,
---scheduled, schedule_wrap'd, deferred) into a no-op. What lookout starts next belongs to a new one.
function M.finish()
  local ended = lifetime
  lifetime = new_lifetime()
  ended.alive = false
  for _, timer in ipairs(ended.timers) do
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end
end

local originals = {
  system = vim.system,
  spawn = vim.uv.spawn,
  new_timer = vim.uv.new_timer,
  new_work = vim.uv.new_work,
  schedule = vim.schedule,
  schedule_wrap = vim.schedule_wrap,
  defer_fn = vim.defer_fn,
}

---vim.uv's file functions by name. One given a callback answers through it once, from a worker thread; the watchers
---(fs_event_*, fs_poll_*) are no such calls.
local file_functions = {} ---@type table<string, function>
for name, fn in pairs(vim.uv) do
  if vim.startswith(name, "fs_") and not name:find("^fs_event") and not name:find("^fs_poll") then
    file_functions[name] = fn
  end
end

local spawns = {} ---@type { path: string, args: string[], exited: boolean }[]
local file_calls_made = 0 -- since the last reset, answered or not

---Counts a file call of the current lifetime as under way; the function returned ends that, and runs its answer in
---that lifetime.
---@return fun(answer: function, ...: any)
local function file_call()
  local owner = lifetime
  owner.file_calls = owner.file_calls + 1
  file_calls_made = file_calls_made + 1
  return function(answer, ...)
    owner.file_calls = owner.file_calls - 1
    local current = lifetime
    lifetime = owner
    local ok, e = pcall(answer, ...)
    lifetime = current
    if not ok then
      error(e, 0)
    end
  end
end

local stand_ins = {
  system = function(cmd, opts, on_exit)
    if not started_by_lookout() then
      return originals.system(cmd, opts, on_exit)
    end
    if type(opts) == "function" then -- the vim.system(cmd, on_exit) form
      opts, on_exit = nil, opts
    end
    local owner = lifetime
    local own_opts = vim.tbl_extend("force", {}, opts or {})
    own_opts.stdout = while_alive(owner, own_opts.stdout)
    own_opts.stderr = while_alive(owner, own_opts.stderr)
    return originals.system(cmd, own_opts, while_alive(owner, on_exit))
  end,
  -- lookout/shell/process spawns here: its exit callback, which answers the run once the output is read,
  -- belongs to the lifetime that started it. Only a spawn lookout's own code makes: vim.system spawns
  -- through here too, and its internal exit callback must run for its wait() to return (the vim.system
  -- stand-in already wraps the callbacks lookout hands it).
  spawn = function(path, options, on_exit)
    local caller = debug.getinfo(2, "S")
    if caller and vim.startswith(caller.source, LOOKOUT_SOURCE) then
      local record = { path = path, args = vim.deepcopy(options and options.args or {}), exited = false }
      spawns[#spawns + 1] = record
      local answer = while_alive(lifetime, on_exit)
      on_exit = function(...)
        record.exited = true -- whether or not the lifetime that started it still answers
        if answer then
          return answer(...)
        end
      end
    end
    return originals.spawn(path, options, on_exit)
  end,
  new_timer = function()
    local timer, err, name = originals.new_timer()
    if timer and started_by_lookout() then
      lifetime.timers[#lifetime.timers + 1] = timer
    end
    return timer, err, name
  end,
  new_work = function(work, after)
    if not started_by_lookout() then
      return originals.new_work(work, after)
    end
    local answered ---@type fun(answer: function, ...: any)
    local handle = originals.new_work(work, function(...)
      answered(after, ...)
    end)
    return {
      queue = function(_, ...)
        answered = file_call()
        return handle:queue(...)
      end,
    }
  end,
  schedule = function(fn)
    if started_by_lookout() then
      fn = while_alive(lifetime, fn)
    end
    return originals.schedule(fn)
  end,
  schedule_wrap = function(fn)
    if started_by_lookout() then
      fn = while_alive(lifetime, fn)
    end
    return originals.schedule_wrap(fn)
  end,
  defer_fn = function(fn, timeout)
    if started_by_lookout() then
      fn = while_alive(lifetime, fn)
    end
    return originals.defer_fn(fn, timeout)
  end,
}

---The stand-in for the file function `real`.
---@param real function
---@return function
local function counted(real)
  return function(...)
    local n = select("#", ...)
    local cb = n > 0 and select(n, ...)
    if type(cb) ~= "function" or not started_by_lookout() then
      return real(...)
    end
    local args, answered = { ... }, nil ---@type any[], fun(answer: function, ...: any)?
    args[n] = function(...)
      answered(cb, ...)
    end
    local request, err, name = real(unpack(args, 1, n)) -- raises, or answers no request, when it could not start
    if request then
      answered = file_call()
    end
    return request, err, name
  end
end

local file_stand_ins = vim.tbl_map(counted, file_functions) ---@type table<string, function>

---Puts the stand-ins in, no process or file call recorded.
function M.install()
  spawns, file_calls_made = {}, 0
  for name, stand_in in pairs(file_stand_ins) do
    vim.uv[name] = stand_in
  end
  vim.uv.new_work = stand_ins.new_work
  vim.system = stand_ins.system
  vim.uv.spawn = stand_ins.spawn
  vim.uv.new_timer = stand_ins.new_timer
  vim.schedule = stand_ins.schedule
  vim.schedule_wrap = stand_ins.schedule_wrap
  vim.defer_fn = stand_ins.defer_fn
end

---Puts the real functions back.
function M.restore()
  for name, real in pairs(file_functions) do
    vim.uv[name] = real
  end
  vim.uv.new_work = originals.new_work
  vim.system = originals.system
  vim.uv.spawn = originals.spawn
  vim.uv.new_timer = originals.new_timer
  vim.schedule = originals.schedule
  vim.schedule_wrap = originals.schedule_wrap
  vim.defer_fn = originals.defer_fn
end

---The processes lookout's own code spawned since the last reset, in order, each named by its
---arguments: `sub` keeps those whose arguments hold it (a git subcommand such as "blame"). A spawn is
---recorded when it starts, so this shows a call that is still running, which git_calls (written when
---a call ends) cannot.
---@param sub string?
---@return { path: string, args: string[], exited: boolean }[]
function M.spawned(sub)
  return vim.tbl_filter(function(s)
    return sub == nil or vim.tbl_contains(s.args, sub)
  end, spawns)
end

---Waits until lookout has run no process and no file call off the main loop for `quiet_ms` (every one has ended, and
---none started since): its work in flight has landed, as far as those show it. Raises after `ms` (default WAIT_MS),
---naming the processes still running and counting the file calls.
---@param quiet_ms integer?   default 100
---@param ms integer?
---@param held (fun(args: string[]): boolean)?   the argv of a process the test holds, which is not waited for
function M.settle_processes(quiet_ms, ms, held)
  quiet_ms = quiet_ms or 100
  local function running()
    return vim.tbl_filter(function(s)
      return not s.exited and not (held and held(s.args))
    end, spawns)
  end
  local quiet_since, seen = nil, #spawns + file_calls_made
  local done = vim.wait(ms or WAIT_MS, function()
    local now, started = vim.uv.hrtime() / 1e6, #spawns + file_calls_made
    if #running() > 0 or lifetime.file_calls > 0 or started ~= seen then
      quiet_since, seen = nil, started
    elseif quiet_since == nil then
      quiet_since = now
    end
    return quiet_since ~= nil and now - quiet_since >= quiet_ms
  end, 10)
  if not done then
    error(("lookout's processes did not settle; still running: %s and %d file call(s)"):format(vim.inspect(running()), lifetime.file_calls), 2)
  end
end

---Whether a one-shot timer of lookout's is armed: a debounce, a retry, a deferred call, a run's timeout. Read
---from the timers its lifetime registered: vim.uv.walk reaches Neovim's own handles too, and crashes on them
---in Neovim 0.10.
---@return boolean
function M.timer_armed()
  return vim.iter(lifetime.timers):any(function(timer)
    return not timer:is_closing() and timer:is_active() and timer:get_repeat() == 0
  end)
end

---Waits until lookout has nothing left to do: no one-shot timer is armed, no process or file call of it runs, and
---`quiet_ms` of the event loop brought none of them. What takes time, on a loaded host more of it, is a process, a
---file call or a timer, and each is waited for until it ended; the quiet window has to outlast only the work the event loop
---already holds, a few turns of it, so it does not grow with the wait budget. Raises when either outlasts `ms`.
---@param ms integer?         default WAIT_MS
---@param quiet_ms integer?   default 100
function M.settle(ms, quiet_ms)
  repeat
    local quiet = vim.wait(ms or WAIT_MS, function()
      return not M.timer_armed()
    end, 10)
    if not quiet then
      error("lookout's timers did not settle: one is still armed", 2)
    end
    M.settle_processes(quiet_ms, ms)
  until not M.timer_armed()
end

return M
