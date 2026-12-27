-- The peer: a second Neovim beside the one running the specs (CT-6; CT-7 and CT-8 add their commands).
-- It is this file run as `nvim --headless -l tests/acceptance/support/peer.lua`, reading one JSON command
-- per line on stdin and answering one JSON event per line on stdout. Required as a module, the same file
-- is the spec side that starts and drives peers. The spec side, like the worlds, never waits (AD-9): a
-- spec polls the peer's events with vim.wait itself. The peer process does block: a hold with a number
-- of ms sleeps (vim.uv.sleep) for that long and then releases, reading no command meanwhile, so a
-- release or quit sent during a timed hold is acted on only after it.
--
--   local peer = require("acceptance.support.peer")
--   local p = peer.start()
--   p:hold(review_file .. ".lock", 1000)   -- flock(LOCK_EX) that file, release it 1000 ms later
--   vim.wait(world.WAIT_MS, function() return p:holding() end)
--   ...                                     -- the session under test meets a held lock
--   vim.wait(2000, function() return p:released() end)
--
-- The lock is the kernel's flock(2) on the file's descriptor, the lock lookout's shell/store.lua takes on
-- `<review file>.lock` (AD-4): while the peer holds it, lookout's save waits; a killed peer frees it at
-- once. An after-each check kills every peer a testcase left running.
--
-- Commands (stdin):  { "op": "hold", "path": <file>, "ms": <integer|null> }   null ms: until release
--                    { "op": "release" }   { "op": "quit" }
-- Events (stdout):   { "event": "ready" }  { "event": "held", "path": … }  { "event": "released", "path": … }
--                    { "event": "error", "message": … }

local SCRIPT = debug.getinfo(1, "S").source:sub(2)

-- The peer process ---------------------------------------------------------------------------------------------

local function run_peer()
  local ffi = require("ffi")
  ffi.cdef("int flock(int fd, int operation);")
  local LOCK_EX, LOCK_UN = 2, 8

  local function emit(event)
    io.stdout:write(vim.json.encode(event), "\n")
    io.stdout:flush()
  end

  local held ---@type { fd: integer, path: string }?

  local function release()
    if held then
      ffi.C.flock(held.fd, LOCK_UN)
      vim.uv.fs_close(held.fd)
      emit({ event = "released", path = held.path })
      held = nil
    end
  end

  local commands = {
    hold = function(cmd)
      release()
      local fd, err = vim.uv.fs_open(cmd.path, "a", 420)
      if not fd then
        emit({ event = "error", message = ("cannot open %s: %s"):format(cmd.path, err) })
        return
      end
      if ffi.C.flock(fd, LOCK_EX) ~= 0 then
        vim.uv.fs_close(fd)
        emit({ event = "error", message = "flock failed on " .. cmd.path })
        return
      end
      held = { fd = fd, path = cmd.path }
      emit({ event = "held", path = cmd.path })
      if type(cmd.ms) == "number" then
        vim.uv.sleep(cmd.ms)
        release()
      end
    end,
    release = release,
  }

  emit({ event = "ready" })
  for line in io.stdin:lines() do
    local ok, cmd = pcall(vim.json.decode, line)
    if not ok or type(cmd) ~= "table" then
      emit({ event = "error", message = "not a command: " .. line })
    elseif cmd.op == "quit" then
      break
    elseif commands[cmd.op] then
      commands[cmd.op](cmd)
    else
      emit({ event = "error", message = "unknown op " .. tostring(cmd.op) })
    end
  end
  release()
end

local required_as = ... -- the module name when required; nothing when run with `nvim -l`
if type(required_as) ~= "string" then
  run_peer()
  return
end

-- The spec side -------------------------------------------------------------------------------------------------
--
-- Every second Neovim the acceptance specs start is a peer process (spawn): this file's lock peer, the
-- store peer (support/store_peer.lua) and the submit peer (support/submit_peer.lua). spawn owns the
-- process's lifecycle for all of them: the same Neovim binary and environment, stdout split into lines,
-- stderr and the exit kept, kill, and one after-each sweep that kills every peer a testcase left running.
-- Each peer adds only its own commands and events on top (a class whose __index falls back to Process).

