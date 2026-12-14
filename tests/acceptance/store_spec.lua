-- CT-8 acceptance: persistent review state (AS-044, FR-100, FR-101; NFR-020, NFR-023, SC-004). Production
-- path only (AD-15): every item is made through the UI, `:Review` and the composer's `:w` go through
-- Neovim's command dispatcher (nvim_cmd), keys (c, <Space>, <C-s>, R) through Neovim's input with mappings
-- applied (nvim_feedkeys), FocusGained through nvim_exec_autocmds, and the real event loop runs with
-- vim.wait. A restart is world.restart() then setup: only disk state crosses. Observed: the panel, signs,
-- the thread view, the captured vim.notify, `:Lookout log`, the stand-in gh's call log, the review file
-- on disk and refs/lookout/ in the common directory.
--
-- The surface these tests read is declared in lua/lookout/types/store.lua ("Lost edits on screen", "The
-- review file on disk"), the submit view and its GitHub operations in lua/lookout/types/submit.lua (CT-7);
-- support/review_world.lua documents the repository (src/auth.lua's head lines), support/comments_world.lua
-- the threads and the readers of the review file.
--
-- The second session is always a real second Neovim (`nvim --headless -l`):
--   * support/peer.lua (CT-6) when it only holds the review file's lock;
--   * this file, run as a script, when it saves: a store peer that drives lookout's shell/store.lua
--     directly (no setup), as the plan's crash loop does, from a second worktree of the repository. It
--     reads one JSON command per line on stdin and answers one JSON event per line on stdout:
--       { op = "open", common_dir, repo, writer, key }  → opened     (store.new over the same file)
--       { op = "load" }                                 → loaded     (store.load: a re-read, as FocusGained runs)
--       { op = "put", drafts = Draft[] }                → saved{ms}  (review_doc.apply on its base, store.save)
--       { op = "loop", drafts = Draft[], from = n }     → looping, then saved{gen} forever: each save puts
--                                                         every draft with body "gen <from + k>"
--     plus lost{lines} whenever the store reports a lost edit, failed{op, error} for a failed store
--     answer and error{message} for anything else. support/peer.lua holds only the lock and cannot be
--     extended here (it is CT-6's file), so the saving peer lives beside the testcases that use it.

local SCRIPT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))

-- The store peer (this file run as `nvim --headless -l`) ---------------------------------------------------------

local function run_store_peer()
  local root = vim.fn.fnamemodify(SCRIPT, ":h:h:h")
  package.path = table.concat({ root .. "/lua/?.lua", root .. "/lua/?/init.lua", package.path }, ";")
  vim.opt.rtp:prepend(root)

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
      on_dropped = function() end,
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

if _G.arg and _G.arg[0] and vim.fs.normalize(vim.fn.fnamemodify(_G.arg[0], ":p")) == SCRIPT then
  run_store_peer()
  return
end

-- The specs ------------------------------------------------------------------------------------------------------

local world = require("support.world")
local gh = require("support.gh")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")
local peer = require("acceptance.support.peer")

local WAIT = world.WAIT_MS
local LOCK_WAIT_MS = 2000 -- AD-4: a held lock is retried for up to 2 s, then local_failed
local AUTH = "src/auth.lua"
local HEAD = rw.lines("head", AUTH)
local REPO = { host = "github.com", owner = "lookout", name = "demo" } -- rw.SLUG, as lookout.GitHubRepo
local KEY = { kind = "pr", n = rw.PR } -- the ReviewKey of #142
local OPEN_ENTRY = "should this be httpOnly%?$" -- the panel entry of the open thread (comments_world)
local OPEN_TEXT = "should this be httpOnly?"
local NOT_JSON = "this is not a lookout review file {\n"
local SUBMIT_OPS = { query = "LookoutMyReviews", send = "LookoutAddPullRequestReview" } -- types/submit.lua (CT-7)

---What NFR-023's one message says when another session's later save replaced my draft on line 40
---(types/store.lua, "Lost edits on screen").
local LOST_D = "lookout: your draft at src/auth.lua:40 was replaced by a later save in another session"

-- The seams (AD-15) ----------------------------------------------------------------------------------------

---The real setup (lua/lookout/init.lua) for the checkout at `at` (default: the world's working tree).
local function setup(w, at)
  require("lookout").setup(w:setup_opts(at and { repos = { [at] = rw.SLUG } } or nil))
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---`:w` in the current window (the composer's acwrite buffer).
local function write()
  vim.api.nvim_cmd({ cmd = "write" }, {})
end

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---The editor regaining focus: lookout re-reads every open review's state.
local function focus_gained()
  vim.api.nvim_exec_autocmds("FocusGained", {})
end

---The event loop until `pred` holds, or the testcase fails naming `what`.
local function wait_for(what, pred, ms)
  if not vim.wait(ms or WAIT, pred, 10) then
    error("timed out waiting for " .. what, 2)
  end
end

local function wait_eq(what, expected, get, ms)
  vim.wait(ms or WAIT, function()
    return vim.deep_equal(expected, get())
  end, 10)
  eq(expected, get(), what)
end

---Runs the event loop for `ms` (to let anything that should not happen happen).
local function settle(ms)
  vim.wait(ms or 200, function()
    return false
  end, 10)
end

local function now_ms()
  return vim.uv.hrtime() / 1e6
end

---Polls `pred` every 5 ms for up to `ms` (default: the lock window plus WAIT); answers the time it first
---held (now_ms), or nil.
local function when(pred, ms)
  local at
  vim.wait(ms or LOCK_WAIT_MS + WAIT, function()
    if pred() then
      at = now_ms()
      return true
    end
    return false
  end, 5)
  return at
end

-- Files on disk ---------------------------------------------------------------------------------------------------

local function read_bytes(path)
  local fd = assert(io.open(path, "rb"), "cannot read " .. path)
  local text = fd:read("*a")
  fd:close()
  return text
end

local function write_bytes(path, text)
  local fd = assert(io.open(path, "wb"), "cannot write " .. path)
  fd:write(text)
  fd:close()
end

---A review file as JSON, nulls and empty objects kept, so writing it back changes only what a case edits.
---Raises when the file is not one whole JSON document.
local function read_doc(path)
  local text = read_bytes(path)
  local ok, doc = pcall(vim.json.decode, text)
  if not ok or type(doc) ~= "table" then
    error(("%s is not one whole JSON document: %s"):format(path, text:sub(1, 300)), 2)
  end
  return doc
end

---The id and item of the live draft whose body is `body` in a decoded review document.
local function live_draft_item(doc, body)
  for id, item in pairs(doc.drafts) do
    if item.deleted == false and item.value.body == body then
      return id, item
    end
  end
  error("no live draft with body " .. vim.inspect(body), 2)
end

---The live submission records stored for the repository (lookout.SubmissionRecord values).
local function live_records(w)
  return cw.stored(w, function(v)
    return type(v.id) == "string" and type(v.fingerprint) == "string" and type(v.draft_revs) == "table" and type(v.settle_until) == "number"
  end)
end

---The live local note whose body is `body`, or nil.
local function stored_note(w, body)
  return cw.stored(w, function(v)
    return (v.kind == "lines" or v.kind == "file") and type(v.rev) == "table" and v.body == body
  end)[1]
end

---The commit a ref names in the checkout at `dir`, or nil.
local function ref_in(dir, name)
  local r = vim.system({ vim.env.LOOKOUT_REAL_GIT, "-C", dir, "rev-parse", "--verify", "--quiet", name }, { text = true }):wait()
  return r.code == 0 and vim.trim(r.stdout) or nil
end

-- The world ---------------------------------------------------------------------------------------------------

---cwd = the checkout at `at` (default: the world's working tree), README.md in the current window.
local function enter(w, at)
  if at == nil then
    return w:enter()
  end
  vim.fn.chdir(at)
  vim.cmd.edit(vim.fn.fnameescape(at .. "/README.md"))
end

---#142 with its two threads, the stand-in gh serving it, lookout set up in the working tree.
---@param serve comments_world.ServeOpts?
---@return review_world.World
local function start(serve)
  require("lookout") -- first: a missing entry point fails before any world is built
  local w = cw.new()
  cw.serve(w, serve)
  w:enter()
  setup(w)
  return w
end

---A Neovim restart: only disk state crosses. `between` runs while no lookout is loaded; `at` is the
---checkout the new session starts in.
---@param w review_world.World
---@param opts { at: string?, serve: comments_world.ServeOpts?, between: fun()? }?
local function restart(w, opts)
  opts = opts or {}
  world.restart()
  world.reset()
  if opts.between then
    opts.between()
  end
  cw.serve(w, opts.serve)
  enter(w, opts.at)
  setup(w, opts.at)
end

---A second worktree of the repository (detached at main); answers its real path.
---@param w review_world.World
---@return string
local function second_worktree(w)
  local wt = w.repo:add_worktree("second", "main")
  return assert(vim.uv.fs_realpath(wt.dir))
end

---Polled from right after `:Review`, before the tab exists: no panel yet is "not ready".
local function panel_ready()
  if rw.panel() == nil then
    return false
  end
  local lines = rw.panel_lines()
  return lines[1] == "#142 Refactor auth" and rw.section(lines, "Files") ~= nil
end

---`:Review 142`; waits for its panel and answers the review's tab.
local function open_review()
  review(tostring(rw.PR))
  wait_for("the review panel of #142", panel_ready)
  return vim.api.nvim_get_current_tabpage()
end

---<CR> on a file's panel line; waits until the pane shows it with `lines`. Answers the pane's window.
local function open_file(path, lines)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path) and vim.deep_equal(lines, rw.buf_lines(buf))
  end)
  return assert((rw.pane()))
end

-- The panel ----------------------------------------------------------------------------------------------------

local function files_header()
  local lines = rw.panel_lines()
  local row = rw.section(lines, "Files")
  return row and lines[row]
end

---The lines from a section header to the line before the next unindented line.
local function section_block(lines, name)
  local first = rw.section(lines, name)
  if first == nil then
    return {}
  end
  local block = { lines[first] }
  for i = first + 1, #lines do
    if not vim.startswith(lines[i], "  ") then
      break
    end
    block[#block + 1] = lines[i]
  end
  return block
end

local function pending_block(tab)
  return section_block(rw.panel_lines(tab), "Pending")
end

---The Pending block with its entries sorted: a comparison that holds whatever order they are listed in.
local function pending_set(tab)
  local block = pending_block(tab)
  local entries = vim.list_slice(block, 2)
  table.sort(entries)
  return { header = block[1], entries = entries }
end

local function contains(lines, needle)
  for _, l in ipairs(lines) do
    if l:find(needle, 1, true) then
      return true
    end
  end
  return false
end

-- The composer -------------------------------------------------------------------------------------------------

---Waits for the composer float a key opened; answers its buffer.
local function composer()
  wait_for("the composer float", function()
    return rw.in_float() and cw.editing() ~= nil
  end)
  return vim.api.nvim_get_current_buf()
end

---Replaces the current buffer's text, as typed, ending in normal mode.
local function type_text(text)
  press("<Esc>ggcG" .. text .. "<Esc>")
end

local function close_composer()
  if rw.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

---A comment key (c on the line, Vjjc from it, C) on `line` of the pane, `text` typed, saved with :w, the
---float closed. Answers when :w was dispatched (now_ms).
local function compose(line, keys, text)
  rw.focus(assert((rw.pane())), line)
  press(keys)
  composer()
  type_text(text)
  local at = now_ms()
  write()
  close_composer()
  return at
end

local function draft_at(line, text)
  return compose(line, "c", text)
end

---A line draft as lookout.Draft, on the head's line of src/auth.lua (what the store peer saves).
local function line_draft(w, id, line, body)
  return { kind = "line", id = id, path = AUTH, side = "RIGHT", commit = w:pr().head, line = line, snapshot = { HEAD[line] }, body = body }
end

-- Messages -----------------------------------------------------------------------------------------------------

local function messages_matching(pred)
  local out = {}
  for _, n in ipairs(world.notifications()) do
    if type(n.msg) == "string" and pred(n.msg) then
      out[#out + 1] = n.msg
    end
  end
  return out
end

---Every lost-edit line naming draft D (line 40).
local function lost_d()
  return messages_matching(function(m)
    return m == LOST_D
  end)
end

---Every local_failed line (result.describe: "local operation <op> failed…").
local function local_failed()
  return messages_matching(function(m)
    return m:find("local operation", 1, true) ~= nil
  end)
end

-- The store peer (spec side) ---------------------------------------------------------------------------------------

---@class store_spec.StorePeer
---@field proc vim.SystemObj
---@field lines string[]
---@field partial string
---@field stderr string
---@field exit vim.SystemCompleted?
---@field killed boolean
local StorePeer = {}
StorePeer.__index = StorePeer

local store_peers = {} ---@type table<store_spec.StorePeer, true>

---Starts this file as a store peer Neovim (same binary and environment).
---@return store_spec.StorePeer
local function spawn_store_peer()
  local p = setmetatable({ lines = {}, partial = "", stderr = "", killed = false }, StorePeer)
  p.proc = vim.system({ vim.v.progpath, "--headless", "-l", SCRIPT }, {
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
  store_peers[p] = true
  return p
end

function StorePeer:send(cmd)
  self.proc:write(vim.json.encode(cmd) .. "\n")
end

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

---Waits for the peer's `n`th event named `name`; answers it.
---@param name string
---@param n integer?
---@param ms integer?
---@return table
function StorePeer:wait(name, n, ms)
  n = n or 1
  wait_for(("the store peer's %s event #%d"):format(name, n), function()
    return #self:events(name) >= n
  end, ms)
  return self:events(name)[n]
end

---SIGKILL; returns once the process is gone (the kernel has freed any lock it held).
function StorePeer:kill()
  self.killed = true
  if not self.proc:is_closing() then
    self.proc:kill("sigkill")
  end
  wait_for("the killed store peer to exit", function()
    return self.exit ~= nil
  end)
  store_peers[self] = nil
end

---A store peer over #142's review file, as the session of the checkout `writer` (a second worktree).
---@param w review_world.World
---@param writer string
---@return store_spec.StorePeer
local function store_peer(w, writer)
  local p = spawn_store_peer()
  p:wait("ready")
  p:send({ op = "open", common_dir = w.git_dir, repo = REPO, writer = writer, key = KEY })
  p:wait("opened")
  return p
end

if _G.after_each_check then
  _G.after_each_check(function()
    for p in pairs(store_peers) do
      p.killed = true
      if not p.proc:is_closing() then
        p.proc:kill("sigkill")
      end
      store_peers[p] = nil
    end
  end)
end

-- Persistence (FR-100, AS-044, SC-004) ------------------------------------------------------------------------------

describe("state that persists", function()
  it("AS-044: SC-004 after a restart, :Review 142 shows every saved draft: on a line, on a range and on the file", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "a line draft")
    compose(33, "Vjjc", "a range draft")
    compose(40, "C", "a file draft")
    wait_for("three drafts saved", function()
      return #cw.drafts(w) == 3
    end)

    restart(w)
    local tab = open_review()
    wait_eq("every draft pending after the restart", {
      header = "Pending  3 drafts",
      entries = { "  src/auth.lua  a file draft", "  src/auth.lua:33-35  a range draft", "  src/auth.lua:40  a line draft" },
    }, function()
      return pending_set(tab)
    end)
  end)

  it("AS-044: SC-004 after quitting, :Review 142 from a second worktree of the repository shows every saved draft", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "first draft")
    draft_at(45, "second draft")
    wait_for("two drafts saved", function()
      return #cw.drafts(w) == 2
    end)

    local wt = second_worktree(w)
    restart(w, { at = wt })
    local tab = open_review()
    wait_eq("every draft pending in the second worktree", {
      header = "Pending  2 drafts",
      entries = { "  src/auth.lua:40  first draft", "  src/auth.lua:45  second draft" },
    }, function()
      return pending_set(tab)
    end)
  end)

  it("FR-100: viewed marks and the last-reviewed head survive a restart and are shared by a second worktree", function()
    local w = start()
    open_review()
    wait_eq("no file viewed yet", "Files  0/7 viewed", files_header)
    rw.focus_file(AUTH)
    press("<Space>")
    wait_eq("src/auth.lua viewed", "Files  1/7 viewed", files_header)
    wait_eq("the reviewed head recorded at #142's head", w:pr().head, function()
      return ref_in(w.root, "refs/lookout/reviewed/142")
    end)

    local wt = second_worktree(w)
    restart(w, { at = wt })
    open_review()
    wait_eq("the viewed count in the second worktree", "Files  1/7 viewed", files_header)
    eq("viewed", assert(rw.file(rw.panel_lines(), AUTH)).status, "src/auth.lua still viewed")
    eq(w:pr().head, ref_in(wt, "refs/lookout/reviewed/142"), "the second worktree sees the reviewed head")
  end)

  it("FR-100: a reply GitHub refused survives a restart and is back in the thread's reply area in a second worktree", function()
    local w = start({ reply = "locked" })
    open_review()
    wait_for("the open thread listed", function()
      return panel_ready() and rw.find(rw.panel_lines(), OPEN_ENTRY) ~= nil
    end)
    rw.focus_panel(OPEN_ENTRY)
    press("<CR>")
    wait_for("the thread view's reply area", function()
      return cw.editing() ~= nil and cw.conversation(OPEN_TEXT) ~= nil
    end)
    type_text("kept across sessions")
    press("<C-s>")
    wait_for("the refused reply stored", function()
      local refused = cw.refused(w)
      return #refused == 1 and refused[1].text == "kept across sessions"
    end)

    local wt = second_worktree(w)
    restart(w, { at = wt })
    open_review()
    wait_for("the open thread listed", function()
      return rw.find(rw.panel_lines(), OPEN_ENTRY) ~= nil
    end)
    rw.focus_panel(OPEN_ENTRY)
    press("<CR>")
    wait_eq("the refused text back in the reply area", { "kept across sessions" }, function()
      local area = cw.editing()
      return area and cw.conversation(OPEN_TEXT) and rw.buf_lines(area)
    end)
  end)

  it("FR-100: a local note survives a restart and a second worktree's review of the same commit copies it", function()
    local w = start()
    local base = w:pr().base
    review(base)
    wait_for("the commit review's panel", function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), AUTH) ~= nil
    end)
    open_file(AUTH, rw.lines("base", AUTH))
    draft_at(40, "a local note")
    wait_for("the note stored", function()
      return stored_note(w, "a local note") ~= nil
    end)

    local wt = second_worktree(w)
    restart(w, { at = wt })
    review(base)
    wait_for("the commit review's panel", function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), AUTH) ~= nil
    end)
    local copied = ""
    wait_for("y to copy the note", function()
      vim.fn.setreg('"', "")
      rw.focus(assert(rw.panel()), 1)
      press("y")
      copied = vim.fn.getreg('"')
      return copied:find("a local note", 1, true) ~= nil
    end)
    truthy(copied:find("src/auth.lua:40", 1, true), "the note at its line:\n" .. copied)
  end)

  it("FR-100: a submission record survives a restart, and s in a second worktree reconciles it instead of sending again", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "send me")
    wait_for("the draft stored", function()
      return cw.draft(w, "send me") ~= nil
    end)

    rw.focus_panel("^#142")
    press("s")
    wait_for("the submit view: its body editor current, its summary listing the draft", function()
      return rw.in_float() and cw.editing() ~= nil and rw.float_with("send me") ~= nil
    end)
    -- confirm; the stand-in has no answer for the mutation and exits non-zero: a lost connection
    press("<C-s>")
    wait_for("the send answered", function()
      return gh.count(SUBMIT_OPS.send) == 1 and #world.notifications() > 0
    end)
    wait_for("a live submission record on disk", function()
      return #live_records(w) == 1
    end)

    local wt = second_worktree(w)
    restart(w, { at = wt })
    open_review()
    settle(300)
    rw.focus_panel("^#142")
    press("s")
    wait_for("s to ask GitHub for the recorded review first", function()
      return gh.count(SUBMIT_OPS.query) > 0
    end)
    settle(300)
    eq(0, gh.count(SUBMIT_OPS.send), "the recorded submission is not sent again")
    eq(nil, cw.editing(), "no submit view: a live record is reconciled, not submitted anew")
    eq(1, #live_records(w), "the record is kept")
    truthy(cw.draft(w, "send me"), "the draft is kept")
  end)
end)

