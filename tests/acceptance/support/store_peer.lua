-- The store peer (CT-8): a second Neovim that saves to a review file through lookout's shell/store.lua
-- directly (no setup), as the plan's crash loop does, from a second worktree of the repository. It is
-- this file run as `nvim --headless -l tests/acceptance/support/store_peer.lua`, reading one JSON command
-- per line on stdin and answering one JSON event per line on stdout:
--   { op = "open", common_dir, repo, writer, key }  → opened     (store.new over the same file)
--   { op = "load" }                                 → loaded     (store.load: a re-read, as FocusGained runs)
--   { op = "put", drafts = Draft[] }                → saved{ms}  (review_doc.apply on its base, store.save)
--   { op = "loop", drafts = Draft[], from = n }     → looping, then saved{gen} forever: each save puts
--                                                     every draft with body "gen <from + k>"
--   { op = "put_each", drafts, pause_ms }           → put_all    (a save per draft, pause_ms after each)
--   { op = "put_commits", shas, prs, pause_ms }     → put_all    (store.commit_prs_put per commit, likewise)
--   { op = "hold", path }                           → held       (flock(2) on the file, until "release")
--   { op = "release", mark }                        → released   (makes the file `mark`, then lets go: the event
--                                                     can arrive after the lock is free, the file cannot)
-- plus lost{lines} whenever the store reports a lost edit, failed{op, error} for a failed store answer
-- and error{message} for anything else.
--
-- Required as a module, the same file is the spec side (support/peer.lua's process lifecycle under it):
--
--   local store_peer = require("acceptance.support.store_peer")
--   local p = store_peer.start(w, writer_dir, { repo = REPO, key = KEY })   -- ready, opened
--   p:send({ op = "put", drafts = { d } }); local saved = p:wait("saved")
--   p:kill()                                                               -- SIGKILL, returns once exited

local SCRIPT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))

-- The store peer process ----------------------------------------------------------------------------------------

local function run_store_peer()
  dofile(vim.fs.dirname(SCRIPT) .. "/peer_boot.lua")

  local function emit(event)
    io.stdout:write(vim.json.encode(event), "\n")
    io.stdout:flush()
  end

  local seq = 0
  local function rev_id()
    seq = seq + 1
    return ("peer-%d-%d-%d"):format(vim.uv.os_getpid(), vim.uv.hrtime(), seq)
  end

  local session = {} ---@type { store: lookout.StorePort, key: lookout.ReviewKey, base: lookout.ReviewDoc }

  ---Starts a store call and runs the event loop until it answers; returns its Result.
  local function await(what, start)
    local answer
    start(function(r)
      answer = r
    end)
    if not vim.wait(10000, function()
      return answer ~= nil
    end, 1) then
      error(what .. " never answered")
    end
    return answer
  end

  ---Saves `drafts` over the peer's base; answers the Result and how long the save took.
  local function put(drafts)
    local changes, rev_ids = {}, {}
    for i, d in ipairs(drafts) do
      changes[i] = { kind = "put_draft", draft = d }
      rev_ids[i] = rev_id()
    end
    local mine = require("lookout.core.review_doc").apply(session.base, changes, { now = os.time(), rev_ids = rev_ids })
    local t0 = vim.uv.hrtime()
    local r = await("store.save", function(cb)
      session.store.save(session.key, session.base, mine, cb)
    end)
    if r.ok then
      session.base = r.value.doc
    end
    return r, (vim.uv.hrtime() - t0) / 1e6
  end

  local commands = {}

  function commands.open(cmd)
    session.key = cmd.key
    session.store = require("lookout.shell.store").new({
      common_dir = cmd.common_dir,
      repo = cmd.repo,
      writer = cmd.writer,
      rev_id = rev_id,
      now = os.time,
      on_lost = function(lines)
        emit({ event = "lost", lines = lines })
      end,
      on_notice = function(line)
        emit({ event = "notice", line = line })
      end,
      on_dropped = function() end,
      log = function() end,
    })
    emit({ event = "opened" })
  end

  function commands.load()
    local r = await("store.load", function(cb)
      session.store.load(session.key, cb)
    end)
    if not r.ok then
      emit({ event = "failed", op = "load", error = r.error })
      return false
    end
    session.base = r.value.loaded.doc
    emit({ event = "loaded", kind = r.value.loaded.kind })
    return true
  end

  function commands.put(cmd)
    local r, ms = put(cmd.drafts)
    emit(r.ok and { event = "saved", ms = ms } or { event = "failed", op = "save", error = r.error, ms = ms })
  end

  function commands.loop(cmd)
    if not commands.load() then
      return
    end
    emit({ event = "looping" })
    local gen = cmd.from
    while true do
      gen = gen + 1
      local drafts = {}
      for i, d in ipairs(cmd.drafts) do
        drafts[i] = vim.tbl_extend("force", d, { body = "gen " .. gen })
      end
      local r = put(drafts)
      if not r.ok then
        emit({ event = "failed", op = "save", error = r.error })
        return
      end
      emit({ event = "saved", gen = gen })
    end
  end

  ---Runs `write` for each of `items`, a pause after each; reports the first failure, or the lot.
  local function each(items, pause_ms, write)
    for _, item in ipairs(items) do
      local r = write(item)
      if not r.ok then
        emit({ event = "failed", op = "save", error = r.error })
        return
      end
      vim.wait(pause_ms, function()
        return false
      end, 5)
    end
    emit({ event = "put_all" })
  end

  function commands.put_each(cmd)
    each(cmd.drafts, cmd.pause_ms, function(d)
      return (put({ d }))
    end)
  end

  function commands.put_commits(cmd)
    each(cmd.shas, cmd.pause_ms, function(sha)
      return await("store.commit_prs_put", function(cb)
        session.store.commit_prs_put(sha, cmd.prs, cb)
      end)
    end)
  end

  local release ---@type fun()?

  function commands.hold(cmd)
    release = require("support.flock").hold(cmd.path)
    emit({ event = "held" })
  end

  function commands.release(cmd)
    require("support.files").write(cmd.mark, "")
    assert(release, "no lock held")()
    emit({ event = "released" })
  end

  emit({ event = "ready" })
  for line in io.stdin:lines() do
    local ok, cmd = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if ok and type(cmd) == "table" and cmd.op == "quit" then
      break
    elseif not ok or type(cmd) ~= "table" or commands[cmd.op] == nil then
      emit({ event = "error", message = "not a command: " .. line })
    else
      local run_ok, err = xpcall(commands[cmd.op], debug.traceback, cmd)
      if not run_ok then
        emit({ event = "error", message = tostring(err) })
      end
    end
  end
