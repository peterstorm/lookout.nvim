-- The harness's own processes (git snapshots, child runners, stand-in checks), run so that every byte
-- they write is read on every supported Neovim (NFR-024).
--
--   local system = require("support.system")
--   local r = system.run({ "git", "status" }, { cwd = dir }):wait()   -- { code, signal, stdout, stderr }
--
-- Neovim 0.10's vim.system closes a process's pipes as soon as its exit is reported, dropping output
-- still unread in them (neovim#30846, fixed in 0.11): under load a `git status` could read back empty
-- and fail SC-002 on a repository nothing changed. This runs over vim.uv.spawn and answers only once the
-- process exited and both pipes reached EOF, as lookout's shell/process does. Only the harness uses it;
-- lookout never reaches it.
--
-- A failed read of stdout or stderr, or a failed write of stdin, makes `wait` raise instead of
-- answering: the output it holds is then partial, and a snapshot built from it (SC-002's `git status`)
-- would decide on the wrong data. A process that exits without reading its stdin is no failure: the write is
-- refused with EPIPE then, or on macOS also with ENOTCONN, and the exit code says how the process fared.

local M = {}

---Whether a write of stdin failed only because the process had closed it, or was gone.
---@param e string
---@return boolean
local function reader_gone(e)
  return e:find("EPIPE", 1, true) ~= nil or e:find("ENOTCONN", 1, true) ~= nil
end

---@class support.system.Opts
---@field cwd string?
---@field env table<string, string>?  over the editor's environment, or the whole environment with clear_env
---@field clear_env boolean?
---@field stdin string?               written whole, then closed; without it the process reads an empty stdin
---@field timeout integer?            ms before the process is stopped (SIGTERM, as vim.system's timeout); its code is then 124

---@class support.system.Completed
---@field code integer
---@field signal integer
---@field stdout string
---@field stderr string

---@class support.system.Obj
---@field wait fun(self: support.system.Obj, ms: integer?): support.system.Completed

---@param env table<string, string>?
---@param clear boolean?
---@return string[]
local function environment(env, clear)
  local base = clear and {} or vim.fn.environ()
  base.NVIM_LISTEN_ADDRESS = nil
  local out = {}
  for k, v in pairs(vim.tbl_extend("force", base, env or {})) do
    out[#out + 1] = ("%s=%s"):format(k, tostring(v))
  end
  return out
end

---Starts `cmd`; raises when it cannot start. Past `opts.timeout` the process gets SIGTERM. `wait` runs
---the event loop until the process exited and its output is read whole, then answers; past `ms` it
---kills the process (SIGKILL) first. A process either stopped ends with code 124. `wait` raises when a
---pipe failed (see the header).
---@param cmd string[]
---@param opts support.system.Opts?
---@return support.system.Obj
function M.run(cmd, opts)
  opts = opts or {}
  local uv = vim.uv
  local stdin, stdout, stderr = assert(uv.new_pipe(false)), assert(uv.new_pipe(false)), assert(uv.new_pipe(false))
  local out, err = {}, {}
  local exit ---@type { code: integer, signal: integer }?
  local open = 2
  local broken = {} ---@type string[]  each pipe failure, named by its stream
  local killed = false

  local function close(h)
    if not h:is_closing() then
      h:close()
    end
  end

  local timer = opts.timeout and assert(uv.new_timer()) or nil
  local handle, pid_or_err
  handle, pid_or_err = uv.spawn(cmd[1], {
    args = vim.list_slice(cmd, 2),
    cwd = opts.cwd,
    env = environment(opts.env, opts.clear_env),
    stdio = { stdin, stdout, stderr },
    hide = true,
  }, function(code, signal)
    close(handle)
    if timer then
      close(timer)
    end
    exit = { code = code, signal = signal }
  end)
  if not handle then
    for _, h in ipairs({ stdin, stdout, stderr, timer }) do
      close(h)
    end
    error(("support.system: %s could not start: %s"):format(cmd[1], tostring(pid_or_err)), 2)
  end
  ---Stops the process with `signal` unless it already exited.
  local function stop(signal)
    if exit == nil and not handle:is_closing() then
      killed = true
      handle:kill(signal)
    end
  end
  if timer then
    timer:start(opts.timeout, 0, function()
      close(timer)
      stop("sigterm")
    end)
  end
  for _, s in ipairs({ { pipe = stdout, chunks = out, name = "stdout" }, { pipe = stderr, chunks = err, name = "stderr" } }) do
    local pipe, chunks = s.pipe, s.chunks
    pipe:read_start(function(e, data)
      if e then
        broken[#broken + 1] = ("%s read failed: %s"):format(s.name, tostring(e))
      elseif data then
        chunks[#chunks + 1] = data
      end
      if e or data == nil then
        pipe:read_stop()
        close(pipe)
        open = open - 1
      end
    end)
  end
  stdin:write(opts.stdin or "", function(e)
    if e and not reader_gone(tostring(e)) then
      broken[#broken + 1] = ("stdin write failed: %s"):format(tostring(e))
    end
  end)
  stdin:shutdown(function()
    close(stdin)
  end)

  ---@type support.system.Obj
  return {
    wait = function(_, ms)
      local function done()
        return exit ~= nil and open == 0
      end
      if not vim.wait(ms or 10 * 60 * 1000, done, 5) then
        stop("sigkill")
        vim.wait(5000, done, 5)
      end
      if #broken > 0 then
        error(("support.system: %s: %s"):format(cmd[1], table.concat(broken, "; ")), 2)
      end
      local e = exit or { code = -1, signal = 9 }
      return {
        code = killed and 124 or e.code,
        signal = e.signal,
        stdout = table.concat(out),
        stderr = table.concat(err),
      }
    end,
  }
end

return M