-- Interrupted writes (FR-101, NFR-020) -------------------------------------------------------------------------------

describe("writes that are interrupted", function()
  it("FR-101: NFR-020 a peer saving in a loop and SIGKILLed 30 times after a seeded 20 to 250 ms leaves the old or the new document, never a mix, and this session's next save lands at once", function()
    local w = start()
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "mine")
    wait_for("my draft stored", function()
      return cw.draft(w, "mine") ~= nil
    end)
    local file = cw.review_file(w)
    local wt = second_worktree(w)
    local crash = { line_draft(w, "crash-a", 50, "gen 0"), line_draft(w, "crash-b", 51, "gen 0") }
    math.randomseed(tonumber(vim.env.LOOKOUT_SEED) or 20261211)

    ---Both crash drafts at one generation (0: neither stored yet); raises on a mix.
    local function generation(doc, i)
      local gens = {}
      for k, id in ipairs({ "crash-a", "crash-b" }) do
        local item = doc.drafts[id]
        if item == nil then
          gens[k] = 0
        else
          truthy(item.deleted == false, ("kill %d: %s is live"):format(i, id))
          gens[k] = tonumber(item.value.body:match("^gen (%d+)$"))
        end
      end
      if gens[1] ~= gens[2] then
        error(("kill %d: a mixed document, crash-a at generation %s and crash-b at %s"):format(i, gens[1], gens[2]), 2)
      end
      return gens[1]
    end

    local function viewed_on_disk(path)
      local item = read_doc(file).viewed[path]
      return item ~= nil and item.deleted == false
    end

    local on_disk, viewed = 0, false
    for i = 1, 30 do
      local p = store_peer(w, wt)
      p:send({ op = "loop", drafts = crash, from = on_disk })
      p:wait("looping")
      settle(math.random(20, 250))
      p:kill()
      local saved = p:events("saved")
      local reported = #saved > 0 and saved[#saved].gen or on_disk

      local doc = read_doc(file)
      local gen = generation(doc, i)
      truthy(gen == reported or gen == reported + 1, ("kill %d: generation %d on disk, the peer had reported %d: neither the old nor the new document"):format(i, gen, reported))
      live_draft_item(doc, "mine")
      on_disk = gen

      focus_gained()
      wait_for(("kill %d: the review shows generation %d"):format(i, gen), function()
        local block = pending_block(tab)
        return contains(block, "  src/auth.lua:40  mine")
          and (gen == 0 or contains(block, "  src/auth.lua:50  gen " .. gen) and contains(block, "  src/auth.lua:51  gen " .. gen))
      end)

      viewed = not viewed
      rw.focus_file("src/user.lua")
      local t0 = now_ms()
      press("<Space>")
      local landed = when(function()
        return viewed_on_disk("src/user.lua") == viewed
      end)
      truthy(landed, ("kill %d: this session's next save never landed"):format(i))
      truthy(landed - t0 < LOCK_WAIT_MS, ("kill %d: the next save took %.0f ms: the lock was not free at once"):format(i, landed - t0))
    end
    eq({}, local_failed(), "no save failed")
    truthy(vim.uv.fs_stat(file .. ".lock"), "the lock file is kept")
  end)

  it("FR-101: a lock file nobody holds is saved through at once, and an orphan .tmp a killed writer left is ignored", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "the stored draft")
    wait_for("the draft stored", function()
      return cw.draft(w, "the stored draft") ~= nil
    end)
    local file = cw.review_file(w)
    local tmp = file .. ".99999.deadbeef.tmp"

    restart(w, {
      between = function()
        if not vim.uv.fs_stat(file .. ".lock") then
          write_bytes(file .. ".lock", "")
        end
        local doc = read_doc(file)
        local _, item = live_draft_item(doc, "the stored draft")
        item.value.body = "from an orphan tmp"
        write_bytes(tmp, vim.json.encode(doc))
      end,
    })
    local tab = open_review()
    wait_eq("the stored document, not the orphan", { "Pending  1 draft", "  src/auth.lua:40  the stored draft" }, function()
      return pending_block(tab)
    end)

    open_file(AUTH, HEAD)
    local t0 = draft_at(45, "saved through")
    local landed = when(function()
      return cw.draft(w, "saved through") ~= nil
    end)
    truthy(landed, "the save landed")
    truthy(landed - t0 < LOCK_WAIT_MS, ("the save took %.0f ms: a lock file with no holder is locked at once"):format(landed - t0))
    truthy(cw.draft(w, "the stored draft"), "the stored draft kept")
    eq(nil, cw.draft(w, "from an orphan tmp"), "the orphan's content never stored")
    eq({}, local_failed(), "no save failed")
  end)

  it("FR-101: while the peer holds the lock a save waits 2 s, reports local_failed and keeps the draft; after release the next save lands and the lock file remains", function()
    local w = start()
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "before the lock")
    wait_for("the draft stored", function()
      return cw.draft(w, "before the lock") ~= nil
    end)
    local file = cw.review_file(w)
    local stored = read_bytes(file)
    local p = peer.start()
    p:hold(file .. ".lock")
    wait_for("the peer holding the lock", function()
      return p:holding()
    end)

    local t0 = draft_at(45, "while locked")
    local failed_at = when(function()
      return #local_failed() > 0
    end, LOCK_WAIT_MS + 1000 + WAIT)
    truthy(failed_at, "a local_failed line; messages: " .. vim.inspect(world.notifications()))
    truthy(failed_at - t0 >= LOCK_WAIT_MS - 100, ("local_failed after %.0f ms: the save gave up before the 2 s lock wait"):format(failed_at - t0))
    eq(1, #local_failed(), "one local_failed line")
    eq(stored, read_bytes(file), "the file is unchanged")
    wait_for("the draft kept in this session", function()
      return contains(pending_block(tab), "  src/auth.lua:45  while locked")
    end)

    p:release()
    wait_for("the peer releasing the lock", function()
      return p:released()
    end)
    rw.focus(assert((rw.pane())), 45)
    press("c")
    eq({ "while locked" }, rw.buf_lines(composer()), "the composer resumes the kept text")
    write()
    close_composer()
    wait_for("the next save to land", function()
      return cw.draft(w, "while locked") ~= nil
    end)
    truthy(cw.draft(w, "before the lock"), "the earlier draft kept")
    truthy(vim.uv.fs_stat(file .. ".lock"), "the lock file still exists")
  end)

  it("FR-101: a review file that is not JSON opens read-only, and a save reports local_failed naming the file and leaves it as it was", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "lost to a bad write")
    wait_for("the draft stored", function()
      return cw.draft(w, "lost to a bad write") ~= nil
    end)
    local file = cw.review_file(w)
    local name = vim.fs.basename(file)

    restart(w, {
      between = function()
        write_bytes(file, NOT_JSON)
      end,
    })
    local tab = open_review()
    wait_eq("an empty document", { "Pending  0 drafts" }, function()
      return pending_block(tab)
    end)
    wait_for("one line naming the unreadable file", function()
      return #messages_matching(function(m)
        return m:find(name, 1, true) ~= nil
      end) == 1
    end)

    open_file(AUTH, HEAD)
    local before = #local_failed()
    draft_at(45, "not written")
    wait_for("the save's local_failed line naming the file", function()
      local lines = local_failed()
      return #lines > before and lines[#lines]:find(name, 1, true) ~= nil
    end, LOCK_WAIT_MS + WAIT)
    settle(200)
    eq(NOT_JSON, read_bytes(file), "the file is left byte for byte")
  end)