end

local required_as = ... -- the module name when required; nothing when run with `nvim -l`
if type(required_as) ~= "string" then
  run_store_peer()
  return
end

-- The spec side -------------------------------------------------------------------------------------------------

local peer = require("acceptance.support.peer")
local driver = require("support.driver")

local M = {}

---@class acceptance.StorePeer: acceptance.PeerProcess
local StorePeer = setmetatable({}, { __index = peer.Process })
StorePeer.__index = StorePeer

---The peer's events named `name` (all when nil). Raises on an error or failed event, or when the peer
---exited unasked: a peer that cannot do its part makes the testcase meaningless.
---@param name string?
---@return table[]
function StorePeer:events(name)
  local out = {}
  for _, line in ipairs(self.lines) do
    local ok, e = pcall(vim.json.decode, line)
    if not ok or type(e) ~= "table" then
      error("store peer wrote garbage: " .. line .. "\n" .. self.stderr, 0)
    elseif e.event == "error" or e.event == "failed" then
      error("store peer: " .. vim.inspect(e) .. "\n" .. self.stderr, 0)
    elseif name == nil or e.event == name then
      out[#out + 1] = e
    end
  end
  if self.exit and not self.killed then
    error(("store peer exited (code %d): %s"):format(self.exit.code, self.stderr), 0)
  end
  return out
end

---Waits (default WAIT_MS) for the peer's `n`th event named `name`; answers it.
---@param name string
---@param n integer?
---@param ms integer?
---@return table
function StorePeer:wait(name, n, ms)
  n = n or 1
  driver.wait_for(("the store peer's %s event #%d"):format(name, n), function()
    return #self:events(name) >= n
  end, ms)
  return self:events(name)[n]
end

---SIGKILL; returns once the process is gone (the kernel has freed any lock it held).
function StorePeer:kill()
  peer.Process.kill(self)
  driver.wait_for("the killed store peer to exit", function()
    return self.exit ~= nil
  end)
end

---A store peer over a review file, as the session of the checkout `writer`: started, ready, and opened
---on `opts.repo`'s review `opts.key` in the common directory `w.git_dir`.
---@param w review_world.World
---@param writer string
---@param opts { repo: table, key: table }
---@return acceptance.StorePeer
function M.start(w, writer, opts)
  local p = peer.spawn(SCRIPT, StorePeer) --[[@as acceptance.StorePeer]]
  p:wait("ready")
  p:send({ op = "open", common_dir = w.git_dir, repo = opts.repo, writer = writer, key = opts.key })
  p:wait("opened")
  return p
end

return M
