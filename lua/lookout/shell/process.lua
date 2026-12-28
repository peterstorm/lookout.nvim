-- The only runner of processes (AD-8): `git` and `gh`, by argv and never through a shell, each
-- resolved once to its absolute path, under a non-interactive environment, a timeout the caller arms
-- per kind (NFR-022) and a 64 MiB output cap. `run` returns at once (NFR-001) and answers its callback
-- exactly once, resumed through `vim.schedule` outside any fast event (AD-2). Every run is appended to
-- the ring log with the timeout it was armed with (AD-12), before its callback runs; an entry the log
-- refuses still answers the callback, then raises. A run concludes only once its process has exited and
-- both output pipes reached EOF, on every Neovim (`spawn`, over vim.uv.spawn: 0.10's vim.system drops
-- output still unread at the exit). A stopped run that does not get there within the grace is answered
-- anyway, and its pipes are closed: a process git left behind could hold them open for as long as it runs.
--
-- git's messages are asked for untranslated (LANGUAGE), since object_store reads one of them (a lost ref
-- lock) and lookout shows them inside its own English lines.
--
-- What a run answers:
--   * the process exited, or was stopped at its timeout → ok { stdout, stderr, code, timed_out }; a
--     non-zero exit is not an Error here (`is_ancestor`'s exit 1 answers false), and a timeout's kind
--     (fetch_failed, local_failed, submit_unknown) is the adapter's to name;
--   * it could not run or its output cannot be trusted → err: gh_missing (gh not on PATH), else
--     local_failed{op} (git not on PATH, a failed start, output past the cap, an unreadable pipe).
-- Beside the result, the callback is told whether the process ran: an err whose process ran (its output
-- past the cap, or unreadable) may still have done what it was asked, which matters to a mutation.
-- The log tells an exit outside the spec's `answers` as failed: a question git answers "no" to with exit 1
-- (a detached HEAD, no ancestor) ended ok there. A log entry carries `error_kind` exactly when the run
-- answered err: that is when process, not the adapter above it, knows the run's kind.

local log = require("lookout.core.log")
local result = require("lookout.core.result")
local text = require("lookout.core.text")

local M = {}

local OUTPUT_CAP = 64 * 1024 * 1024 -- stdout and stderr together
local KILL_GRACE_MS = 200 -- after SIGTERM, how long a stopped run gets before SIGKILL
local SUMMARY_CHARS = 160
local SIGKILL = 9

local ENV = {
  GIT_TERMINAL_PROMPT = "0",
  GIT_OPTIONAL_LOCKS = "0",
  GH_PROMPT_DISABLED = "1",
  GH_PAGER = "cat",
  NO_COLOR = "1",
  LANGUAGE = "C", -- gettext's own variable: it leaves the locale of the text itself (LC_ALL, LC_CTYPE) alone
}

---@alias lookout.Exe "git" | "gh"

---@class lookout.ProcessSpec
---@field exe lookout.Exe
---@field argv string[]       the arguments after the executable, passed verbatim
---@field cwd string
---@field stdin string?       written whole, then closed; without it the process reads an empty stdin
---@field timeout_ms integer  the kind's timeout (NFR-022)
---@field op string           the operation's name, for the log and the error
---@field answers integer[]?  the exits that are an answer, for the log: it tells a run ended by any other as failed (default { 0 })

---@class lookout.ProcessOutput
---@field stdout string
---@field stderr string
---@field code integer       the exit status; 128 + the signal for a process a signal ended
---@field timed_out boolean  stopped at timeout_ms

---Why a run was stopped before it ended by itself.
---@alias lookout.process.Stop
---| { kind: "timed_out" }
---| { kind: "capped" }
---| { kind: "unreadable", detail: string }

---How a run ended: the one value its answer is read from. A stop that leaves the output untrusted
---(capped, unreadable) is an ending of its own, and only an exit or a timeout carries a code.
---@alias lookout.process.Ending
---| { kind: "unresolved" }                  # the executable is not on PATH
---| { kind: "unstarted", detail: string }   # the spawn failed
---| { kind: "exited", code: integer }       # ended by itself
---| { kind: "timed_out", code: integer }    # stopped at its timeout, then ended with `code`
---| { kind: "capped" }                      # stopped: its output passed the cap
---| { kind: "unreadable", detail: string }  # stopped: a pipe could not be read

---@class lookout.process.Conclusion
---@field result lookout.Result<lookout.ProcessOutput>
---@field outcome lookout.LogOutcome
---@field error_kind lookout.ErrorKind?

---What `spawn` is given: vim.system's options as `run` uses them.
---@class lookout.process.SpawnOpts
---@field cwd string
---@field env table<string, string>                     over the editor's environment
---@field stdin string                                  written whole, then closed
---@field stdout fun(err: string?, data: string?)       every chunk, then nil at EOF (or an error)
---@field stderr fun(err: string?, data: string?)

---What `spawn` answers: the running process, to signal.
---@class lookout.process.Spawned
---@field kill fun(self: lookout.process.Spawned, signal: string)
---@field abandon fun(self: lookout.process.Spawned)   closes the pipes still open: nothing more is read, and on_exit no longer comes

---The editor's environment with `env` over it, as vim.system builds it (NVIM names this server).
---@param env table<string, string>
---@return string[]
local function environment(env)
  local base = vim.fn.environ() ---@type table<string, string>
  base.NVIM = vim.v.servername
  base.NVIM_LISTEN_ADDRESS = nil
  local out = {}
  for k, v in pairs(vim.tbl_extend("force", base, env)) do
    out[#out + 1] = ("%s=%s"):format(k, v)
  end
  return out
end

---vim.system's contract over vim.uv.spawn, with every byte the process wrote delivered: `on_exit` runs
---once the process has exited AND both output pipes reached EOF (or failed). Neovim 0.10's vim.system
---closes the pipes the moment the exit is reported, dropping output still unread in them (fixed in 0.11,
---neovim#30846), so on 0.10 a git answer could arrive truncated yet read as ok. Raises when the process
---cannot start, as vim.system does. Called from the main loop (it reads the environment through vim.fn).
---@param cmd string[]
---@param opts lookout.process.SpawnOpts
---@param on_exit fun(completed: { code: integer, signal: integer })
---@return lookout.process.Spawned
local function spawn(cmd, opts, on_exit)
  local stdin, stdout, stderr = assert(vim.uv.new_pipe(false)), assert(vim.uv.new_pipe(false)), assert(vim.uv.new_pipe(false))
  local exit ---@type { code: integer, signal: integer }?
  local open = 2 -- output pipes not yet at EOF

  local function close(h)
    if not h:is_closing() then
      h:close()
    end
  end

  local function settle()
    if exit and open == 0 then
      on_exit(exit)
    end
  end

  local handle, pid_or_err
  handle, pid_or_err = vim.uv.spawn(cmd[1], {
    args = vim.list_slice(cmd, 2),
    cwd = opts.cwd,
    env = environment(opts.env),
    stdio = { stdin, stdout, stderr },
    hide = true,
  }, function(code, signal)
    close(handle)
    exit = { code = code, signal = signal }
    settle()
  end)
  if not handle then
    close(stdin)
    close(stdout)
    close(stderr)
    error(tostring(pid_or_err), 0)
  end

  for pipe, deliver in pairs({ [stdout] = opts.stdout, [stderr] = opts.stderr }) do
    pipe:read_start(function(err, data)
      deliver(err, data)
      if err or data == nil then
        pipe:read_stop()
        close(pipe)
        open = open - 1
        settle()
      end
    end)
  end
  stdin:write(opts.stdin)
  stdin:shutdown(function()
    close(stdin)
  end)

  return {
    kill = function(_, sig)
      if not handle:is_closing() then
        handle:kill(sig)
      end
    end,
    abandon = function()
      close(stdin)
      close(stdout)
      close(stderr)
    end,
  }
end

-- Pure ------------------------------------------------------------------------------------------------

---@param spec lookout.ProcessSpec
---@param detail string
---@return lookout.Result<lookout.ProcessOutput>
local function local_failed(spec, detail)
  return result.err({ kind = "local_failed", op = spec.op, detail = detail })
end

---The ending of a run that ended with exit status `code`, given why it was stopped, if it was.
---@param stop lookout.process.Stop?
---@param code integer
---@return lookout.process.Ending
local function ended(stop, code)
  if stop == nil then
    return { kind = "exited", code = code }
  elseif stop.kind == "timed_out" then
    return { kind = "timed_out", code = code }
  end
  return stop
end

---The answer to a run, from how it ended and the output it kept.
---@param spec lookout.ProcessSpec
---@param ending lookout.process.Ending
---@param stdout string
---@param stderr string
---@return lookout.Result<lookout.ProcessOutput>
local function answer(spec, ending, stdout, stderr)
  if ending.kind == "unresolved" then
    if spec.exe == "gh" then
      return result.err({ kind = "gh_missing" })
    end
    return local_failed(spec, spec.exe .. " was not found on PATH")
  elseif ending.kind == "unstarted" then
    return local_failed(spec, ("%s could not start: %s"):format(spec.exe, ending.detail))
  elseif ending.kind == "capped" then
    return local_failed(spec, ("%s's output passed the 64 MiB cap, so it was stopped"):format(spec.exe))
  elseif ending.kind == "unreadable" then
    return local_failed(spec, ("reading %s's output failed: %s"):format(spec.exe, ending.detail))
  end
  return result.ok({ stdout = stdout, stderr = stderr, code = ending.code, timed_out = ending.kind == "timed_out" })
end

---Whether the process of a run with this ending ran, so it may have acted whatever its output says.
---@param ending lookout.process.Ending
---@return boolean
local function ran(ending)
  return ending.kind ~= "unresolved" and ending.kind ~= "unstarted"
end

---@param r lookout.Result<lookout.ProcessOutput>
---@param answers integer[]  the exits that are an answer
---@return lookout.process.Conclusion
local function conclude(r, answers)
  if not r.ok then
    return { result = r, outcome = "failed", error_kind = r.error.kind }
  end
  local out = r.value
  local outcome = out.timed_out and "timed_out" or (vim.tbl_contains(answers, out.code) and "ok" or "failed")
  return { result = r, outcome = outcome }
end

---`<exe> <argv...>` on one line, each argument cleaned, at most SUMMARY_CHARS characters.
---@param spec lookout.ProcessSpec
---@return string
local function summarize(spec)
  local parts = { spec.exe }
  for _, a in ipairs(spec.argv) do
    parts[#parts + 1] = text.single_line(text.sanitize(a))
  end
  local s = table.concat(parts, " ")
  if vim.fn.strchars(s) <= SUMMARY_CHARS then
    return s
  end
  return vim.fn.strcharpart(s, 0, SUMMARY_CHARS - 1) .. "…"
end

---@param v any
---@return boolean
local function is_name(v)
  return type(v) == "string" and v ~= ""
end

---@param argv any
---@return boolean
local function is_argv(argv)
  if not vim.islist(argv) then
    return false
  end
  for _, a in ipairs(argv) do
    if type(a) ~= "string" then
      return false
    end
  end
  return true
end

---@param v any
---@return boolean
local function is_exits(v)
  return vim.islist(v) and #v > 0 and vim.iter(v):all(function(code)
    return type(code) == "number"
  end)
end

---The first field of `spec` outside the contract, described; nil for a spec `run` accepts.
---@param spec lookout.ProcessSpec
---@return string?
local function malformed(spec)
  local t = spec.timeout_ms
  local fields = {
    { "exe", spec.exe == "git" or spec.exe == "gh" },
    { "argv", is_argv(spec.argv) },
    { "cwd", is_name(spec.cwd) },
    { "stdin", spec.stdin == nil or type(spec.stdin) == "string" },
    { "timeout_ms", type(t) == "number" and t > 0 and t == math.floor(t) },
    { "op", is_name(spec.op) },
    { "answers", spec.answers == nil or is_exits(spec.answers) },
  }
  for _, f in ipairs(fields) do
    if not f[2] then
      return ("%s is malformed: %s"):format(f[1], vim.inspect(spec[f[1]]))
    end
  end
  return nil
end

-- Shell -----------------------------------------------------------------------------------------------

---@param timer uv.uv_timer_t?
local function close_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

---@param obj lookout.process.Spawned?
---@param name "sigterm" | "sigkill"
local function signal(obj, name)
  if obj then
    pcall(obj.kill, obj, name) -- the process may have exited already
  end
end

---@alias lookout.process.Spawn fun(cmd: string[], opts: lookout.process.SpawnOpts, on_exit: fun(completed: { code: integer, signal: integer })): lookout.process.Spawned

---@class lookout.ProcessRunner
---@field run fun(spec: lookout.ProcessSpec, cb: fun(r: lookout.Result<lookout.ProcessOutput>, ran: boolean))
---@field entries fun(): lookout.LogEntry[]

---A runner with its own resolved executables and its own ring log. lookout runs everything on one, the module's
---own (M.run, M.entries); a test makes another, over `through`'s spawner, to have a pipe fail as no executable can.
---@param through (fun(spawn: lookout.process.Spawn): lookout.process.Spawn)?  given the real spawner, answers the one to use
---@return lookout.ProcessRunner
function M.new(through)
  local start = through and through(spawn) or spawn
  local resolved = {} ---@type table<lookout.Exe, string>  absolute paths, resolved on first use
  local current = log.empty()
  local runner = {}

  ---@param exe lookout.Exe
  ---@return string? path  nil when not on PATH (not remembered, so a later install is found)
  local function resolve(exe)
    if not resolved[exe] then
      local path = vim.fn.exepath(exe)
      resolved[exe] = path ~= "" and path or nil
    end
    return resolved[exe]
  end

  ---Runs `spec` and answers `cb` once, outside a fast event; returns at once. Call it from the main
  ---loop (it resolves the executable through `vim.fn`). A spec outside the contract is the caller's
  ---bug, never a run: it raises, blaming the caller.
  ---@param spec lookout.ProcessSpec
  ---@param cb fun(r: lookout.Result<lookout.ProcessOutput>, ran: boolean)  ran: the process started, so it may have acted even when `r` is an err
  function runner.run(spec, cb)
    local bad = malformed(spec)
    if bad then
      error("process.run: " .. bad, 2)
    end
    local at, t0 = os.time(), vim.uv.hrtime()
    local summary = summarize(spec)
    local obj ---@type lookout.process.Spawned?
    local stop ---@type lookout.process.Stop?
    local deadline, grace ---@type uv.uv_timer_t?, uv.uv_timer_t?
    local kept = { stdout = {}, stderr = {} }
    local bytes = 0
    local done = false

    ---@param ending lookout.process.Ending
    local function finish(ending)
      if done then
        return
      end
      done = true
      close_timer(deadline)
      close_timer(grace)
      local ms = math.floor((vim.uv.hrtime() - t0) / 1e6)
      local c = conclude(answer(spec, ending, table.concat(kept.stdout), table.concat(kept.stderr)), spec.answers or { 0 })
      -- Logged before the answer, so the callback sees its own run in the log. An entry log refuses is a
      -- bug here, but it must not cost the caller its answer: the answer goes out, then the refusal raises.
      vim.schedule(function()
        local logged, appended = pcall(log.append, current, {
          at = at,
          op = spec.op,
          argv_summary = summary,
          ms = ms,
          timeout_ms = spec.timeout_ms,
          outcome = c.outcome,
          error_kind = c.error_kind,
        })
        if logged then
          current = appended
        end
        cb(c.result, ran(ending))
        if not logged then
          error(appended, 0)
        end
      end)
    end

    ---SIGTERM now; SIGKILL, answer and let go of the pipes if the run is not seen to end within the grace. A
    ---stop that leaves the output untrusted (capped, unreadable) replaces a timeout's, even inside the grace:
    ---a run whose output was not kept whole never answers ok.
    ---@param why lookout.process.Stop
    local function halt(why)
      if done then
        return
      elseif stop then
        if stop.kind == "timed_out" then
          stop = why -- already signalled; only what the run answers changes
        end
        return
      end
      stop = why
      signal(obj, "sigterm")
      grace = vim.uv.new_timer()
      grace:start(KILL_GRACE_MS, 0, function()
        signal(obj, "sigkill")
        if obj then
          obj:abandon()
        end
        finish(ended(stop, 128 + SIGKILL)) -- not seen to exit: answered as ended by the kill it was sent
      end)
    end

    ---@param stream "stdout" | "stderr"
    local function reader(stream)
      return function(err, data)
        if err then
          halt({ kind = "unreadable", detail = tostring(err) })
        elseif data and not (stop and stop.kind == "capped") then
          bytes = bytes + #data
          if bytes > OUTPUT_CAP then
            halt({ kind = "capped" })
          else
            table.insert(kept[stream], data)
          end
        end
      end
    end

    local exe = resolve(spec.exe)
    if not exe then
      finish({ kind = "unresolved" })
      return
    end
    local cmd = { exe }
    vim.list_extend(cmd, spec.argv)
    local ok, spawned = pcall(start, cmd, {
      cwd = spec.cwd,
      env = ENV,
      stdin = spec.stdin or "",
      stdout = reader("stdout"),
      stderr = reader("stderr"),
    }, function(completed)
      finish(ended(stop, completed.signal ~= 0 and 128 + completed.signal or completed.code))
    end)
    if not ok then
      finish({ kind = "unstarted", detail = tostring(spawned) })
      return
    end
    obj = spawned
    -- Never stop a run before its timeout: the loop's cached clock may predate the run's start, and even
    -- refreshed it counts whole milliseconds (truncated), so a deadline of exactly timeout_ms can land up
    -- to 1 ms early. The log still records timeout_ms, the timeout the run was armed with.
    vim.uv.update_time()
    deadline = vim.uv.new_timer()
    deadline:start(spec.timeout_ms + 1, 0, function()
      halt({ kind = "timed_out" })
    end)
  end


  ---The ring log's entries, oldest first (AD-12).
  ---@return lookout.LogEntry[]
  function runner.entries()
    return log.entries(current)
  end

  return runner
end

local lookouts = M.new()
M.run, M.entries = lookouts.run, lookouts.entries

return M