end)

-- Corrupt items and newer files (FR-100, AD-26) ------------------------------------------------------------------------

describe("state another writer left", function()
  it("FR-100: a stored draft with a non-hex commit is dropped and logged while the well-formed draft opens", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "well formed")
    wait_for("the draft stored", function()
      return cw.draft(w, "well formed") ~= nil
    end)
    local file = cw.review_file(w)

    restart(w, {
      between = function()
        local doc = read_doc(file)
        local _, item = live_draft_item(doc, "well formed")
        local bad = vim.deepcopy(item)
        bad.rev = "rev-of-a-bad-draft"
        bad.value = vim.tbl_extend("force", item.value, {
          id = "lookout-bad-draft",
          commit = "not-a-sha",
          line = 45,
          snapshot = { HEAD[45] },
          body = "a bad commit",
        })
        doc.drafts["lookout-bad-draft"] = bad
        write_bytes(file, vim.json.encode(doc))
      end,
    })
    local tab = open_review()
    wait_eq("only the well-formed draft", { "Pending  1 draft", "  src/auth.lua:40  well formed" }, function()
      return pending_block(tab)
    end)

    vim.api.nvim_cmd({ cmd = "Lookout", args = { "log" } }, {})
    wait_for("the log listing the dropped draft", function()
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(b) and rw.is_safe(b) and contains(rw.buf_lines(b), "lookout-bad-draft") then
          return true
        end
      end
      return false
    end)
  end)

  it("FR-100: a review file of a newer schema opens read-only with its drafts, and a save reports local_failed and leaves it as it was", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "from a later lookout")
    wait_for("the draft stored", function()
      return cw.draft(w, "from a later lookout") ~= nil
    end)
    local file = cw.review_file(w)
    local newer

    restart(w, {
      between = function()
        local doc = read_doc(file)
        doc.schema = 2
        newer = vim.json.encode(doc)
        write_bytes(file, newer)
      end,
    })
    local tab = open_review()
    wait_eq("the newer file's draft shown", { "Pending  1 draft", "  src/auth.lua:40  from a later lookout" }, function()
      return pending_block(tab)
    end)

    open_file(AUTH, HEAD)
    local before = #local_failed()
    draft_at(45, "not written")
    wait_for("the save's local_failed line", function()
      return #local_failed() > before
    end, LOCK_WAIT_MS + WAIT)
    settle(200)
    eq(newer, read_bytes(file), "the file is left byte for byte")
  end)
