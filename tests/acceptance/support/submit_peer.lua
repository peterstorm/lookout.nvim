-- The submit peer (CT-7, AD-5's two-session cases): a second Neovim with lookout's real `setup`, sharing
-- the world's repository, its review file and the stand-in gh's server state. It is this file run as
-- `nvim --headless -l tests/acceptance/support/submit_peer.lua`: it reads one JSON command per line from a
-- commands file and answers one JSON event per line in an events file (both in LOOKOUT_SUBMIT_PEER_DIR),
-- each answer carrying the command's `seq`. It drives the review exactly as submit_spec does, through
-- support/submit_view.lua. Files, not stdin and stdout: a command (a submit, a long synchronous send) may
-- run for seconds, and the spec side reads every answer, however late, from the file. Its waits run on a
-- budget four times the spec's (LOOKOUT_WAIT_MS is set so for the peer): a second Neovim setting up and
-- sending beside the spec's is slower.
--
--   commands: setup{root, at?, opts}  time{at}  review  open_file  open_submit{body}  confirm  press_s
--             edit_draft{line, body}  state → { pending, notifications }  quit
--
-- Required as a module, the same file is the spec side (support/peer.lua's process lifecycle under it):
--
--   local submit_peer = require("acceptance.support.submit_peer")
--   local p = submit_peer.start(w, { at = t, opts = setup_opts })   -- started, set up, #142 open
--   p:call("open_submit", { body = "theirs" }); p:call("confirm")
--   local s = p:state()                                             -- { pending, notifications }

local SCRIPT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local AUTH = "src/auth.lua"

-- The submit peer process ---------------------------------------------------------------------------------------

local function run_peer()
  dofile(vim.fs.dirname(SCRIPT) .. "/peer_boot.lua")
  local world = require("support.world")
  local driver = require("support.driver")
  local content = require("acceptance.support.review_content")
  local sv = require("acceptance.support.submit_view")

  local dir = assert(vim.env.LOOKOUT_SUBMIT_PEER_DIR, "LOOKOUT_SUBMIT_PEER_DIR is not set")
  local commands, events = dir .. "/commands.jsonl", dir .. "/events.jsonl"

  local function emit(event)
    local fd = assert(io.open(events, "ab"))
    fd:write(vim.json.encode(event), "\n")
    fd:close()
  end

  local offset = 0
  local function next_command()
    local fd = io.open(commands, "rb")
    if not fd then
      return nil
    end
    local text = fd:read("*a")
    fd:close()
    local nl = text:find("\n", offset + 1, true)
    if not nl then
      return nil
    end
    local line = text:sub(offset + 1, nl - 1)
    offset = nl
    return vim.json.decode(line)
  end

  local handlers = {
    setup = function(c)
      if type(c.at) == "number" then
        world.set_time(c.at)
      end
      vim.fn.chdir(c.root)
      vim.cmd.edit(vim.fn.fnameescape(c.root .. "/README.md"))
      require("lookout").setup(c.opts)
    end,
    time = function(c)
      world.set_time(c.at)
    end,
    review = function()
      sv.open_review()
    end,
    open_file = function()
      sv.open_file(AUTH, content.lines("head", AUTH))
    end,
    open_submit = function(c)
      sv.type_body(sv.open_submit(), c.body)
    end,
    confirm = function()
      sv.confirm(assert(sv.submit_view(), "no submit view is open"))
    end,
    press_s = function()
      sv.press_s()
    end,
    edit_draft = function(c)
      sv.draft_at({ line = c.line, body = c.body })
    end,
    state = function()
      return { pending = sv.pending_header() or vim.NIL, notifications = driver.messages() }
    end,
  }

  emit({ seq = 0, event = "done" })
  local deadline = vim.uv.now() + 10 * 60 * 1000 -- never outlive a run whose spec side died
  while vim.uv.now() < deadline do
    local c = next_command()
    if c == nil then
      vim.wait(10)
    elseif c.op == "quit" then
      return
    else
      local ok, value = pcall(function()
        return assert(handlers[c.op], "unknown peer op " .. tostring(c.op))(c)
      end)
      emit(ok and { seq = c.seq, event = "done", value = value } or { seq = c.seq, event = "error", message = tostring(value) })
    end
  end
end

local required_as = ... -- the module name when required; nothing when run with `nvim -l`
if type(required_as) ~= "string" then
  run_peer()
  return
end

-- The spec side -------------------------------------------------------------------------------------------------

local world = require("support.world")
local peer = require("acceptance.support.peer")

local M = {}

M.WAIT_MS = world.WAIT_MS * 4 -- one peer command, and every wait inside the peer
M.START_MS = world.WAIT_MS * 10 -- a peer Neovim starting, setting up and opening #142

local function write_file(path, text, mode)
  local fd = assert(io.open(path, mode or "wb"), "cannot write " .. path)
  fd:write(text)
  fd:close()
end

---@class acceptance.SubmitPeer: acceptance.PeerProcess
---@field commands string
---@field events_path string
---@field seq integer
local SubmitPeer = setmetatable({}, { __index = peer.Process })
SubmitPeer.__index = SubmitPeer

---Every event the peer has answered, in order: whole lines only (one being written is read next time).
---@return table[]
function SubmitPeer:events()
  local fd = io.open(self.events_path, "rb")
  local text = fd and fd:read("*a") or ""
  if fd then
    fd:close()
  end
  local out = {}
  for line in text:gmatch("([^\n]*)\n") do
    out[#out + 1] = vim.json.decode(line)
  end
  return out
end

---Sends a command without waiting; answers its sequence number for await().
---@param op string
---@param args table?
---@return integer
function SubmitPeer:send(op, args)
  self.seq = self.seq + 1
  write_file(self.commands, vim.json.encode(vim.tbl_extend("force", args or {}, { op = op, seq = self.seq })) .. "\n", "ab")
  return self.seq
end

---Waits (default M.WAIT_MS) for the peer's answer to command `seq`; raises on its error, its exit or a
---timeout.
---@param seq integer
---@param what string
---@param ms integer?
---@return any value
function SubmitPeer:await(seq, what, ms)
  local found
  vim.wait(ms or M.WAIT_MS, function()
    for _, e in ipairs(self:events()) do
      if e.seq == seq then
        found = e
        return true
      end
    end
    return self.proc:is_closing()
  end, 10)
  if found == nil then
    error(("peer: %s: %s; its stderr: %s"):format(what, self.proc:is_closing() and "it exited" or "timed out", self.stderr), 2)
  elseif found.event == "error" then
    error(("peer: %s: %s"):format(what, found.message), 2)
  end
  return found.value
end

---Sends a command and waits for its answer.
---@param op string
---@param args table?
---@param ms integer?
---@return any value
function SubmitPeer:call(op, args, ms)
  return self:await(self:send(op, args), op, ms)
end

---The peer's Pending header and every line it notified.
---@return { pending: string?, notifications: string[] }
function SubmitPeer:state()
  local s = self:call("state")
  return { pending = s.pending ~= vim.NIL and s.pending or nil, notifications = s.notifications or {} }
end

SubmitPeer.stop = peer.Process.kill

---Starts a second Neovim in the world's repository (the same environment: HOME, PATH, the stand-in gh's
---scenario, log and server state), runs setup with `opts.opts` at clock `opts.at`, and opens #142.
---@param w review_world.World
---@param opts { at: integer?, opts: table }
---@return acceptance.SubmitPeer
function M.start(w, opts)
  local dir = world.tmpdir("submit-peer")
  local commands, events = dir .. "/commands.jsonl", dir .. "/events.jsonl"
  write_file(commands, "")
  write_file(events, "")
  local p = peer.spawn(SCRIPT, SubmitPeer, {
    cwd = w.root,
    env = { LOOKOUT_SUBMIT_PEER_DIR = dir, LOOKOUT_WAIT_MS = tostring(M.WAIT_MS) },
  }) --[[@as acceptance.SubmitPeer]]
  p.commands, p.events_path, p.seq = commands, events, 0
  p:await(0, "the peer Neovim to start", M.START_MS)
  p:call("setup", { root = w.root, at = opts.at, opts = opts.opts }, M.START_MS)
  p:call("review", nil, M.START_MS)
  return p
end

return M