local M = {}

---@class acceptance.PeerProcess
---@field proc vim.SystemObj
---@field lines string[]              stdout lines received so far (filled from the process's callback)
---@field partial string              the stdout text after the last newline
---@field stderr string               everything the process wrote to stderr
---@field exit vim.SystemCompleted?   set once the process has exited
---@field killed boolean              kill() was asked: an exit is expected
local Process = {}
Process.__index = Process
M.Process = Process

local running = {} ---@type table<acceptance.PeerProcess, true>

---@class acceptance.SpawnOpts
---@field cwd string?
---@field env table<string, string>?   added to the inherited environment

---Starts `nvim --headless -l <script>` (this Neovim's binary, its environment: HOME, PATH, the stand-in
---gh) as a peer whose metatable is `class` (default Process; a peer's class falls back to Process).
---@param script string
---@param class table?
---@param opts acceptance.SpawnOpts?
---@return acceptance.PeerProcess
function M.spawn(script, class, opts)
  opts = opts or {}
  local p = setmetatable({ lines = {}, partial = "", stderr = "", killed = false }, class or Process)
  p.proc = vim.system({ vim.v.progpath, "--headless", "-l", script }, {
    cwd = opts.cwd,
    env = opts.env,
    stdin = true,
    stdout = function(_, data)
      if data then
        local text = p.partial .. data
        local last = 1
        for line, stop in text:gmatch("([^\n]*)\n()") do
          p.lines[#p.lines + 1] = line
          last = stop
        end
        p.partial = text:sub(last)
      end
    end,
    stderr = function(_, data)
      if data then
        p.stderr = p.stderr .. data
      end
    end,
  }, function(done)
    p.exit = done
  end)
  running[p] = true
  return p
end

---Writes `cmd` to the peer's stdin as one JSON line.
---@param cmd table
function Process:send(cmd)
  self.proc:write(vim.json.encode(cmd) .. "\n")
end

---SIGKILL (the kernel frees any lock the peer held); returns at once.
function Process:kill()
  self.killed = true
  running[self] = nil
  if not self.proc:is_closing() then
    self.proc:kill("sigkill")
  end
end

if _G.after_each_check then
  _G.after_each_check(function()
    for p in pairs(running) do
      p:kill()
    end
  end)
end

-- The lock peer (this file) ------------------------------------------------------------------------------------

---@class acceptance.Peer: acceptance.PeerProcess
local Peer = setmetatable({}, { __index = Process })
Peer.__index = Peer

---Starts a lock peer Neovim (this file).
---@return acceptance.Peer
function M.start()
  return M.spawn(SCRIPT, Peer) --[[@as acceptance.Peer]]
end

---Locks `path` with flock(LOCK_EX), creating the file when missing; `ms` releases it after that long,
---the peer process blocked meanwhile (nil: on release()). Returns at once: poll holding().
---@param path string
---@param ms integer?
function Peer:hold(path, ms)
  self:send({ op = "hold", path = path, ms = ms or vim.NIL })
end

function Peer:release()
  self:send({ op = "release" })
end

---Every event the peer has answered, in order.
---@return table[]
function Peer:events()
  return vim.tbl_map(function(line)
    local ok, e = pcall(vim.json.decode, line)
    return ok and e or { event = "garbage", line = line }
  end, self.lines)
end

---The last hold/release event's name, or nil. Raises on an error event: a peer that cannot lock makes a
---testcase that needs the lock meaningless.
---@return "held"|"released"|nil
local function last_lock_event(p)
  local last
  for _, e in ipairs(p:events()) do
    if e.event == "error" or e.event == "garbage" then
      error("peer: " .. (e.message or e.line or "?"), 3)
    elseif e.event == "held" or e.event == "released" then
      last = e.event
    end
  end
  return last
end

---True while the peer holds its lock.
---@return boolean
function Peer:holding()
  return last_lock_event(self) == "held"
end

---True once the peer has released the lock it held.
---@return boolean
function Peer:released()
  return last_lock_event(self) == "released"
end

---Kills the peer (the kernel frees any lock it held).
Peer.stop = Process.kill

return M