end)

-- Two sessions (FR-100, NFR-023, SC-004) ---------------------------------------------------------------------------------

describe("two sessions saving one review", function()
  it("FR-100: NFR-023 SC-004 this session and a peer in a second worktree save different drafts at once: both kept, neither waits for the lock, all present after a restart", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "mine 0")
    wait_for("the review file", function()
      return cw.draft(w, "mine 0") ~= nil
    end)
    local wt = second_worktree(w)
    local p = store_peer(w, wt)
    p:send({ op = "load" })
    p:wait("loaded")

    local expected = { "  src/auth.lua:40  mine 0" }
    for round = 1, 5 do
      local mine, theirs = "mine " .. round, "theirs " .. round
      rw.focus(assert((rw.pane())), 40 + round)
      press("c")
      composer()
      type_text(mine)
      p:send({ op = "put", drafts = { line_draft(w, "peer-" .. round, 50 + round, theirs) } })
      local t0 = now_ms()
      write()
      local landed = when(function()
        return cw.draft(w, mine) ~= nil
      end)
      close_composer()
      local saved = p:wait("saved", round, LOCK_WAIT_MS + WAIT)
      truthy(landed, ("round %d: my save landed"):format(round))
      truthy(landed - t0 < LOCK_WAIT_MS, ("round %d: my save took %.0f ms"):format(round, landed - t0))
      truthy(saved.ms < LOCK_WAIT_MS, ("round %d: the peer's save took %.0f ms"):format(round, saved.ms))
      truthy(cw.draft(w, theirs), ("round %d: the peer's draft kept"):format(round))
      expected[#expected + 1] = ("  src/auth.lua:%d  %s"):format(40 + round, mine)
      expected[#expected + 1] = ("  src/auth.lua:%d  %s"):format(50 + round, theirs)
    end
    eq({}, local_failed(), "no save failed")
    eq(11, #cw.drafts(w), "every draft on disk")

    restart(w, { at = wt })
    local tab = open_review()
    table.sort(expected)
    wait_eq("every draft of both sessions in the second worktree", { header = "Pending  11 drafts", entries = expected }, function()
      return pending_set(tab)
    end)
  end)

  ---This session's draft D on line 40 ("original"), loaded by a store peer in a second worktree, then
  ---edited here ("mine") and there ("theirs", the later save): both edits start from the same stored D.
  ---Answers the review's tab.
  local function contested(w)
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "original")
    wait_for("D stored", function()
      return cw.draft(w, "original") ~= nil
    end)
    local d = assert(cw.draft(w, "original"))
    local p = store_peer(w, second_worktree(w))
    p:send({ op = "load" })
    p:wait("loaded")
    draft_at(40, "mine")
    wait_for("my edit of D stored", function()
      return cw.draft(w, "mine") ~= nil
    end)
    p:send({ op = "put", drafts = { vim.tbl_extend("force", d, { body = "theirs" }) } })
    p:wait("saved")
    eq("theirs", assert(cw.drafts(w)[1]).body, "the peer's later save holds D")
    return tab
  end

  ---After the one line: a further FocusGained, R and save add no second line.
  local function no_second_line(w, tab)
    focus_gained()
    settle(300)
    rw.focus_panel("^#142")
    press("R")
    settle(300)
    open_file(AUTH, HEAD)
    draft_at(50, "one more")
    wait_for("the further save stored", function()
      return cw.draft(w, "one more") ~= nil
    end)
    settle(300)
    eq({ LOST_D }, lost_d(), "one line, whatever follows")
    truthy(contains(pending_block(tab), "  src/auth.lua:40  theirs"), "the peer's text stays")
  end

  it("FR-100: NFR-023 the peer's later save of my draft wins, and the load after a restart says so once", function()
    local w = start()
    contested(w)
    restart(w)
    local tab = open_review()
    wait_for("the peer's text in the panel", function()
      return contains(pending_block(tab), "  src/auth.lua:40  theirs")
    end)
    wait_eq("one line naming D", { LOST_D }, lost_d)
    no_second_line(w, tab)
  end)

  it("FR-100: NFR-023 the peer's later save of my draft wins, and my next save of another draft says so once", function()
    local w = start()
    local tab = contested(w)
    draft_at(45, "E")
    wait_for("E stored", function()
      return cw.draft(w, "E") ~= nil
    end)
    wait_eq("one line naming D", { LOST_D }, lost_d)
    truthy(cw.draft(w, "theirs"), "the peer's D on disk beside E")
    eq(nil, cw.draft(w, "mine"), "my edit of D replaced")
    no_second_line(w, tab)
  end)

  it("FR-100: NFR-023 the peer's later save of my draft wins, and FocusGained shows its text in the panel and sign and says so once", function()
    local w = start()
    local tab = contested(w)
    focus_gained()
    wait_for("the peer's text in the panel", function()
      return contains(pending_block(tab), "  src/auth.lua:40  theirs")
    end)
    wait_eq("one line naming D", { LOST_D }, lost_d)
    local _, buf = rw.pane(tab)
    truthy(vim.tbl_contains(cw.sign_lines(assert(buf), "LookoutThreadPending"), 40), "D's sign stays on line 40")
    no_second_line(w, tab)
  end)

  it("FR-100: NFR-023 the peer's later save of my draft wins, and R shows its text and says so once", function()
    local w = start()
    local tab = contested(w)
    rw.focus_panel("^#142")
    press("R")
    wait_for("the peer's text in the panel", function()
      return contains(pending_block(tab), "  src/auth.lua:40  theirs")
    end)
    wait_eq("one line naming D", { LOST_D }, lost_d)
    no_second_line(w, tab)
  end)

  it("FR-100: NFR-023 when my save of the draft is the later one I get no message and the peer gets one on its next re-read", function()
    local w = start()
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "original")
    wait_for("D stored", function()
      return cw.draft(w, "original") ~= nil
    end)
    local d = assert(cw.draft(w, "original"))
    local p = store_peer(w, second_worktree(w))
    p:send({ op = "load" })
    p:wait("loaded")
    p:send({ op = "put", drafts = { vim.tbl_extend("force", d, { body = "theirs" }) } })
    p:wait("saved")

    draft_at(40, "mine, later") -- no re-read here: this edit starts from the same stored D
    wait_for("my later save holding D", function()
      return cw.draft(w, "mine, later") ~= nil and cw.draft(w, "theirs") == nil
    end)
    wait_for("my text in the panel", function()
      return contains(pending_block(tab), "  src/auth.lua:40  mine, later")
    end)
    settle(300)
    eq({}, messages_matching(function(m)
      return m:find("later save in another session", 1, true) ~= nil
    end), "no lost-edit line here")

    p:send({ op = "load" })
    p:wait("loaded", 2)
    eq({ LOST_D }, p:wait("lost").lines, "the peer is told once")
    p:send({ op = "load" })
    p:wait("loaded", 3)
    eq(1, #p:events("lost"), "and only once")
  end)
end)
