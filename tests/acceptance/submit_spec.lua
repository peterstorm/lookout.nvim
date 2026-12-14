-- CT-7 acceptance: submission exactly once. The submit view and its events, drafts GitHub cannot place
-- going into the body, GitHub's rejection, unknown outcomes (a timeout, a lost connection, restarts) and
-- their reconciliation inside and after the settle window, two sessions racing over one review, and the
-- dispatches returning at once (AS-047 to AS-052; FR-054 to FR-057, FR-102; NFR-001, NFR-013, NFR-022).
-- Production path only (AD-15): the real `setup` (lua/lookout/init.lua), `:Review` through Neovim's
-- command dispatcher, `s` and the submit view's keys through Neovim's input with mappings applied, the
-- composer for drafts, vim.wait for the event loop and the submit timeout, and the stand-in gh; observed
-- on the panel, the submit view, the captured vim.notify, the review file on disk and the stand-in gh's
-- call log and server state.
--
-- The surface these tests read is declared in lua/lookout/types/submit.lua ("On screen: the submit view",
-- "The GitHub boundary") and lua/lookout/types/comments.lua (the panel's Pending section, the composer);
-- support/review_world.lua documents the repository. Drafts are written through the composer on #142's
-- head file of src/auth.lua: lines 32 and 45 lie in hunks of the PR's -U3 diff (head lines 29-35 and
-- 44-50) and go inline; line 10 (and 10-11) lies outside every hunk and goes into the review body.
--
-- The stand-in gh is GitHub's server here: every addPullRequestReview that "reaches GitHub" appends the
-- review it creates to the server-state list `reviews` (before its delay and exit, so a timed-out or
-- lost request still lands), and LookoutMyReviews answers that list. The clock is the world's os.time
-- stand-in, set near the real time so that GitHub's submittedAt (the stand-in's real clock) falls inside
-- the 5-minute skew match allows.
--
-- The second session (AD-5's two-session cases) is this file run as `nvim --headless -l
-- tests/acceptance/submit_spec.lua` by Peer.start below: a second Neovim with lookout's real `setup`,
-- sharing the repository, its review file and the stand-in gh's server state. It reads one JSON command
-- per line from a commands file and answers one JSON event per line in an events file; the spec side
-- polls the events with vim.wait, and an after-each check kills every peer a testcase left running.

local SCRIPT = debug.getinfo(1, "S").source:sub(2)
local ROOT = vim.fs.normalize(vim.fn.fnamemodify(SCRIPT, ":p:h:h:h"))
local PEER = _G.describe == nil -- run with `nvim -l` (no runner globals): this process is the peer

if PEER then
  package.path = table.concat({ ROOT .. "/lua/?.lua", ROOT .. "/lua/?/init.lua", ROOT .. "/tests/?.lua", package.path }, ";")
  vim.opt.rtp:prepend(ROOT)
  vim.cmd("filetype on")
  ---tests/run.lua's fixture(): the worlds read fixtures when required.
  function _G.fixture(name)
    local fd = assert(io.open(ROOT .. "/tests/fixtures/" .. name, "rb"), "no fixture " .. name)
    local text = fd:read("*a")
    fd:close()
    return vim.json.decode(text)
  end
  ---support.world registers its per-testcase cleanup (restart, the SC-002 check, reset) with the runner
  ---and refuses to load without one. The peer runs no testcase: the parent's runner owns that cleanup and
  ---check for the world both share, so here the registration is accepted and never run.
  function _G.after_each_check()
    return function() end
  end
end

local world = require("support.world")
local gh = require("support.gh")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")

local WAIT = PEER and world.WAIT_MS * 4 or world.WAIT_MS
local PEER_WAIT = world.WAIT_MS * 4 -- one peer command
local PEER_START_MS = world.WAIT_MS * 10 -- a peer Neovim starting, setting up and opening #142
local PR = rw.PR
local AUTH = "src/auth.lua"
local HEAD = rw.lines("head", AUTH)
local OPS = { submit = "LookoutAddPullRequestReview", my_reviews = "LookoutMyReviews" }
local FIXTURE = "graphql/submit/my_reviews.json"
local REVIEWS = "reviews" -- the stand-in's server-state list of reviews that reached GitHub
local EVENTS = { "COMMENT", "APPROVE", "REQUEST_CHANGES" }
local LABEL = { COMMENT = "Comment", APPROVE = "Approve", REQUEST_CHANGES = "Request changes" }
local GH_STATE = { COMMENT = "COMMENTED", APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED" }
local SUBMIT_MS = 2500
local TIMEOUTS = { submit_ms = SUBMIT_MS }
local WINDOW = math.ceil(SUBMIT_MS / 1000) + 30 -- settle_until - started_at (AD-5)
local LATE_MS = 3500 -- an answer past submit_ms
local DELAY_MS = 1000 -- a slow answer inside it
local SLOW_MS = 1500 -- a slower answer inside it, long enough to edit a draft during the send
local BODY = "Overall this reads well."
-- NFR-001's limits, 50 ms for a dispatch to return and 100 ms for the longest wait of a 10 ms timer, hold
-- on an idle editor; a loaded host stretches every dispatch and tick without any lookout regression. The
-- slack scales with the wait budget the environment declares (world.WAIT_MS against its 1500 ms default:
-- CI's LOOKOUT_WAIT_MS=5000 gives 167 and 333 ms) and is capped at a quarter and a half of DELAY_MS, the
-- stand-in's answer time. A dispatch that waits for gh synchronously takes at least DELAY_MS, so it fails
-- under any budget: the cases still tell blocking from non-blocking.
local LOAD = math.max(1, world.WAIT_MS / 1500)
local RETURN_MS = math.min(50 * LOAD, DELAY_MS / 4)
local GAP_MS = math.min(100 * LOAD, DELAY_MS / 2)

---The three drafts most cases start from: 32 and 45 go inline, 10 into the body.
local DRAFTS = {
  { line = 10, body = "draft at 10" },
  { line = 32, body = "draft at 32" },
  { line = 45, body = "draft at 45" },
}
local INLINE = 2

-- The seams (AD-15), shared by both sessions ------------------------------------------------------------------

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---The real setup (lua/lookout/init.lua) with this world's repository and CT-7's submit timeout.
local function setup_opts(w, extra)
  return w:setup_opts(vim.tbl_deep_extend("force", { timeouts = TIMEOUTS }, extra or {}))
end

local function setup(w, extra)
  require("lookout").setup(setup_opts(w, extra))
end

---The event loop until `pred` answers a value (returned), or the testcase fails naming `what`.
local function wait_for(what, pred, ms)
  local got
  vim.wait(ms or WAIT, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 10)
  if got == nil or got == false then
    error(("timed out after %d ms waiting for %s"):format(ms or WAIT, what), 2)
  end
  return got
end

local function wait_eq(what, expected, get, ms)
  vim.wait(ms or WAIT, function()
    return vim.deep_equal(expected, get())
  end, 10)
  eq(expected, get(), what)
end

---Runs the event loop for `ms` (to let anything that should not happen happen).
local function settle(ms)
  vim.wait(ms or 300, function()
    return false
  end, 10)
end

local function messages()
  return vim.tbl_map(function(n)
    return n.msg
  end, world.notifications())
end

-- The review tab -------------------------------------------------------------------------------------------------

---Polled from right after `:Review`, before the tab exists: no panel yet is "not ready".
local function panel_ready()
  return rw.panel() ~= nil and rw.section(rw.panel_lines(), "Files") ~= nil
end

---`:Review 142`; waits for its panel and answers the review's tab.
local function open_review()
  review(tostring(PR))
  wait_for("the review panel of #142", panel_ready)
  return vim.api.nvim_get_current_tabpage()
end

---The panel's Pending section: its header and entries; nil while the panel has none.
local function pending(tab)
  if rw.panel(tab) == nil then
    return nil
  end
  local lines = rw.panel_lines(tab)
  local first = rw.section(lines, "Pending")
  if first == nil then
    return nil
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

local function pending_header(tab)
  local block = pending(tab)
  return block and block[1]
end

local function drafts_header(n)
  return ("Pending  %d draft%s"):format(n, n == 1 and "" or "s")
end

---<CR> on a file's panel line; waits until the pane shows it with `lines`.
local function open_file(path, lines)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path) and vim.deep_equal(lines, rw.buf_lines(buf))
  end)
end

---Replaces the current buffer's text, as typed, ending in normal mode.
local function type_text(text)
  press("<Esc>ggcG" .. text .. "<Esc>")
end

---c (or V…c on a range) on the file pane's line, the text typed, :w, the composer closed.
---@param d { line: integer, last: integer?, body: string }
local function draft_at(d)
  rw.focus(assert(rw.pane(), "no file pane"), d.line)
  if d.last then
    vim.cmd("normal! zR") -- the unchanged runs' folds (FR-033) open, so each j moves one line
  end
  press(d.last and ("V" .. ("j"):rep(d.last - d.line) .. "c") or "c")
  wait_for("the composer float", function()
    return rw.in_float() and cw.editing() ~= nil
  end)
  type_text(d.body)
  vim.api.nvim_cmd({ cmd = "write" }, {})
  if rw.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

---Focuses the panel's first line and presses `s`.
local function press_s()
  rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
  press("s")
end

-- The submit view (types/submit.lua, "On screen: the submit view") -------------------------------------------------

---@class submit.View
---@field summary { win: integer, buf: integer }   the read-only float holding the "Event: " line
---@field editor { win: integer, buf: integer }    the body editor (acwrite)

---The current tab's submit view, or nil while it is not open.
---@return submit.View?
local function submit_view()
  local summary, editor
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if rw.is_safe(buf) then
      if vim.bo[buf].buftype == "acwrite" then
        editor = editor or { win = win, buf = buf }
      elseif vim.api.nvim_win_get_config(win).relative ~= "" and rw.find(rw.buf_lines(buf), "^Event: ") then
        summary = summary or { win = win, buf = buf }
      end
    end
  end
  return summary and editor and { summary = summary, editor = editor } or nil
end

---`s` in the panel; waits for the submit view.
---@return submit.View
local function open_submit()
  press_s()
  return wait_for("the submit view (a lookout float with an Event: line, and the body editor)", submit_view)
end

---The offered event labels in order and the chosen one, from the summary's "Event: " line.
---@param view submit.View
---@return { labels: string[], chosen: string? }
local function events_of(view)
  local lines = rw.buf_lines(view.summary.buf)
  local line = lines[assert(rw.find(lines, "^Event: "), "no Event: line")]
  local out = { labels = {} }
  for part in vim.gsplit(line:sub(#"Event: " + 1), "  ", { plain = true }) do
    local chosen = part:match("^%[(.+)%]$")
    out.labels[#out.labels + 1] = chosen or part
    out.chosen = chosen or out.chosen
  end
  return out
end

---A summary section ("Inline", "Into the body"): its count, its entry lines and their quoted code.
---@param view submit.View
---@param name string
---@return { count: integer, entries: string[], quoted: string[] }?
local function section(view, name)
  local lines = rw.buf_lines(view.summary.buf)
  for i, line in ipairs(lines) do
    local n = line:match("^" .. vim.pesc(name) .. "  (%d+)$")
    if n then
      local out = { count = tonumber(n), entries = {}, quoted = {} }
      for j = i + 1, #lines do
        if vim.startswith(lines[j], "    > ") then
          out.quoted[#out.quoted + 1] = lines[j]:sub(#"    > " + 1)
        elseif vim.startswith(lines[j], "  ") then
          out.entries[#out.entries + 1] = lines[j]
        else
          break
        end
      end
      return out
    end
  end
  return nil
end

---Types the review body into the view's editor.
local function type_body(view, text)
  vim.api.nvim_set_current_win(view.editor.win)
  press('gg"_dGi' .. text .. "<Esc>")
end

---<Tab> (keys.views.submit.next_event) in the body editor.
local function next_event(view)
  vim.api.nvim_set_current_win(view.editor.win)
  press("<Tab>")
end

---<C-s> (keys.views.submit.confirm) in the body editor.
local function confirm(view)
  vim.api.nvim_set_current_win(view.editor.win)
  press("<C-s>")
end

-- The peer process --------------------------------------------------------------------------------------------------

local function run_peer()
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
      open_review()
    end,
    open_file = function()
      open_file(AUTH, HEAD)
    end,
    open_submit = function(c)
      type_body(open_submit(), c.body)
    end,
    confirm = function()
      confirm(assert(submit_view(), "no submit view is open"))
    end,
    press_s = function()
      press_s()
    end,
    edit_draft = function(c)
      draft_at({ line = c.line, body = c.body })
    end,
    state = function()
      return { pending = pending_header() or vim.NIL, notifications = messages() }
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

if PEER then
  run_peer()
  return
end

-- The peer, spec side -------------------------------------------------------------------------------------------------

local function write_file(path, text, mode)
  local fd = assert(io.open(path, mode or "wb"), "cannot write " .. path)
  fd:write(text)
  fd:close()
end

---@class submit.Peer
---@field proc vim.SystemObj
---@field commands string
---@field events_path string
---@field seq integer
---@field stderr string[]
local Peer = {}
Peer.__index = Peer

local running = {} ---@type table<submit.Peer, true>

---Every event the peer has answered, in order: whole lines only (one being written is read next time).
---@return table[]
function Peer:events()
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
function Peer:send(op, args)
  self.seq = self.seq + 1
  write_file(self.commands, vim.json.encode(vim.tbl_extend("force", args or {}, { op = op, seq = self.seq })) .. "\n", "ab")
  return self.seq
end

---Waits for the peer's answer to command `seq`; raises on its error, its exit or a timeout.
---@return any value
function Peer:await(seq, what, ms)
  local found
  vim.wait(ms or PEER_WAIT, function()
    for _, e in ipairs(self:events()) do
      if e.seq == seq then
        found = e
        return true
      end
    end
    return self.proc:is_closing()
  end, 10)
  if found == nil then
    error(("peer: %s: %s; its stderr: %s"):format(what, self.proc:is_closing() and "it exited" or "timed out", table.concat(self.stderr)), 2)
  elseif found.event == "error" then
    error(("peer: %s: %s"):format(what, found.message), 2)
  end
  return found.value
end

---Sends a command and waits for its answer.
function Peer:call(op, args, ms)
  return self:await(self:send(op, args), op, ms)
end

---The peer's Pending header and every line it notified.
---@return { pending: string?, notifications: string[] }
function Peer:state()
  local s = self:call("state")
  return { pending = s.pending ~= vim.NIL and s.pending or nil, notifications = s.notifications or {} }
end

function Peer:stop()
  running[self] = nil
  if not self.proc:is_closing() then
    self.proc:kill("sigkill")
  end
end

---Starts a second Neovim in the world's repository (the same environment: HOME, PATH, the stand-in gh's
---scenario, log and server state), runs setup with `opts.setup` at clock `opts.at`, and opens #142.
---@param w review_world.World
---@param opts { at: integer?, setup: table? }?
---@return submit.Peer
function Peer.start(w, opts)
  opts = opts or {}
  local dir = world.tmpdir("submit-peer")
  local p = setmetatable({ commands = dir .. "/commands.jsonl", events_path = dir .. "/events.jsonl", seq = 0, stderr = {} }, Peer)
  write_file(p.commands, "")
  write_file(p.events_path, "")
  p.proc = vim.system({ vim.v.progpath, "--headless", "-l", SCRIPT }, {
    cwd = w.root,
    env = { LOOKOUT_SUBMIT_PEER_DIR = dir },
    stdin = true,
    stdout = false,
    stderr = function(_, data)
      if data then
        p.stderr[#p.stderr + 1] = data
      end
    end,
  })
  running[p] = true
  p:await(0, "the peer Neovim to start", PEER_START_MS)
  p:call("setup", { root = w.root, at = opts.at, opts = setup_opts(w, opts.setup) }, PEER_START_MS)
  p:call("review", nil, PEER_START_MS)
  return p
end

if _G.after_each_check then
  _G.after_each_check(function()
    for p in pairs(running) do
      p:stop()
    end
  end)
end

-- The stand-in gh as GitHub's server ------------------------------------------------------------------------------------

---The review GitHub holds once an addPullRequestReview of `event` with `inline` threads lands: its body
---and commit are the call's variables (types/submit.lua, "The GitHub boundary").
local function review_template(event, inline)
  local r = fixture(FIXTURE).review
  r.state = GH_STATE[event]
  r.comments.totalCount = inline
  return r
end

---How GitHub answers one addPullRequestReview.
---  posted    the review lands and GitHub answers it (after delay_ms: past submit_ms, a timeout)
---  rejected  GitHub refuses two threads (tests/fixtures/graphql/submit/my_reviews.json); nothing lands
---  lost      no answer: a non-zero exit with no JSON; the review lands only with `lands`
---@class submit.Answer
---@field kind "posted"|"rejected"|"lost"
---@field lands boolean?
---@field delay_ms integer?
---@field repeats boolean?

---The responses answering one call as `a` says: one per event, matched on the `event` variable.
---@param a submit.Answer
---@param inline integer
---@return table[]
local function submit_answer(a, inline)
  local out = {}
  for _, event in ipairs(EVENTS) do
    local r
    if a.kind == "posted" then
      local created = { data = { addPullRequestReview = { pullRequestReview = review_template(event, inline) } } }
      r = { stdout_state = { list = REVIEWS, template = created } }
    else
      local f = fixture(FIXTURE)[a.kind]
      r = { stdout = f.stdout, stderr = f.stderr, exit = f.exit }
    end
    if a.kind == "posted" or a.lands then
      r.append = { to = REVIEWS, value = review_template(event, inline) }
    end
    r.when = { event = event }
    r.delay_ms = a.delay_ms
    r.repeats = a.repeats
    out[#out + 1] = r
  end
  return out
end

---A LookoutMyReviews answer: the reviews that reached GitHub, read when the query starts.
---@param o { delay_ms: integer?, once: boolean? }?
local function mine(o)
  o = o or {}
  return { stdout_state = { list = REVIEWS, template = fixture(FIXTURE)[OPS.my_reviews] }, delay_ms = o.delay_ms, repeats = not o.once }
end

---@class submit.Serve
---@field submits submit.Answer[]?   addPullRequestReview's answers, in order (default: posted, repeating)
---@field my_reviews table[]?        LookoutMyReviews' responses (default: mine(), repeating)
---@field inline integer?            the inline threads a landed review counts (default INLINE)

---Points the stand-in at the comments world's scenario plus the submission's answers (a fresh call log
---and server state).
---@param w review_world.World
---@param s submit.Serve?
local function serve(w, s)
  s = s or {}
  local submits = {}
  for _, a in ipairs(s.submits or { { kind = "posted", repeats = true } }) do
    vim.list_extend(submits, submit_answer(a, s.inline or INLINE))
  end
  cw.serve(w, { review = { responses = { [OPS.submit] = submits, [OPS.my_reviews] = s.my_reviews or { mine() } } } })
end

---The submission operations logged after the first `before` calls, in order.
local function ops_since(before)
  local out = {}
  for i, c in ipairs(gh.calls()) do
    if i > before and (c.operationName == OPS.submit or c.operationName == OPS.my_reviews) then
      out[#out + 1] = c.operationName
    end
  end
  return out
end

---Every gh argv: GraphQL only as `api graphql --input -`, no value through -F/-f (AD-8). The log also
---holds `auth status` and `repo view --json parent`, which take no request body.
local function assert_gh_argv_clean()
  for _, c in ipairs(gh.calls()) do
    for _, a in ipairs(c.argv) do
      truthy(
        not vim.tbl_contains({ "-F", "-f", "--field", "--raw-field" }, a) and not a:find("^%-%-field=") and not a:find("^%-%-raw%-field="),
        "a gh argv passes a value as a field: " .. table.concat(c.argv, " ")
      )
    end
    if c.argv[1] == "api" and vim.tbl_contains(c.argv, "graphql") then
      truthy(gh.reads_stdin(c.argv), "a GraphQL call not reading its body from stdin: " .. table.concat(c.argv, " "))
    end
  end
end

-- The review file on disk: the live submission records (types/submit.lua's SubmissionRecord) ---------------------------

local records = cw.records

-- The world ---------------------------------------------------------------------------------------------------------------

---@class submit.Start: submit.Serve
---@field pr fun(pr: review_world.Pr)?   changes #142 before it is served (own, merged, closed)
---@field at integer?                    the clock from now on
---@field setup table?                   setup options over CT-7's timeouts

---A fresh comments world for #142 served with the submission's answers, entered, set up.
---@param opts submit.Start?
---@return review_world.World
local function start(opts)
  opts = opts or {}
  local w = cw.new()
  if opts.pr then
    opts.pr(w:pr())
  end
  serve(w, opts)
  if opts.at then
    world.set_time(opts.at)
  end
  w:enter()
  setup(w, opts.setup)
  return w
end

---A Neovim restart: only disk state and the stand-in gh's server state cross. The clock is `at` after it.
local function restart(w, at, extra)
  local env = { vim.env.LOOKOUT_FAKE_GH, vim.env.LOOKOUT_FAKE_GH_LOG, vim.env.LOOKOUT_FAKE_GH_STATE }
  world.restart()
  world.reset()
  vim.env.LOOKOUT_FAKE_GH, vim.env.LOOKOUT_FAKE_GH_LOG, vim.env.LOOKOUT_FAKE_GH_STATE = env[1], env[2], env[3]
  world.set_time(at)
  w:enter()
  setup(w, extra)
end

---Opens #142's review and writes `drafts` (default DRAFTS) through the composer; answers the tab.
local function seed_drafts(w, drafts)
  drafts = drafts or DRAFTS
  local tab = open_review()
  open_file(AUTH, HEAD)
  for _, d in ipairs(drafts) do
    draft_at(d)
  end
  wait_for(("%d drafts stored"):format(#drafts), function()
    return #cw.drafts(w) == #drafts
  end)
  wait_eq("the drafts pending", drafts_header(#drafts), function()
    return pending_header(tab)
  end)
  return tab
end

---A panel or view entry for a draft: "  <path>:<line>[-<last>]  <body>".
local function entry(d)
  return ("  %s:%d%s  %s"):format(AUTH, d.line, d.last and ("-" .. d.last) or "", d.body)
end

local function sorted(list)
  local out = vim.list_extend({}, list)
  table.sort(out)
  return out
end

---Each thread a submit call sends as "<path>:<side>:<line>:<body>", sorted.
local function threads_of(call)
  return sorted(vim.tbl_map(function(t)
    return ("%s:%s:%s:%s"):format(t.path, t.side, tostring(t.line), t.body)
  end, call.variables.threads or {}))
end

---result.describe of submit_unknown for #142, naming `retry_after` (nil: none).
local function unknown_line(retry_after)
  return require("lookout.core.result").describe({ kind = "submit_unknown", pr = PR, retry_after = retry_after })
end

---Waits for the submit_unknown line an unknown outcome shows (naming the window or not).
local function wait_unknown(at, ms)
  local accepted = { unknown_line(at + WINDOW), unknown_line(nil) }
  return wait_for("a submit_unknown line for #142", function()
    return vim.iter(messages()):find(function(m)
      return vim.tbl_contains(accepted, m)
    end)
  end, ms or (SUBMIT_MS + LATE_MS + WAIT))
end

---Opens the submit view of the seeded drafts, types BODY and confirms.
local function submit(body)
  local view = open_submit()
  type_body(view, body or BODY)
  confirm(view)
end

local function wall_ms()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1000 + usec / 1000
end

---A 10 ms repeating timer; `stop()` answers the largest gap between ticks in ms (NFR-001).
local function tick_monitor()
  local ticks = {}
  local timer = assert(vim.uv.new_timer())
  timer:start(0, 10, function()
    ticks[#ticks + 1] = vim.uv.hrtime() / 1e6
  end)
  return {
    stop = function()
      timer:stop()
      timer:close()
      local gap = 0
      for i = 2, #ticks do
        gap = math.max(gap, ticks[i] - ticks[i - 1])
      end
      return gap
    end,
  }
end

---Milliseconds one dispatch call took to return.
local function timed(fn)
  local t0 = vim.uv.hrtime()
  fn()
  return (vim.uv.hrtime() - t0) / 1e6
end

-- The submit view ----------------------------------------------------------------------------------------------------------

describe("the submit view", function()
  it("AS-047: s in the panel opens a submit view listing the 3 drafts, an empty body editor, and Comment, Approve and Request changes", function()
    local w = start()
    seed_drafts(w)
    local view = open_submit()
    eq(view.editor.win, vim.api.nvim_get_current_win(), "the body editor holds the cursor")
    eq({ "" }, rw.buf_lines(view.editor.buf), "the body editor starts empty")
    eq({ labels = { "Comment", "Approve", "Request changes" }, chosen = "Comment" }, events_of(view))
    wait_eq("the 3 drafts listed", sorted(vim.tbl_map(entry, DRAFTS)), function()
      local inline, body = section(view, "Inline"), section(view, "Into the body")
      return sorted(vim.list_extend(vim.list_extend({}, inline and inline.entries or {}), body and body.entries or {}))
    end)
    eq(0, #cw.calls(OPS.submit), "nothing sent before confirming")
  end)

  it("AS-047: <Tab> in the body editor walks Comment, Approve and Request changes and wraps", function()
    local w = start()
    seed_drafts(w)
    local view = open_submit()
    local seen = { events_of(view).chosen }
    for _ = 1, 3 do
      next_event(view)
      seen[#seen + 1] = events_of(view).chosen
    end
    eq({ "Comment", "Approve", "Request changes", "Comment" }, seen)
  end)

  for i, event in ipairs(EVENTS) do
    it(("FR-054: <Tab> %d time(s) then confirm posts one %s review carrying every draft and the body"):format(i - 1, event), function()
      local w = start()
      local tab = seed_drafts(w)
      local view = open_submit()
      type_body(view, BODY)
      for _ = 2, i do
        next_event(view)
      end
      eq(LABEL[event], events_of(view).chosen, "the chosen event")
      confirm(view)
      wait_eq("0 pending", drafts_header(0), function()
        return pending_header(tab)
      end, WAIT + DELAY_MS)
      settle()
      local sent = cw.calls(OPS.submit)
      eq(1, #sent, "one addPullRequestReview")
      local v = sent[1].variables
      eq(event, v.event)
      eq(w:pr().head, v.commitOID, "on the reviewed head")
      eq({ "src/auth.lua:RIGHT:32:draft at 32", "src/auth.lua:RIGHT:45:draft at 45" }, threads_of(sent[1]), "the inline drafts as threads")
      truthy(vim.startswith(v.body, BODY), "the body starts with the typed text: " .. v.body)
      truthy(v.body:find("draft at 10", 1, true), "the body-bound draft is in the body: " .. v.body)
      eq(1, #gh.list(REVIEWS), "one review on GitHub")
    end)
  end
end)

-- Approve and Request changes are not offered on my own, merged or closed PRs -------------------------------------------

---#142 as I wrote it, merged, or closed without merging.
local NOT_APPROVABLE = {
  {
    name = "a PR I authored",
    pr = function(pr)
      pr.author = rw.VIEWER
      pr.viewer_did_author = true
    end,
  },
  {
    name = "a merged PR",
    pr = function(pr)
      pr.state = "MERGED"
      pr.merged_by = "bob"
      pr.merged_at = pr.updated_at
    end,
  },
  {
    name = "a PR closed without merging",
    pr = function(pr)
      pr.state = "CLOSED"
      pr.closed_by = "alice"
      pr.closed_at = pr.updated_at
    end,
  },
}

describe("events on PRs that cannot be approved", function()
  for _, case in ipairs(NOT_APPROVABLE) do
    it(("AS-048: on %s the submit view offers Comment only"):format(case.name), function()
      start({ pr = case.pr })
      open_review()
      local view = open_submit()
      eq({ labels = { "Comment" }, chosen = "Comment" }, events_of(view))
      local text = table.concat(rw.buf_lines(view.summary.buf), "\n")
      truthy(not text:find("Approve", 1, true) and not text:find("Request changes", 1, true), "the view offers no other event:\n" .. text)
    end)
  end

  for _, case in ipairs(NOT_APPROVABLE) do
    it(("FR-055: on %s <Tab> keeps Comment and confirming posts a COMMENT review, never another event"):format(case.name), function()
      start({ pr = case.pr, inline = 0 })
      open_review()
      local view = open_submit()
      type_body(view, BODY)
      next_event(view)
      next_event(view)
      eq({ labels = { "Comment" }, chosen = "Comment" }, events_of(view))
      confirm(view)
      local call = wait_for("the addPullRequestReview call", function()
        return cw.calls(OPS.submit)[1]
      end)
      settle()
      eq(1, #cw.calls(OPS.submit), "one addPullRequestReview")
      eq("COMMENT", call.variables.event)
    end)
  end
end)

-- Drafts GitHub cannot place inline ------------------------------------------------------------------------------------------

describe("drafts outside the diff", function()
  it("AS-049: before confirming the view shows the draft outside the diff going into the body as path:line with its code quoted, and the posted body holds that text", function()
    local w = start()
    local tab = seed_drafts(w)
    local view = open_submit()
    wait_eq("the body-bound draft, quoted", { count = 1, entries = { entry(DRAFTS[1]) }, quoted = { HEAD[10] } }, function()
      return section(view, "Into the body")
    end)
    local inline = assert(section(view, "Inline"), "no Inline section")
    eq({ count = 2, entries = sorted({ entry(DRAFTS[2]), entry(DRAFTS[3]) }), quoted = {} }, { count = inline.count, entries = sorted(inline.entries), quoted = inline.quoted })
    type_body(view, BODY)
    confirm(view)
    local call = wait_for("the addPullRequestReview call", function()
      return cw.calls(OPS.submit)[1]
    end)
    local body = call.variables.body
    local at = body:find("src/auth.lua:10", 1, true)
    truthy(at, "the body names src/auth.lua:10:\n" .. body)
    local code = body:find(HEAD[10], at, true)
    truthy(code, "the body quotes line 10's code after its place:\n" .. body)
    truthy(body:find("draft at 10", at, true), "the body holds the draft's text:\n" .. body)
    for _, t in ipairs(call.variables.threads or {}) do
      truthy(t.line ~= 10 and t.body ~= "draft at 10", "line 10 sent as a thread: " .. vim.inspect(t))
    end
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
  end)

  it("FR-056: a range outside the diff goes into the body as path:first-last with every line quoted; every other draft goes inline, so none is lost", function()
    local drafts = { { line = 10, last = 11, body = "range at 10" }, { line = 45, body = "draft at 45" } }
    local w = start({ inline = 1 })
    local tab = seed_drafts(w, drafts)
    local view = open_submit()
    wait_eq("the body-bound range, quoted", { count = 1, entries = { entry(drafts[1]) }, quoted = { HEAD[10], HEAD[11] } }, function()
      return section(view, "Into the body")
    end)
    eq({ count = 1, entries = { entry(drafts[2]) }, quoted = {} }, section(view, "Inline"))
    type_body(view, BODY)
    confirm(view)
    local call = wait_for("the addPullRequestReview call", function()
      return cw.calls(OPS.submit)[1]
    end)
    eq({ "src/auth.lua:RIGHT:45:draft at 45" }, threads_of(call), "the one inline draft")
    local body = call.variables.body
    local at = body:find("src/auth.lua:10-11", 1, true)
    truthy(at, "the body names src/auth.lua:10-11:\n" .. body)
    local first = body:find(HEAD[10], at, true)
    truthy(first and body:find(HEAD[11], first, true), "the body quotes lines 10 and 11:\n" .. body)
    truthy(body:find("range at 10", at, true), "the body holds the range's text:\n" .. body)
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
    eq(0, #cw.drafts(w), "both drafts submitted")
  end)
end)

-- GitHub rejects --------------------------------------------------------------------------------------------------------------

describe("GitHub rejects the review", function()
  local REASONS = vim.tbl_map(function(e)
    return e.message
  end, fixture(FIXTURE).rejected.stdout.errors)

  ---The one line naming every rejected thread's reason, or nil.
  local function rejection_line()
    return vim.iter(messages()):find(function(m)
      return vim.iter(REASONS):all(function(r)
        return m:find(r, 1, true) ~= nil
      end)
    end)
  end

  it("AS-050: a rejection posts nothing, keeps every draft stored, and shows the reason of each rejected thread", function()
    local w = start({ submits = { { kind = "rejected", repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    wait_for("one line naming both threads' reasons", rejection_line)
    settle()
    eq(1, #vim.tbl_filter(function(m)
      return m:find(REASONS[1], 1, true) ~= nil
    end, messages()), "one line")
    eq(1, #cw.calls(OPS.submit), "one addPullRequestReview")
    eq(0, #gh.list(REVIEWS), "nothing on GitHub")
    eq(3, #cw.drafts(w), "every draft stored")
    eq(drafts_header(3), pending_header(tab), "every draft pending")
    eq(0, #records(w), "the record ends with the outcome")
  end)

  it("FR-054: after a rejection s opens the submit view again with every draft, without checking GitHub, and submitting again posts them all", function()
    local w = start({ submits = { { kind = "rejected" }, { kind = "posted", repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    wait_for("the rejection line", rejection_line)
    local before = #gh.calls()
    local view = open_submit()
    wait_eq("the 3 drafts listed again", 3, function()
      local inline, body = section(view, "Inline"), section(view, "Into the body")
      return (inline and inline.count or 0) + (body and body.count or 0)
    end)
    eq({}, ops_since(before), "s after a rejection queries nothing")
    type_body(view, BODY)
    confirm(view)
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
    eq({ OPS.submit }, ops_since(before))
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
  end)
end)

-- Success -----------------------------------------------------------------------------------------------------------------------

describe("a successful submission", function()
  it("AS-052: when GitHub confirms, the submitted drafts and the record are cleared and the panel shows 0 pending", function()
    local w = start()
    local tab = seed_drafts(w)
    submit()
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
    eq({}, pending(tab) and vim.list_slice(pending(tab), 2) or {}, "no pending entry")
    eq(0, #cw.drafts(w), "no draft stored")
    eq(0, #records(w), "no record stored")
    eq(1, #cw.calls(OPS.submit), "one addPullRequestReview")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
  end)

  it("FR-102: when the mutation starts, a record of what it sends is already stored; GitHub's answer clears it", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "posted", delay_ms = DELAY_MS, repeats = true } } })
    seed_drafts(w)
    local ids = sorted(vim.tbl_map(function(d)
      return d.id
    end, cw.drafts(w)))
    submit()
    local call = wait_for("the addPullRequestReview call", function()
      return cw.calls(OPS.submit)[1]
    end)
    local stored = records(w)
    eq(1, #stored, "one live record while the mutation runs")
    local r = stored[1]
    eq({
      login = rw.VIEWER,
      pr = PR,
      commit = w:pr().head,
      event = "COMMENT",
      body = call.variables.body,
      inline_count = INLINE,
      started_at = T,
      settle_until = T + WINDOW,
    }, {
      login = r.login,
      pr = r.pr,
      commit = r.commit,
      event = r.event,
      body = r.body,
      inline_count = r.inline_count,
      started_at = r.started_at,
      settle_until = r.settle_until,
    })
    eq(ids, sorted(vim.tbl_keys(r.draft_revs)), "the record names every sent draft")
    truthy(type(r.id) == "string" and r.id ~= "", "the record has an id")
    truthy(#r.fingerprint == 64 and r.fingerprint:match("^%x+$"), "a SHA-256 fingerprint: " .. r.fingerprint)
    wait_eq("the record cleared", 0, function()
      return #records(w)
    end, WAIT + DELAY_MS)
  end)

  it("FR-057: s while the submission is in flight opens nothing, queries nothing and sends nothing", function()
    local w = start({ submits = { { kind = "posted", delay_ms = DELAY_MS, repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    wait_for("the addPullRequestReview call", function()
      return cw.calls(OPS.submit)[1]
    end)
    local before = #gh.calls()
    press_s()
    settle(200)
    eq(nil, submit_view(), "no submit view")
    eq({}, ops_since(before), "nothing queried or sent")
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end, WAIT + DELAY_MS)
    eq(1, #cw.calls(OPS.submit), "one addPullRequestReview")
  end)
end)

-- Unknown outcomes ------------------------------------------------------------------------------------------------------------------

describe("an unknown outcome", function()
  it("FR-057: a submission unanswered past submit_ms keeps its drafts and its record and shows submit_unknown", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "lost", delay_ms = LATE_MS, repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    wait_unknown(T)
    eq(3, #cw.drafts(w), "every draft stored")
    eq(drafts_header(3), pending_header(tab), "every draft pending")
    local stored = records(w)
    eq(1, #stored, "the record stays live")
    eq(T + WINDOW, stored[1].settle_until)
    eq(0, #gh.list(REVIEWS), "nothing on GitHub")
  end)

  it("AS-051: after a timeout whose review reached GitHub, s first checks my reviews and marks the drafts submitted without posting", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "posted", delay_ms = LATE_MS }, { kind = "posted", repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    wait_unknown(T)
    world.set_time(T + 2)
    local before = #gh.calls()
    press_s()
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
    settle()
    eq({ OPS.my_reviews }, ops_since(before), "one check, nothing posted")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
    eq(0, #cw.drafts(w), "the drafts marked submitted")
    eq(0, #records(w), "the record cleared")
  end)

  it("AS-051: after a lost connection whose review reached GitHub, s inside the window marks the drafts submitted without posting", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "lost", lands = true }, { kind = "posted", repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    wait_for("the record of the lost submission", function()
      return #records(w) == 1 and #cw.calls(OPS.submit) == 1
    end)
    wait_unknown(T)
    world.set_time(T + 2)
    local before = #gh.calls()
    press_s()
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
    settle()
    eq({ OPS.my_reviews }, ops_since(before), "one check, nothing posted")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
    eq(0, #records(w), "the record cleared")
  end)

  it("AS-051: after a lost connection that never reached GitHub, s inside the window checks once, posts nothing and names settle_until; after it, s checks, then posts once", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "lost" }, { kind = "posted", repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    wait_unknown(T)
    local stored = records(w)
    eq(1, #stored, "the record stays live")
    eq({ started_at = T, settle_until = T + WINDOW }, { started_at = stored[1].started_at, settle_until = stored[1].settle_until })

    world.set_time(T + 2)
    local before, shown = #gh.calls(), #world.notifications()
    press_s()
    local line = unknown_line(T + WINDOW)
    wait_for("submit_unknown naming settle_until", function()
      return vim.tbl_contains(vim.list_slice(messages(), shown + 1), line)
    end)
    settle()
    eq({ OPS.my_reviews }, ops_since(before), "one check, nothing posted inside the window")
    eq(3, #cw.drafts(w), "the drafts kept")
    eq(drafts_header(3), pending_header(tab), "the drafts pending")
    eq(0, #gh.list(REVIEWS), "nothing on GitHub")

    world.set_time(T + WINDOW)
    before = #gh.calls()
    press_s()
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
    settle()
    eq({ OPS.my_reviews, OPS.submit }, ops_since(before), "a check, then one post")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
    eq(0, #records(w), "the record cleared")
    eq(0, #cw.drafts(w), "the drafts cleared")
  end)

  it("FR-102: a second session set up with a smaller submit_ms keeps the window the record was stored with", function()
    local T = os.time()
    local first_ms = 2500 -- settle_until = T + 3 + 30
    local w = start({ at = T, setup = { timeouts = { submit_ms = first_ms } }, submits = { { kind = "lost" }, { kind = "posted", repeats = true } } })
    seed_drafts(w)
    submit()
    wait_for("the record of the lost submission", function()
      local r = records(w)[1]
      return r and r.settle_until == T + 3 + 30
    end)

    restart(w, T + 31, { timeouts = { submit_ms = 100 } }) -- its own window would end at T + 1 + 30
    local tab = open_review()
    wait_eq("the drafts pending after the restart", drafts_header(3), function()
      return pending_header(tab)
    end)
    local before = #gh.calls()
    press_s()
    local line = unknown_line(T + 3 + 30)
    wait_for("submit_unknown naming the stored settle_until", function()
      return vim.tbl_contains(messages(), line)
    end)
    settle()
    eq({ OPS.my_reviews }, ops_since(before), "inside the stored window: a check, nothing posted")

    world.set_time(T + 3 + 30)
    before = #gh.calls()
    press_s()
    wait_eq("0 pending", drafts_header(0), function()
      return pending_header(tab)
    end)
    eq({ OPS.my_reviews, OPS.submit }, ops_since(before), "after it: a check, then one post")
  end)

  for _, landed in ipairs({ true, false }) do
    it(
      ("FR-057: a record older than the settle window survives two restarts; s then checks my reviews before any addPullRequestReview and GitHub ends with one review (the timed-out review %s GitHub)"):format(
        landed and "reached" or "never reached"
      ),
      function()
        local T = os.time()
        local w = start({
          at = T,
          submits = { { kind = landed and "posted" or "lost", delay_ms = LATE_MS }, { kind = "posted", repeats = true } },
        })
        seed_drafts(w)
        submit()
        wait_unknown(T)
        local tab
        for _ = 1, 2 do
          restart(w, T + 40)
          tab = open_review()
          wait_eq("the drafts pending after a restart", drafts_header(3), function()
            return pending_header(tab)
          end)
          eq(1, #records(w), "the record survives the restart")
        end
        vim.v.errmsg = ""
        local before = #gh.calls()
        press_s()
        wait_eq("0 pending", drafts_header(0), function()
          return pending_header(tab)
        end)
        settle()
        local ops = ops_since(before)
        eq(OPS.my_reviews, ops[1], "the check comes first: " .. table.concat(ops, ", "))
        eq(landed and { OPS.my_reviews } or { OPS.my_reviews, OPS.submit }, ops)
        eq(1, #gh.list(REVIEWS), "one review on GitHub")
        eq(0, #records(w), "the record cleared")
        eq("", vim.v.errmsg, "nothing raised")
      end
    )
  end
end)

-- Two sessions (AD-5) -----------------------------------------------------------------------------------------------------------------

describe("two sessions over one review", function()
  it("FR-057: both sessions confirming the same drafts at once post one review; the other sends nothing and shows submit_unknown naming when it may retry", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "posted", delay_ms = SLOW_MS, repeats = true } } })
    seed_drafts(w)
    local p = Peer.start(w, { at = T })
    p:call("open_submit", { body = "From the peer." })
    local view = open_submit()
    type_body(view, BODY)
    local seq = p:send("confirm")
    confirm(view)
    p:await(seq, "confirm")
    wait_for("the winner's drafts cleared", function()
      return #cw.drafts(w) == 0
    end, PEER_WAIT + SLOW_MS)
    settle(500)
    eq(1, #cw.calls(OPS.submit), "one addPullRequestReview")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
    local line = unknown_line(T + WINDOW)
    local here = vim.tbl_contains(messages(), line)
    local there = vim.tbl_contains(p:state().notifications, line)
    truthy(here ~= there, ("exactly one session shows %q (here: %s, the peer: %s)"):format(line, tostring(here), tostring(there)))
  end)

  it("FR-057: on a record past its window with no matching review, both sessions pressing s post one review", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "lost" }, { kind = "posted", delay_ms = 300, repeats = true } } })
    seed_drafts(w)
    submit()
    wait_unknown(T)
    world.set_time(T + 40)
    local p = Peer.start(w, { at = T + 40 })
    local before = #gh.calls()
    local seq = p:send("press_s")
    press_s()
    p:await(seq, "press_s")
    wait_for("the drafts cleared", function()
      return #cw.drafts(w) == 0
    end, PEER_WAIT)
    settle(1000)
    eq(1, #vim.tbl_filter(function(op)
      return op == OPS.submit
    end, ops_since(before)), "one addPullRequestReview after both presses")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
    eq(0, #records(w), "no record left")
  end)

  it("FR-057: a session whose my_reviews answer arrives after the other session replaced, posted and settled posts nothing and shows 0 pending", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "lost" } } })
    local tab = seed_drafts(w)
    submit()
    wait_unknown(T)
    -- From here GitHub answers this session's first check late (it reads the server state as the query
    -- starts, before the peer posts) and every later call at once.
    serve(w, { submits = { { kind = "posted", repeats = true } }, my_reviews = { mine({ delay_ms = LATE_MS, once = true }), mine() } })
    world.set_time(T + 40)
    local p = Peer.start(w, { at = T + 40 })
    eq(0, #cw.calls(OPS.my_reviews), "premise: opening the review queries no review of mine")
    press_s()
    wait_for("this session's check", function()
      return #cw.calls(OPS.my_reviews) == 1
    end)
    p:call("press_s")
    wait_for("the peer's review posted and settled", function()
      return #gh.list(REVIEWS) == 1 and #cw.drafts(w) == 0
    end, PEER_WAIT)
    wait_eq("0 pending here", drafts_header(0), function()
      return pending_header(tab)
    end, WAIT + LATE_MS)
    settle(500)
    eq(1, #cw.calls(OPS.submit), "only the peer posted")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
  end)

  it("FR-057: a tab opened before the other session's posted submission confirms the same drafts and posts nothing", function()
    local T = os.time()
    local w = start({ at = T })
    local tab = seed_drafts(w)
    local view = open_submit()
    type_body(view, "From a stale tab.")
    local p = Peer.start(w, { at = T })
    p:call("open_submit", { body = "From the peer." })
    p:call("confirm")
    wait_for("the peer's review posted and settled", function()
      return #gh.list(REVIEWS) == 1 and #cw.drafts(w) == 0
    end, PEER_WAIT)
    confirm(assert(submit_view(), "the stale tab's submit view is still open"))
    wait_eq("0 pending here", drafts_header(0), function()
      return pending_header(tab)
    end)
    settle(500)
    eq(1, #cw.calls(OPS.submit), "only the peer posted")
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
  end)

  it("AS-052: a draft edited here while its submission is in flight stays pending with the new text; the other sent drafts clear", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "posted", delay_ms = SLOW_MS, repeats = true } } })
    local tab = seed_drafts(w)
    submit()
    local call = wait_for("the addPullRequestReview call", function()
      return cw.calls(OPS.submit)[1]
    end)
    local edited = "draft at 45, edited during the send"
    draft_at({ line = 45, body = edited })
    wait_for("the edit stored", function()
      return cw.draft(w, edited) ~= nil
    end)
    truthy(wall_ms() < call.at_ms + SLOW_MS, "premise: the edit was stored before GitHub answered")
    wait_eq("the edited draft alone pending", { drafts_header(1), entry({ line = 45, body = edited }) }, function()
      return pending(tab)
    end, WAIT + SLOW_MS)
    eq({ edited }, vim.tbl_map(function(d)
      return d.body
    end, cw.drafts(w)), "only the edited draft stored")
    eq(0, #records(w), "the record cleared")
  end)

  it("AS-052: a draft edited in the other session while this session's submission is in flight stays pending with the new text", function()
    local T = os.time()
    local w = start({ at = T, submits = { { kind = "posted", delay_ms = SLOW_MS, repeats = true } } })
    local tab = seed_drafts(w)
    local p = Peer.start(w, { at = T })
    p:call("open_file")
    submit()
    local call = wait_for("the addPullRequestReview call", function()
      return cw.calls(OPS.submit)[1]
    end)
    local edited = "draft at 45, edited by the peer"
    p:call("edit_draft", { line = 45, body = edited })
    wait_for("the peer's edit stored", function()
      return cw.draft(w, edited) ~= nil
    end)
    truthy(wall_ms() < call.at_ms + SLOW_MS, "premise: the peer's edit was stored before GitHub answered")
    wait_eq("the peer's edited draft alone pending here", { drafts_header(1), entry({ line = 45, body = edited }) }, function()
      return pending(tab)
    end, WAIT + SLOW_MS)
    eq({ edited }, vim.tbl_map(function(d)
      return d.body
    end, cw.drafts(w)), "only the edited draft stored")
  end)
end)

-- Non-blocking (NFR-001) -----------------------------------------------------------------------------------------------------------------

describe("dispatches return at once", function()
  it("FR-054: NFR-001 s and the confirm key return within 50 ms while GitHub takes 1 s, and a 10 ms timer never waits over 100 ms (both scaled for a loaded host)", function()
    local w = start({ submits = { { kind = "posted", delay_ms = DELAY_MS, repeats = true } } })
    local tab = seed_drafts(w)
    local s_ms = timed(press_s)
    local view = wait_for("the submit view", submit_view)
    type_body(view, BODY)
    vim.api.nvim_set_current_win(view.editor.win)
    local monitor = tick_monitor()
    local ms = timed(function()
      press("<C-s>")
    end)
    local done = vim.wait(WAIT + DELAY_MS, function()
      return pending_header(tab) == drafts_header(0)
    end, 5)
    local gap = monitor.stop()
    truthy(s_ms <= RETURN_MS, ("s returned after %.1f ms (limit %.0f)"):format(s_ms, RETURN_MS))
    truthy(ms <= RETURN_MS, ("<C-s> returned after %.1f ms (limit %.0f)"):format(ms, RETURN_MS))
    truthy(done, "the submission completes once GitHub answers")
    truthy(gap <= GAP_MS, ("the longest gap between 10 ms timer ticks was %.1f ms (limit %.0f)"):format(gap, GAP_MS))
  end)

  it("FR-057: NFR-001 s after an unknown outcome returns within 50 ms while my_reviews takes 1 s, and a 10 ms timer never waits over 100 ms (both scaled for a loaded host)", function()
    local T = os.time()
    local w = start({
      at = T,
      submits = { { kind = "lost" }, { kind = "posted", repeats = true } },
      my_reviews = { mine({ delay_ms = DELAY_MS }) },
    })
    seed_drafts(w)
    submit()
    wait_unknown(T)
    world.set_time(T + 2)
    local shown = #world.notifications()
    local line = unknown_line(T + WINDOW)
    local monitor = tick_monitor()
    local ms = timed(press_s)
    local done = vim.wait(WAIT + DELAY_MS, function()
      return vim.tbl_contains(vim.list_slice(messages(), shown + 1), line)
    end, 5)
    local gap = monitor.stop()
    truthy(ms <= RETURN_MS, ("s returned after %.1f ms (limit %.0f)"):format(ms, RETURN_MS))
    truthy(done, "the check's outcome shows once GitHub answers")
    truthy(gap <= GAP_MS, ("the longest gap between 10 ms timer ticks was %.1f ms (limit %.0f)"):format(gap, GAP_MS))
  end)
end)

-- Encoding (AD-8) ----------------------------------------------------------------------------------------------------------------------------

---User-typed texts a value-coercing encoder would turn into a file read, a boolean, a number or null.
local ENCODING_CASES = { "@/etc/hostname", "true", "123", "null" }

describe("what reaches gh", function()
  for _, text in ipairs(ENCODING_CASES) do
    it(("FR-054: a review body and a draft typed exactly %q reach gh's stdin JSON as that string; no gh argv holds -F or -f and every GraphQL call reads --input -"):format(text), function()
      local w = start({ inline = 1 })
      open_review()
      open_file(AUTH, HEAD)
      draft_at({ line = 32, body = text })
      wait_for("the draft stored", function()
        return cw.draft(w, text) ~= nil
      end)
      submit(text)
      local call = wait_for("the addPullRequestReview call", function()
        return cw.calls(OPS.submit)[1]
      end)
      eq(text, call.variables.body, "the review body, byte-equal")
      eq({ ("src/auth.lua:RIGHT:32:%s"):format(text) }, threads_of(call), "the draft's body, byte-equal")
      if text:find("@", 1, true) then
        local body = vim.json.decode(call.stdin, { luanil = { object = true, array = true } })
        truthy(not tostring(body.query):find(text, 1, true), "the text was spliced into the query")
      end
      assert_gh_argv_clean()
    end)
  end
end)
