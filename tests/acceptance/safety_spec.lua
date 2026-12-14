-- CT-10: Safety, errors and timeouts (FR-070, FR-071, FR-150; NFR-001, NFR-010, NFR-011, NFR-022,
-- SC-002, SC-008). End to end across every feature, through the production path (AD-15): each testcase
-- calls `require("lookout").setup(opts)`, acts through Neovim's dispatchers (`nvim_exec_autocmds`,
-- `nvim_cmd`, `nvim_feedkeys` in mode "mx") and runs the event loop with `vim.wait`. Real git runs
-- behind the logging shim (tests/support/bin/git), GitHub is the stand-in gh (tests/support/bin/gh), and
-- vim.notify and os.time are the world's stand-ins. No lookout port is faked.
--
-- The world (one template, copied per testcase):
--   * work, branch main: README.md, then "add auth" (src/auth.lua, 40 lines) and "tune auth" (a direct
--     push changing line 30), both pushed; tag v1.0. Its remote `origin` is git@github.com:acme/widgets.git
--     and the repository's core.sshCommand (ssh.variant simple) is a script beside it running the real
--     `git upload-pack` on the bare origin (CT-2's convention): remote reads, raw or with insteadOf
--     expanded, show the GitHub URL, and every fetch is served by the local origin.
--   * origin (bare): PR #7 "Harden token refresh" by alice, changing lines 10-12 of src/auth.lua, at
--     refs/pull/7/head (and refs/heads/feature/auth). The working repository lacks that commit until
--     lookout fetches it.
--   * the stand-in gh answers every read and mutation below in GitHub's GraphQL shape; `auth status`
--     and `repo view` get its defaults (logged in, no fork parent) unless a case says otherwise.
--
-- The surface this contract freezes, beyond the plan's interfaces:
--   * GraphQL operation names (gh_query and gh_mutation own the documents; the stand-in keys on these),
--     each starting with Lookout as types/overlay.lua declares: LookoutOpenPrs (index, cursor `after`),
--     LookoutPrDetail (`number`), LookoutReviewThreads, LookoutViewer, LookoutMyReviews, LookoutCommitPrs,
--     LookoutAddPullRequestReview, LookoutAddPullRequestReviewThreadReply, LookoutResolveReviewThread,
--     LookoutUnresolveReviewThread.
--   * A rate-limited GraphQL answer is GitHub's RATE_LIMITED error (gh exits 1); lookout reads the reset
--     time from REST `rate_limit` (resources.graphql.reset, epoch seconds).
--   * Review tab (AS-040, AS-047): the panel is the review tab's window whose lookout-safe buffer lists
--     src/auth.lua; `<CR>` on the panel's thread line opens the thread view, whose reply area is its
--     `acwrite` buffer: `<C-s>` there posts the reply and `<C-r>` toggles the thread resolved. `s` in
--     the panel opens the submit view, whose body editor is its `acwrite` buffer; `<C-s>` there confirms
--     with the default event (Comment). `<Space>` on a file line marks it viewed, which is review work
--     (AD-20). `<leader>rb` in a working file shows the line's PR or commit in a float.
--   * Notifications are `result.describe(e)` lines (core/result.lua): a failure's line is asserted
--     equal to describe of its error where the scenario fixes every field, and matched against the
--     kind's describe template (strings wild, numbers any digits) where lookout chooses a field (an op
--     name, a detail).
--
-- Production modules are required inside each testcase, so a missing one fails that testcase, never the
-- file. The runner's after-each check (tests/support/repo.lua) asserts SC-002 for every repository a
-- testcase built, on top of the explicit confinement checks here.

local world = require("support.world")
local repo = require("support.repo")
local gh = require("support.gh")

local PR = 7
local FILE = "src/auth.lua"
local SLUG = "acme/widgets"
local HOST = "github.com"
local GITHUB_URL = ("git@%s:%s.git"):format(HOST, SLUG)
local GHE_HOST = "ghe.example.com"
local GHE_URL = ("git@%s:%s.git"):format(GHE_HOST, SLUG)
local PR_URL = ("https://%s/%s/pull/%d"):format(HOST, SLUG, PR)
local TITLE = "Harden token refresh"
local PR_NODE_ID = "PR_kwDOct10" -- the PR's GraphQL node id: both documents ask for `id`, GitHub always answers it
local THREAD_ID = "PRRT_ct10_thread"
local THREAD_BODY = "Prefer a named constant for the refresh window."
local T0 = 1765497600 -- 2025-12-12T00:00:00Z: the stand-in clock wherever a case fixes the time

local OPS = {
  index = "LookoutOpenPrs",
  detail = "LookoutPrDetail",
  threads = "LookoutReviewThreads",
  viewer = "LookoutViewer",
  my_reviews = "LookoutMyReviews",
  commit_prs = "LookoutCommitPrs",
  submit = "LookoutAddPullRequestReview",
  reply = "LookoutAddPullRequestReviewThreadReply",
  resolve = "LookoutResolveReviewThread",
  unresolve = "LookoutUnresolveReviewThread",
}

local TIMEOUTS = { gh_ms = 300, fetch_ms = 400, git_ms = 200, submit_ms = 500 } -- CT-10's short timeouts
local DELAY_MS = 1000 -- a delayed process in the non-blocking cases
local LATE_MS = 1500 -- a delayed process past its kind's timeout
-- NFR-001: a dispatch returns within RETURN_MS, and the repeating TICK_MS timer never goes GAP_MS
-- without firing while lookout works (both scaled for a loaded host, capped below DELAY_MS: support/budget.lua)
local LIMITS = require("support.budget").nfr001(DELAY_MS)
local RETURN_MS, GAP_MS = LIMITS.return_ms, LIMITS.gap_ms
local TICK_MS = 10
local SETTLE_MS = 300 -- after an outcome: long enough for a further line or call to show up
local QUIET_MS = 500 -- a quiet error has no outcome to wait for: the time it gets to break silence

-- Per-testcase cleanup ----------------------------------------------------------------------------------

local START_DIR = vim.fn.getcwd()
local cleanups = {} ---@type fun()[]

---Runs `fn` after this testcase, whatever its outcome (after the world's reset and the SC-002 check).
local function on_cleanup(fn)
  cleanups[#cleanups + 1] = fn
end

if _G.after_each_check then
  _G.after_each_check(function()
    local fns = cleanups
    cleanups = {}
    -- Every cleanup runs, a failing one included, so one bad restore cannot leak the others' state
    -- into the next testcase; then every failure is raised, failing this testcase by name.
    local errors = {}
    for i = #fns, 1, -1 do
      local ok, e = pcall(fns[i])
      if not ok then
        errors[#errors + 1] = tostring(e)
      end
    end
    local ok, e = pcall(vim.api.nvim_set_current_dir, START_DIR)
    if not ok then
      errors[#errors + 1] = ("restoring the working directory %s: %s"):format(START_DIR, tostring(e))
    end
    if #errors > 0 then
      error(("%d testcase cleanup(s) failed:\n%s"):format(#errors, table.concat(errors, "\n")), 0)
    end
  end)
end

---Sets an environment variable for this testcase only.
local function set_env(name, value)
  local old = vim.env[name]
  vim.env[name] = value
  on_cleanup(function()
    vim.env[name] = old
  end)
end

-- Loading lookout ---------------------------------------------------------------------------------------

---Requires a production module; one that does not exist yet fails the testcase as not implemented.
local function load_module(name)
  local ok, mod = pcall(require, name)
  if ok then
    return mod
  end
  if tostring(mod):find(("module '%s' not found"):format(name), 1, true) then
    error(("not implemented: %s"):format(name), 0)
  end
  error(mod, 0)
end

---The production entry point: real ports and wiring, no overrides (AD-15).
---@param opts table?
local function setup(opts)
  load_module("lookout").setup(opts or {})
end

-- The world ---------------------------------------------------------------------------------------------

local function numbered(n)
  local out = {}
  for i = 1, n do
    out[i] = ("local token_%02d = %d"):format(i, i)
  end
  return out
end

local function text_of(lines)
  return table.concat(lines, "\n") .. "\n"
end

local BASE_LINES = numbered(40)
local TUNED_LINES = vim.list_extend({}, BASE_LINES)
TUNED_LINES[30] = "local token_30 = 3000 -- tuned on main"
local PR_LINES = {}
for i, line in ipairs(TUNED_LINES) do
  PR_LINES[#PR_LINES + 1] = (i >= 10 and i <= 12) and (line .. " -- hardened by #7") or line
  if i == 12 then
    PR_LINES[#PR_LINES + 1] = "local refresh_window_s = 300"
  end
end

local function build(r)
  r:commit({ [FILE] = text_of(BASE_LINES) }, "add auth")
  r:push("main")
  r:commit({ [FILE] = text_of(TUNED_LINES) }, "tune auth")
  r:push("main")
  r:git({ "tag", "v1.0" })
  r:pr_head(PR, { files = { [FILE] = text_of(PR_LINES) }, message = TITLE, branch = "feature/auth" })
  local ssh = r.root .. "/github-ssh"
  local fd = assert(io.open(ssh, "wb"))
  fd:write(table.concat({
    "#!/bin/sh",
    "# Stand-in ssh for the GitHub remote: serves the bare origin beside this script.",
    ('exec %s upload-pack "$(dirname "$0")/origin.git"'):format(vim.fn.shellescape(vim.env.LOOKOUT_REAL_GIT)),
    "",
  }, "\n"))
  fd:close()
  assert(vim.uv.fs_chmod(ssh, tonumber("755", 8)))
  r:git({ "config", "core.sshCommand", ssh })
  r:git({ "config", "ssh.variant", "simple" })
  r:git({ "remote", "set-url", "origin", GITHUB_URL })
end

---@class ct10.World
---@field repo lookout.test.Repo
---@field head string   PR #7's head (in the origin only until lookout fetches it)
---@field base string   main
---@field since string  main's "add auth" commit: the catch-up's start point
---@field common string the git common directory

-- Stand-in GitHub answers ---------------------------------------------------------------------------------

local function index_page(w)
  local node = {
    id = PR_NODE_ID,
    number = PR,
    title = TITLE,
    url = PR_URL,
    state = "OPEN",
    body = "Refresh tokens before they expire.",
    author = { login = "alice" },
    isDraft = false,
    isCrossRepository = false,
    headRefName = "feature/auth",
    headRefOid = w.head,
    baseRefName = "main",
    baseRefOid = w.base,
    updatedAt = "2025-12-11T23:00:00Z",
    viewerDidAuthor = false,
    viewerLatestReviewRequest = vim.NIL,
    reviewRequests = { nodes = {} },
    files = {
      totalCount = 1,
      pageInfo = { hasNextPage = false, endCursor = vim.NIL },
      nodes = { { path = FILE, additions = 4, deletions = 3, changeType = "MODIFIED" } },
    },
  }
  return {
    data = {
      repository = {
        pullRequests = { totalCount = 1, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = { node } },
      },
    },
  }
end

local function pr_detail(w)
  return {
    data = {
      repository = {
        pullRequest = {
          id = PR_NODE_ID,
          number = PR,
          title = TITLE,
          body = "Refresh tokens before they expire.",
          url = PR_URL,
          author = { login = "alice" },
          state = "OPEN",
          isDraft = false,
          isCrossRepository = false,
          baseRefName = "main",
          baseRefOid = w.base,
          headRefName = "feature/auth",
          headRefOid = w.head,
          viewerDidAuthor = false,
          updatedAt = "2025-12-11T23:00:00Z",
          merged = false,
          mergedAt = vim.NIL,
          mergedBy = vim.NIL,
          closed = false,
          closedAt = vim.NIL,
          reviewRequests = { nodes = {} },
          commits = { nodes = { { commit = { oid = w.head, statusCheckRollup = { state = "SUCCESS" } } } } },
          timelineItems = { nodes = {} },
        },
      },
    },
  }
end

local function review_threads(w)
  local comment = {
    id = "PRRC_ct10_1",
    databaseId = 1001,
    author = { login = "bob" },
    body = THREAD_BODY,
    createdAt = "2025-12-11T22:00:00Z",
    url = PR_URL .. "#discussion_r1001",
    outdated = false,
    replyTo = vim.NIL,
    commit = { oid = w.head },
    originalCommit = { oid = w.head },
  }
  local thread = {
    id = THREAD_ID,
    isResolved = false,
    isOutdated = false,
    isCollapsed = false,
    subjectType = "LINE",
    resolvedBy = vim.NIL,
    viewerCanReply = true,
    viewerCanResolve = true,
    viewerCanUnresolve = false,
    path = FILE,
    diffSide = "RIGHT",
    startDiffSide = vim.NIL,
    line = 11,
    startLine = vim.NIL,
    originalLine = 11,
    originalStartLine = vim.NIL,
    comments = { totalCount = 1, nodes = { comment } },
  }
  return {
    data = {
      repository = {
        pullRequest = {
          reviewThreads = { totalCount = 1, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = { thread } },
        },
      },
    },
  }
end

local function answer(stdout)
  return { stdout = stdout, repeats = true }
end

---GitHub's error answer to a GraphQL call as gh gives it: the body on stdout, `GraphQL: <message>
---(<path>)` on stderr, exit 1.
local function graphql_error(type_, message, path)
  return {
    stdout = { data = vim.NIL, errors = { { type = type_, path = path, message = message } } },
    stderr = ("GraphQL: %s%s\n"):format(message, path and (" (" .. table.concat(path, ".") .. ")") or ""),
    exit = 1,
    repeats = true,
  }
end

---Every answer a healthy GitHub gives this world, then `overrides` per key.
local function responses(w, overrides)
  local base = {
    [OPS.index] = answer(index_page(w)),
    [OPS.detail] = answer(pr_detail(w)),
    [OPS.threads] = answer(review_threads(w)),
    [OPS.viewer] = answer({ data = { viewer = { login = "carol" } } }),
    ["user"] = answer({ login = "carol" }),
    [OPS.my_reviews] = answer({ data = { repository = { pullRequest = { reviews = { nodes = {} } } } } }),
    [OPS.commit_prs] = answer({ data = { repository = { object = { associatedPullRequests = { nodes = {} } } } } }),
    [OPS.submit] = answer({
      data = { addPullRequestReview = { pullRequestReview = { id = "PRR_ct10_1", state = "COMMENTED", url = PR_URL .. "#pullrequestreview-1" } } },
    }),
    [OPS.reply] = answer({
      data = {
        addPullRequestReviewThreadReply = {
          comment = { id = "PRRC_ct10_2", body = "reply", author = { login = "carol" }, createdAt = "2025-12-12T00:00:00Z", url = PR_URL .. "#discussion_r1002" },
        },
      },
    }),
    [OPS.resolve] = answer({ data = { resolveReviewThread = { thread = { id = THREAD_ID, isResolved = true } } } }),
    [OPS.unresolve] = answer({ data = { unresolveReviewThread = { thread = { id = THREAD_ID, isResolved = false } } } }),
  }
  return vim.tbl_extend("force", base, overrides or {})
end

---A fresh copy of the world: the stand-in gh answering `overrides` over the healthy answers, a fresh
---shim log, and the editor's working directory in the repository.
---@param overrides table<string, table>?
---@return ct10.World
local function new_world(overrides)
  local r = world.template("ct10", build)
  local w = {
    repo = r,
    head = vim.trim(r:origin_git({ "rev-parse", ("refs/pull/%d/head"):format(PR) })),
    base = r:rev("main"),
    since = r:rev("main~1"),
    common = vim.fs.normalize(r.dir .. "/.git"),
  }
  gh.scenario({ responses = responses(w, overrides) })
  world.git_log()
  vim.api.nvim_set_current_dir(r.dir)
  return w
end

---Points the stand-in at `overrides` over the healthy answers from now on (a fresh call log).
local function rescenario(w, overrides)
  gh.scenario({ responses = responses(w, overrides) })
end

-- Waiting --------------------------------------------------------------------------------------------------

---Runs the event loop until `pred` returns a value other than nil/false; fails naming `what` otherwise.
local function wait_for(pred, what, ms)
  local got
  vim.wait(ms or world.WAIT_MS, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 5)
  if got == nil or got == false then
    error(("timed out after %d ms waiting for %s"):format(ms or world.WAIT_MS, what), 2)
  end
  return got
end

---Runs the event loop for `ms` with nothing to wait for (a quiet outcome, or a further line).
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 5)
end

local function wall_ms()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1000 + usec / 1000
end

-- Dispatching -----------------------------------------------------------------------------------------------

---`:Review <args>` through Neovim's command dispatcher.
---@param ... string
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Keys as typed, mappings applied (mode "mx": remap, run until the typeahead is empty).
---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mx", false)
end

---Opens a file of the repository in the current window (its BufEnter runs lookout's handler).
local function edit(w, rel)
  vim.api.nvim_cmd({ cmd = "edit", args = { w.repo:path(rel) } }, {})
  return vim.api.nvim_get_current_buf()
end

local function buf_enter(buf)
  vim.api.nvim_exec_autocmds("BufEnter", { buffer = buf, modeline = false })
end

local function focus_gained()
  vim.api.nvim_exec_autocmds("FocusGained", { modeline = false })
end

-- Observing lookout's User events ------------------------------------------------------------------------------

---@class ct10.Events
---@field refreshed integer
---@field overlay integer
---@field review { tab: any, what: string }[]

---Records LookoutRefreshed, LookoutOverlayChanged and LookoutReviewChanged from now on.
---@return ct10.Events
local function capture_events()
  local seen = { refreshed = 0, overlay = 0, review = {} }
  local group = vim.api.nvim_create_augroup("ct10_events", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutRefreshed",
    callback = function()
      seen.refreshed = seen.refreshed + 1
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutOverlayChanged",
    callback = function()
      seen.overlay = seen.overlay + 1
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutReviewChanged",
    callback = function(ev)
      seen.review[#seen.review + 1] = type(ev.data) == "table" and ev.data or {}
    end,
  })
  on_cleanup(function()
    pcall(vim.api.nvim_del_augroup_by_name, "ct10_events")
  end)
  return seen
end

local function panel_renders(seen)
  local n = 0
  for _, e in ipairs(seen.review) do
    if e.what == "panel" then
      n = n + 1
    end
  end
  return n
end

-- Finding lookout's windows -------------------------------------------------------------------------------------

local function is_safe(buf)
  local ok, v = pcall(vim.api.nvim_buf_get_var, buf, "lookout_safe")
  return ok and v == true
end

local function buf_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---The first window of the current tab page (floats included) whose buffer satisfies `pred`.
local function find_win(pred)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if pred(buf, win) then
      return win
    end
  end
  return nil
end

---The review panel: the lookout-safe window of the current tab whose buffer lists src/auth.lua.
local function panel_win()
  return find_win(function(buf)
    if not is_safe(buf) or vim.bo[buf].buftype == "acwrite" then
      return false
    end
    for _, line in ipairs(buf_lines(buf)) do
      if line:find(FILE, 1, true) then
        return true
      end
    end
    return false
  end)
end

---A lookout-safe `acwrite` window of the current tab: the thread view's reply area or the submit
---view's body editor.
local function editor_win()
  return find_win(function(buf)
    return is_safe(buf) and vim.bo[buf].buftype == "acwrite"
  end)
end

local function float_wins()
  local out = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      out[#out + 1] = win
    end
  end
  return out
end

---Puts the cursor on the first line of `win` containing `needle` (all folds open); returns its number.
local function cursor_to(win, needle)
  vim.api.nvim_set_current_win(win)
  vim.cmd("silent! normal! zR")
  for i, line in ipairs(buf_lines(vim.api.nvim_win_get_buf(win))) do
    if line:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(win, { i, 0 })
      return i
    end
  end
  error(("no line containing %q in the window:\n%s"):format(needle, table.concat(buf_lines(vim.api.nvim_win_get_buf(win)), "\n")), 2)
end

---Opens `:Review <args>` and waits for its panel; returns the panel window.
local function open_review(seen, ...)
  local before = panel_renders(seen)
  review(...)
  wait_for(function()
    return panel_renders(seen) > before
  end, (":Review %s's panel (LookoutReviewChanged what = panel)"):format(table.concat({ ... }, " ")))
  return wait_for(panel_win, "the review panel listing " .. FILE)
end

---Opens the thread view from the panel's thread line; returns its reply area.
local function open_thread(_, panel)
  -- the threads load after the panel first draws ("Threads  0 open" until then): expanding the section
  -- before they arrive would list nothing
  local function holds(win, pattern, plain)
    for _, line in ipairs(buf_lines(vim.api.nvim_win_get_buf(win))) do
      if line:find(pattern, 1, plain) then
        return true
      end
    end
    return false
  end
  panel = wait_for(function()
    local win = panel_win()
    return win and (holds(win, "named constant", true) or holds(win, "Threads%s+[1-9]%d* open")) and win
  end, "the PR's thread to load into the panel")
  if not holds(panel, "named constant", true) then -- a collapsed Threads section: <CR> on its heading expands it
    vim.api.nvim_set_current_win(panel)
    cursor_to(panel, "Threads")
    press("<CR>")
    panel = wait_for(function()
      local win = panel_win()
      return win and holds(win, "named constant", true) and win
    end, "the panel's Threads section to expand and list the thread")
  end
  cursor_to(panel, "named constant")
  press("<CR>")
  return wait_for(editor_win, "the thread view's reply area (an acwrite lookout buffer)")
end

---Replaces the text of the editor window with `text`, typed as a user types it.
local function type_text(win, text)
  vim.api.nvim_set_current_win(win)
  press('gg"_dGi' .. text .. "<Esc>")
end

---Opens the submit view from the panel and types `text` into its body editor: one <C-s> confirms it
---with the default event (Comment).
local function compose_submission(panel, text)
  vim.api.nvim_set_current_win(panel)
  press("s")
  type_text(wait_for(editor_win, "the submit view's body editor"), text)
end

---Submits a review of `text` from the panel through the submit view.
local function submit_review(panel, text)
  compose_submission(panel, text)
  press("<C-s>")
end

---Opens #7's review and its thread view, and types `text` into the reply area: one <C-s> posts it.
local function compose_reply(seen, text)
  type_text(open_thread(seen, open_review(seen, tostring(PR))), text)
end

---Replies `text` in #7's thread through the thread view's reply area.
local function reply_in_thread(seen, text)
  compose_reply(seen, text)
  press("<C-s>")
end

---Replaces vim.ui.input for this testcase with a stand-in that cancels every prompt, recording each in
---`into` (a fresh list when nil). Returns that list.
---@param into string[]?
---@return string[]
local function stub_ui_input(into)
  local prompts = into or {}
  local ui_input = vim.ui.input
  vim.ui.input = function(_, on_confirm)
    prompts[#prompts + 1] = "vim.ui.input"
    on_confirm(nil)
  end
  on_cleanup(function()
    vim.ui.input = ui_input
  end)
  return prompts
end

-- Notifications ------------------------------------------------------------------------------------------------

---Every captured vim.notify message.
local function messages()
  return vim.tbl_map(function(n)
    return n.msg
  end, world.notifications())
end

---A wildcard field of a kind template: any text (or none).
local ANY = setmetatable({}, {
  __tostring = function()
    return "ANY"
  end,
})

---Every concrete error a template stands for: each ANY becomes a marker, or the empty string.
local function alternatives(v, markers)
  if v == ANY then
    markers[#markers + 1] = ("ZZWILD%sZZ"):format(string.char(64 + #markers + 1))
    return { markers[#markers], "" }
  end
  if type(v) ~= "table" then
    return { v }
  end
  local keys = vim.tbl_keys(v)
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  local alts = { {} }
  for _, k in ipairs(keys) do
    local next_alts = {}
    for _, sub in ipairs(alternatives(v[k], markers)) do
      for _, a in ipairs(alts) do
        local c = vim.deepcopy(a)
        c[k] = sub
        next_alts[#next_alts + 1] = c
      end
    end
    alts = next_alts
  end
  return alts
end

local function digits_any(s)
  return (s:gsub("%d+", "#"))
end

---True when `line` is result.describe of an error the template stands for: equal outside the ANY
---fields, with any digits wherever describe prints a number.
local function matches_kind(line, template)
  local describe = load_module("lookout.core.result").describe
  local markers = {}
  for _, e in ipairs(alternatives(template, markers)) do
    local pat = vim.pesc(digits_any(describe(e)))
    for _, m in ipairs(markers) do
      pat = pat:gsub(m, ".-")
    end
    if digits_any(line):match("^" .. pat .. "$") then
      return true
    end
  end
  return false
end

---FR-071's closed set as templates: a failure's line is one of these (SC-008).
local KINDS = {
  { kind = "not_git_repo", cwd = ANY },
  { kind = "no_github_remote", remotes = {} },
  { kind = "no_github_remote", remotes = { ANY } },
  { kind = "gh_missing" },
  { kind = "gh_unauthenticated", host = ANY },
  { kind = "rate_limited", reset_at = 0 },
  { kind = "fetch_failed", from = "github", op = ANY, detail = ANY },
  { kind = "fetch_failed", from = "remote", op = ANY, detail = ANY },
  { kind = "pr_not_found", number = 1 },
  { kind = "object_missing", sha = ANY },
  { kind = "object_missing", sha = ANY, pr = 1 },
  { kind = "submit_rejected", per_thread = {}, reason = ANY },
  { kind = "submit_rejected", per_thread = { { draft_id = ANY, reason = ANY } }, reason = ANY },
  { kind = "submit_rejected", per_thread = { { draft_id = ANY, reason = ANY }, { draft_id = ANY, reason = ANY } }, reason = ANY },
  { kind = "submit_unknown", pr = 1 },
  { kind = "submit_unknown", pr = 1, retry_after = 0 },
  { kind = "worktree_failed", detail = ANY },
  { kind = "reply_refused", action = "reply", reason = ANY },
  { kind = "reply_refused", action = "resolve", reason = ANY },
  { kind = "reply_refused", action = "unresolve", reason = ANY },
  { kind = "local_failed", op = ANY, detail = ANY },
}

---The kind of the closed set whose line `line` is, or nil.
local function kind_of(line)
  for _, t in ipairs(KINDS) do
    if matches_kind(line, t) then
      return t.kind
    end
  end
  return nil
end

---@class ct10.Alias
---@field types string[]     the `lookout.*` type names it lists
---@field literals string[]  the string literals it lists

---The CT-10 types file as declared: each `lookout.*` alias's members, and each `lookout.err.*` class's
---`kind` literal. LuaLS cannot check that lookout.QuietKind and lookout.LoudKind re-list the kinds of
---the QuietError and LoudError variants, so the 13-kind guard below reads the declarations themselves.
---@return table<string, ct10.Alias> aliases
---@return table<string, string> kind_of_class
local function error_declarations()
  local path = vim.api.nvim_get_runtime_file("lua/lookout/types/errors.lua", false)[1]
  truthy(path, "lua/lookout/types/errors.lua on the runtimepath")
  local aliases, kind_of_class = {}, {}
  local alias, class
  for line in io.lines(path) do
    local name, members = line:match("^%-%-%-@alias (lookout%.[%w_%.]+)(.*)$")
    if name then
      alias = { types = {}, literals = {} }
      aliases[name] = alias
    elseif alias then
      members = line:match("^%-%-%-|(.*)$")
      alias = members and alias or nil
    end
    if alias then
      for t in members:gmatch("lookout%.[%w_%.]+") do
        alias.types[#alias.types + 1] = t
      end
      for l in members:gmatch('"([%w_]+)"') do
        alias.literals[#alias.literals + 1] = l
      end
    end
    class = line:match("^%-%-%-@class (lookout%.err%.%w+)") or class
    local kind = line:match('^%-%-%-@field kind "([%w_]+)"')
    if kind and class then
      kind_of_class[class] = kind
    end
  end
  return aliases, kind_of_class
end

local function sorted(list)
  local out = vim.list_extend({}, list)
  table.sort(out)
  return out
end

---One human line: no line break and no control character but `\t` (C1 included).
local function assert_one_clean_line(msg)
  truthy(type(msg) == "string" and msg ~= "", "a notification is a non-empty string: " .. vim.inspect(msg))
  truthy(not msg:gsub("\t", ""):find("%c"), "a notification holds a line break or control character: " .. vim.inspect(msg))
  truthy(not msg:find("\194[\128-\159]"), "a notification holds a C1 control character: " .. vim.inspect(msg))
end

---Every notification so far is one clean line, and every warning or error is a line of the closed set.
local function assert_closed_set()
  for _, n in ipairs(world.notifications()) do
    assert_one_clean_line(n.msg)
    if (n.level or vim.log.levels.INFO) >= vim.log.levels.WARN then
      truthy(kind_of(n.msg), "a failure line outside FR-071's 13 kinds: " .. vim.inspect(n.msg))
    end
  end
end

---The lines so far that are lines of `template`'s kind.
local function lines_of(template)
  return vim.tbl_filter(function(m)
    return matches_kind(m, template)
  end, messages())
end

---Waits for the first line of `template`'s kind, lets a further line arrive, and asserts that the
---failure reached the user as exactly one line, drawn from the closed set. Returns that line.
local function expect_one_line(template, what)
  local found = wait_for(function()
    return lines_of(template)[1]
  end, ("a %s line (%s); notifications so far: %s"):format(template.kind, what, vim.inspect(messages())))
  settle(SETTLE_MS)
  eq(1, #lines_of(template), ("%s lines after %s; notifications: %s"):format(template.kind, what, vim.inspect(messages())))
  assert_closed_set()
  return found
end

---The line for an error whose every field the scenario fixes: result.describe(e), exactly once.
local function expect_exact_line(e, what)
  local line = load_module("lookout.core.result").describe(e)
  wait_for(function()
    return vim.tbl_contains(messages(), line)
  end, ("the line %q (%s); notifications so far: %s"):format(line, what, vim.inspect(messages())))
  settle(SETTLE_MS)
  eq(1, #vim.tbl_filter(function(m)
    return m == line
  end, messages()), ("copies of %q after %s; notifications: %s"):format(line, what, vim.inspect(messages())))
  assert_closed_set()
  return line
end

local function names_timeout(line)
  return line:lower():find("timed? ?out") ~= nil
end

-- The overlay -----------------------------------------------------------------------------------------------------

---Extmarks in lookout's namespaces in `buf`.
local function lookout_marks(buf)
  local n = 0
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:lower():find("^lookout") then
      n = n + #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
    end
  end
  return n
end

---GitHub API calls the stand-in saw (`gh api ...`), as opposed to `auth status` and the like.
local function api_calls()
  return vim.tbl_filter(function(c)
    return c.argv[1] == "api"
  end, gh.calls())
end

-- Repository confinement (FR-070, NFR-011, SC-002) -------------------------------------------------------------------

local UNREADABLE = "unreadable:"

---A file this process cannot open, as files_under records it: the open error, then the size and the
---change time, so a file rewritten while unreadable still differs between two records (a confinement
---check never passes because a file could not be read).
---@param abs string
---@param err string?
---@return string
local function unreadable(abs, err)
  local st = vim.uv.fs_lstat(abs)
  local stamp = st and ("size %d ctime %d.%09d mtime %d.%09d mode %o"):format(st.size, st.ctime.sec, st.ctime.nsec, st.mtime.sec, st.mtime.nsec, st.mode)
    or "gone"
  return ("%s%s %s"):format(UNREADABLE, tostring(err), stamp)
end

---Every file under `dir`: relative path → content digest; a directory `skip(rel)` names is one entry, a
---link is its target's name and a file that cannot be opened is recorded by `unreadable`.
local function files_under(dir, skip)
  local out = {}
  local function visit(rel)
    local fs = vim.uv.fs_scandir(rel == "" and dir or (dir .. "/" .. rel))
    while fs do
      local name, kind = vim.uv.fs_scandir_next(fs)
      if not name then
        break
      end
      local child = rel == "" and name or (rel .. "/" .. name)
      local abs = dir .. "/" .. child
      if kind == "directory" then
        if skip and skip(child) then
          out[child .. "/"] = "dir"
        else
          visit(child)
        end
      elseif kind == "link" then
        out[child] = "link " .. (vim.uv.fs_readlink(abs) or "?")
      else
        local fd, err = io.open(abs, "rb")
        if fd then
          -- core/sha256, not vim.fn.sha256: Neovim 0.10 hands vim.fn bytes holding NUL as a Blob (E976)
          out[child] = require("lookout.core.sha256").hex(fd:read("*a"))
          fd:close()
        else
          out[child] = unreadable(abs, err)
        end
      end
    end
  end
  visit("")
  return out
end

local function changed_paths(before, after)
  local out = {}
  for k, v in pairs(before) do
    if after[k] ~= v then
      out[#out + 1] = k
    end
  end
  for k in pairs(after) do
    if before[k] == nil then
      out[#out + 1] = k
    end
  end
  table.sort(out)
  return out
end

---Inside the git directory lookout writes only its state, its refs, objects, its private checkouts'
---administrative files and what a fetch writes. The index is checked by its entries (SC-002), refs by
---the snapshot.
local GITDIR_WRITES = { "^lookout/", "^refs/lookout/", "^logs/refs/lookout/", "^objects/", "^worktrees/", "^FETCH_HEAD$", "^packed%-refs$", "^index$" }

---@class ct10.Baseline
---@field gitdir table<string, string>
---@field work table<string, string>
---@field origin string

---What lookout may not change, recorded before it runs.
---@param w ct10.World
---@return ct10.Baseline
local function baseline(w)
  return {
    gitdir = files_under(w.common, function(rel)
      return rel == "objects" or rel == "lookout"
    end),
    work = files_under(w.repo.dir, function(rel)
      return rel == ".git"
    end),
    origin = w.repo:origin_git({ "for-each-ref", "--format=%(refname) %(objectname)" }),
  }
end

---A git call's arguments after its subcommand.
local function args_after_sub(call)
  for i, a in ipairs(call.argv) do
    if a == call.sub then
      return vim.list_slice(call.argv, i + 1)
    end
  end
  return {}
end

---The non-option arguments; an option named in `takes_value` consumes the next argument.
local function positionals(args, takes_value)
  local out, skip = {}, false
  for _, a in ipairs(args) do
    if skip then
      skip = false
    elseif a == "--" then
      -- the rest are paths or refspecs; keep collecting them
    elseif a:sub(1, 1) == "-" then
      skip = takes_value[a] == true
    else
      out[#out + 1] = a
    end
  end
  return out
end

---Subcommands with no form lookout may run: each writes user-owned state (or asks for credentials).
local FORBIDDEN_GIT = {}
for _, sub in ipairs({
  "checkout", "switch", "reset", "commit", "merge", "rebase", "push", "pull", "gc", "cherry-pick",
  "revert", "restore", "clean", "am", "apply", "add", "rm", "mv", "update-index", "replace", "prune",
  "repack", "pack-refs", "maintenance", "credential",
}) do
  FORBIDDEN_GIT[sub] = true
end

local function has_any(args, flags)
  return vim.iter(args):any(function(a)
    return vim.tbl_contains(flags, a)
  end)
end

---Subcommands that read in some forms and write in others: true when this form writes.
local WRITES = {
  branch = function(args)
    return has_any(args, { "-d", "-D", "--delete", "-m", "-M", "--move", "-c", "-C", "--copy", "-f", "--force", "-u", "--set-upstream-to", "--unset-upstream", "--edit-description", "-t", "--track" })
      or (#positionals(args, {}) > 0 and not has_any(args, { "-l", "--list", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at" }))
  end,
  tag = function(args)
    return has_any(args, { "-d", "--delete", "-a", "--annotate", "-s", "--sign", "-u", "-f", "--force", "-m", "-F" })
      or (#positionals(args, {}) > 0 and not has_any(args, { "-l", "--list", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "-v", "--verify" }))
  end,
  stash = function(args)
    local action = positionals(args, {})[1]
    return action ~= "list" and action ~= "show"
  end,
  ["symbolic-ref"] = function(args)
    return has_any(args, { "-d", "--delete" }) or #positionals(args, { ["-m"] = true }) >= 2
  end,
  notes = function(args)
    local action = positionals(args, { ["--ref"] = true })[1]
    return action ~= nil and action ~= "list" and action ~= "show"
  end,
  reflog = function(args)
    local action = positionals(args, {})[1]
    return action == "expire" or action == "delete"
  end,
}

local function under(path, cwd, root)
  local abs = path:sub(1, 1) == "/" and path or (cwd .. "/" .. path)
  abs = vim.fs.normalize(vim.fn.resolve(abs))
  return vim.startswith(abs .. "/", root)
end

---Every git command lookout ran that could write outside refs/lookout, its state and its private
---checkouts (FR-070): one line per offending call.
---@param w ct10.World
---@return string[]
local function git_write_violations(w)
  local out = {}
  local worktrees = vim.fs.normalize(vim.fn.resolve(w.common .. "/lookout/worktrees")) .. "/"
  for _, c in ipairs(world.git_calls()) do
    local sub = c.sub or ""
    local args = args_after_sub(c)
    local bad
    if FORBIDDEN_GIT[sub] then
      bad = "a write to user-owned state"
    elseif WRITES[sub] then
      bad = WRITES[sub](args) and ("a %s write"):format(sub) or nil
    elseif sub == "fetch" then
      for _, a in ipairs(args) do
        if a == "--prune" or a == "-p" or a == "--prune-tags" or a == "--tags" or a == "-t" or a == "--all" or a == "--update-head-ok" then
          bad = "fetch " .. a
        elseif a:sub(1, 1) ~= "-" and a:find(":", 1, true) then
          local dst = a:match(":(.*)$")
          if not vim.startswith(dst, "refs/lookout/") then
            bad = "a fetch into " .. dst
          end
        end
      end
    elseif sub == "update-ref" then
      local ref = positionals(args, { ["-m"] = true })[1]
      if ref and not vim.startswith(ref, "refs/lookout/") then
        bad = "update-ref of " .. ref
      end
    elseif sub == "worktree" then
      local pos = positionals(args, { ["--reason"] = true, ["-b"] = true, ["-B"] = true, ["--orphan"] = true })
      local action = pos[1]
      if vim.tbl_contains(args, "-b") or vim.tbl_contains(args, "-B") or vim.tbl_contains(args, "--orphan") then
        bad = "a worktree with a new branch"
      elseif action == "add" or action == "remove" then
        if not (pos[2] and under(pos[2], c.cwd, worktrees)) then
          bad = ("worktree %s outside %s"):format(action, worktrees)
        end
      elseif action ~= "list" then
        bad = "worktree " .. tostring(action)
      end
    elseif sub == "remote" then
      local action = positionals(args, {})[1]
      if action and action ~= "show" and action ~= "get-url" then
        bad = "remote " .. action
      end
    elseif sub == "config" then
      for _, a in ipairs(args) do
        if vim.tbl_contains({ "--add", "--unset", "--unset-all", "--replace-all", "--rename-section", "--remove-section", "--edit", "-e" }, a) then
          bad = "config " .. a
        end
      end
      local reads = vim.iter(args):any(function(a)
        return vim.startswith(a, "--get") or a == "-l" or a == "--list"
      end)
      if not bad and not reads and #positionals(args, { ["--file"] = true, ["-f"] = true, ["--type"] = true }) >= 2 then
        bad = "config write"
      end
    end
    if bad then
      out[#out + 1] = ("%s: git %s"):format(bad, table.concat(c.argv, " "))
    end
  end
  return out
end

---FR-070: branches, tags, index, stash and working tree unchanged (SC-002); inside the git directory
---only lookout's own places written; the origin untouched; every git command lookout ran confined.
---@param w ct10.World
---@param before ct10.Baseline
local function assert_confined(w, before)
  repo.assert_unchanged(w.repo)
  local after = baseline(w)
  local outside = vim.tbl_filter(function(rel)
    return not vim.iter(GITDIR_WRITES):any(function(p)
      return rel:find(p) ~= nil
    end)
  end, changed_paths(before.gitdir, after.gitdir))
  eq({}, outside, "files lookout changed in the git directory outside its own places")
  eq({}, changed_paths(before.work, after.work), "working-tree files changed (ignored and untracked ones included)")
  eq(before.origin, after.origin, "the origin's refs")
  eq({}, git_write_violations(w), "git commands writing outside refs/lookout, lookout's state and its checkouts")
end

---Refs under refs/lookout/: name → OID.
local function lookout_refs(w)
  local out = {}
  for line in w.repo:query({ "for-each-ref", "--format=%(refname) %(objectname)", "refs/lookout/" }):gmatch("[^\n]+") do
    local name, oid = line:match("^(%S+) (%x+)$")
    out[name] = oid
  end
  return out
end

---A working repository in the state users have mid-work: an unstaged edit, a staged new file, an
---untracked file, an ignored file and a stash entry, all of which lookout must leave alone.
local function dirty(w)
  local r = w.repo
  r:write({ ["README.md"] = "# stashed edit\n" })
  r:git({ "stash", "push", "-q", "-m", "ct10 keep me", "--", "README.md" })
  local edited = vim.list_extend({}, TUNED_LINES)
  edited[5] = "local token_05 = 5 -- an unsaved idea"
  r:write({ [FILE] = text_of(edited), ["notes.txt"] = "staged\n", ["scratch.txt"] = "untracked\n" })
  r:git({ "add", "--", "notes.txt" })
  vim.fn.mkdir(w.common .. "/info", "p")
  local fd = assert(io.open(w.common .. "/info/exclude", "ab"))
  fd:write("*.log\n")
  fd:close()
  r:write({ ["debug.log"] = "ignored\n" })
  r:snapshot()
end

-- Non-blocking dispatches (NFR-001) --------------------------------------------------------------------------------

---@class ct10.Dispatch
---@field returned_ms number   how long the dispatch call took to return
---@field exits_at number      wall-clock ms by which the delayed process exits (at the earliest)
---@field returned_at number   wall-clock ms at which the dispatch returned
---@field gap_ms number        the longest the 10 ms timer went without firing until that process exited

---Runs `dispatch` with a 10 ms repeating timer going, then the event loop until the delayed process
---has exited (`exits_at()` answers its exit time, nil until known) and 50 ms more.
---@param dispatch fun()
---@param exits_at fun(): number?
---@param what string
---@return ct10.Dispatch
local function observe(dispatch, exits_at, what)
  local ticks = {}
  local timer = assert(vim.uv.new_timer())
  local t0 = vim.uv.hrtime()
  timer:start(TICK_MS, TICK_MS, function()
    ticks[#ticks + 1] = vim.uv.hrtime()
  end)
  local ok, e = pcall(dispatch)
  local returned, returned_at = vim.uv.hrtime(), wall_ms()
  local exit
  if ok then
    vim.wait(DELAY_MS + world.WAIT_MS, function()
      exit = exits_at()
      return exit ~= nil and wall_ms() >= exit + 50
    end, 5)
  end
  local done = vim.uv.hrtime()
  timer:stop()
  timer:close()
  if not ok then
    error(e, 0)
  end
  truthy(exit, what .. ": the delayed process never ran")
  local gap, last = 0, t0
  for _, t in ipairs(ticks) do
    if t > done then
      break
    end
    gap = math.max(gap, t - last)
    last = t
  end
  gap = math.max(gap, done - last)
  return { returned_ms = (returned - t0) / 1e6, returned_at = returned_at, exits_at = exit, gap_ms = gap / 1e6 }
end

---NFR-001: the dispatch returned at once, before its process exited, and the editor kept running.
local function assert_non_blocking(o, what)
  truthy(o.returned_ms <= RETURN_MS, ("%s took %.1f ms to return (at most %d)"):format(what, o.returned_ms, RETURN_MS))
  truthy(o.returned_at < o.exits_at, ("%s returned %.0f ms after its process exited"):format(what, o.returned_at - o.exits_at))
  truthy(o.gap_ms <= GAP_MS, ("the %d ms timer went %.1f ms without firing after %s (at most %d)"):format(TICK_MS, o.gap_ms, what, GAP_MS))
end

---The first stand-in gh call of GraphQL operation `op`, or nil.
local function first_call(op)
  for _, c in ipairs(gh.calls()) do
    if c.operationName == op then
      return c
    end
  end
  return nil
end

---The exit time of the first stand-in gh call of `op`: it logs at its start, then sleeps DELAY_MS.
local function gh_exit(op)
  return function()
    local c = first_call(op)
    return c and c.at_ms + DELAY_MS or nil
  end
end

---The exit time of the first git `sub` the shim logged (it logs when the call ends).
local function git_exit(sub)
  return function()
    local c = world.git_calls(sub)[1]
    return c and c.end_ms or nil
  end
end

-- Encoding --------------------------------------------------------------------------------------------------------

local function holds_string(v, s)
  if v == s then
    return true
  end
  if type(v) == "table" then
    for _, x in pairs(v) do
      if holds_string(x, s) then
        return true
      end
    end
  end
  return false
end

---Every gh argv: GraphQL only as `api graphql --input -`, no value through -F/-f (AD-8).
local function assert_gh_argv_clean()
  for _, c in ipairs(gh.calls()) do
    for _, a in ipairs(c.argv) do
      truthy(not vim.tbl_contains({ "-F", "-f", "--field", "--raw-field" }, a) and not a:find("^%-%-field=") and not a:find("^%-%-raw%-field="), "a gh argv passes a value as a field: " .. table.concat(c.argv, " "))
    end
    if c.argv[1] == "api" and vim.tbl_contains(c.argv, "graphql") then
      truthy(gh.reads_stdin(c.argv), "a GraphQL call not reading its body from stdin: " .. table.concat(c.argv, " "))
    end
  end
end

---User-typed texts that a value-coercing encoder would turn into a file read, a boolean, a number or
---null (gh's -F does all four).
local ENCODING_CASES = { "@/etc/hostname", "true", "123", "null" }

---`call`'s stdin JSON holds `text` byte-equal as a string in its variables and not spliced into the
---query, and no gh call passed a value as a field (AD-8).
local function assert_delivered_verbatim(call, text, what)
  local body = vim.json.decode(call.stdin, { luanil = { object = true, array = true } })
  truthy(holds_string(body.variables, text), ("the %s's variables do not hold the string %q: %s"):format(what, text, call.stdin))
  if text:find("@", 1, true) then
    truthy(not tostring(body.query):find(text, 1, true), ("the %s text was spliced into the query"):format(what))
  end
  assert_gh_argv_clean()
end

-- Testcases ----------------------------------------------------------------------------------------------------------

describe("CT-10 repository state untouched", function()
  it("FR-070: SC-002 NFR-011 BufEnter, FocusGained and :Review refresh fetch PR heads into refs/lookout only; branches, tags, index, stash, working tree and origin unchanged", function()
    local w = new_world()
    dirty(w)
    local before = baseline(w)
    local seen = capture_events()
    setup()
    local buf = edit(w, FILE)
    buf_enter(buf)
    focus_gained()
    review("refresh")
    wait_for(function()
      return seen.refreshed > 0
    end, "LookoutRefreshed")
    wait_for(function()
      return lookout_refs(w)["refs/lookout/pr/7"] == w.head
    end, "refs/lookout/pr/7 at PR #7's head")
    wait_for(function()
      return seen.overlay > 0
    end, "LookoutOverlayChanged (the overlay drawn)")
    settle(SETTLE_MS)
    assert_confined(w, before)
  end)

  it("FR-070: SC-002 opening a review, marking a file viewed (review work records the reviewed head) and closing it move only refs/lookout", function()
    local w = new_world()
    dirty(w)
    local before = baseline(w)
    local seen = capture_events()
    setup()
    local tabs = #vim.api.nvim_list_tabpages()
    local panel = open_review(seen, tostring(PR))
    cursor_to(panel, FILE)
    press("<Space>")
    wait_for(function()
      return lookout_refs(w)["refs/lookout/reviewed/7"] == w.head
    end, "refs/lookout/reviewed/7 at the reviewed head")
    review("close")
    wait_for(function()
      return #vim.api.nvim_list_tabpages() == tabs
    end, "the review tab to close")
    settle(SETTLE_MS)
    assert_confined(w, before)
  end)

  it("FR-070: SC-002 :Review worktree checks PR #7 out detached, only under <common>/lookout/worktrees, and creates no branch", function()
    local w = new_world()
    dirty(w)
    local before = baseline(w)
    local seen = capture_events()
    setup()
    open_review(seen, tostring(PR))
    local renders = panel_renders(seen)
    review("worktree")
    local root = vim.fs.normalize(vim.fn.resolve(w.common .. "/lookout/worktrees")) .. "/"
    local checkout = wait_for(function()
      local entry
      for block in (w.repo:query({ "worktree", "list", "--porcelain" }) .. "\n"):gmatch("(.-)\n\n") do
        local path = block:match("^worktree ([^\n]+)")
        if path and vim.startswith(vim.fs.normalize(vim.fn.resolve(path)) .. "/", root) then
          entry = { path = path, head = block:match("\nHEAD (%x+)"), detached = block:find("\ndetached", 1, true) ~= nil }
        end
      end
      -- git worktree add registers the entry with an all-zero HEAD before the checkout writes the commit
      return entry and entry.head and not entry.head:match("^0+$") and entry or nil
    end, "a private checkout under " .. root)
    eq(w.head, checkout.head, "the private checkout's HEAD")
    eq(true, checkout.detached, "the private checkout is detached")
    wait_for(function()
      return panel_renders(seen) > renders
    end, "the review reopened checked out")
    settle(SETTLE_MS)
    assert_confined(w, before)
  end)

  it("FR-070: SC-002 a catch-up (:Review since) and :Review done move only refs/lookout/last-look/main", function()
    local w = new_world()
    dirty(w)
    local before = baseline(w)
    local seen = capture_events()
    setup()
    open_review(seen, "since", w.since)
    review("done")
    wait_for(function()
      return lookout_refs(w)["refs/lookout/last-look/main"] == w.base
    end, "refs/lookout/last-look/main at main's head")
    settle(SETTLE_MS)
    assert_confined(w, before)
  end)

  it("FR-070: SC-002 submitting a review through s and the submit view posts it once and changes no repository state", function()
    local w = new_world()
    dirty(w)
    local before = baseline(w)
    local seen = capture_events()
    setup()
    submit_review(open_review(seen, tostring(PR)), "Looks right; ship it after the constant.")
    wait_for(function()
      return gh.count(OPS.submit) > 0
    end, OPS.submit)
    settle(SETTLE_MS)
    eq(1, gh.count(OPS.submit), OPS.submit .. " calls")
    assert_confined(w, before)
  end)
end)

describe("CT-10 the closed set", function()
  it("FR-071: SC-008 13 kinds, 3 quiet and 10 loud: lookout.QuietKind and lookout.LoudKind list exactly the kinds of the QuietError and LoudError variants, this file's lines cover all 13, and result.split puts each in its declared half", function()
    setup()
    local aliases, kind_of_class = error_declarations()
    local halves = {
      quiet = { variants = "lookout.QuietError", kinds = "lookout.QuietKind", size = 3 },
      loud = { variants = "lookout.LoudError", kinds = "lookout.LoudKind", size = 10 },
    }
    local half_of = {} ---@type table<string, "quiet" | "loud">
    for half, d in pairs(halves) do
      truthy(aliases[d.variants] and aliases[d.kinds], ("%s and %s declared in types/errors.lua"):format(d.variants, d.kinds))
      local variant_kinds = vim.tbl_map(function(class)
        local kind = kind_of_class[class]
        truthy(kind, class .. " declares its kind literal")
        return kind
      end, aliases[d.variants].types)
      eq(sorted(variant_kinds), sorted(aliases[d.kinds].literals), ("%s lists exactly the kinds of %s's variants"):format(d.kinds, d.variants))
      eq(d.size, #variant_kinds, d.variants .. "'s kinds")
      for _, kind in ipairs(variant_kinds) do
        eq(nil, half_of[kind], kind .. " belongs to one half only")
        half_of[kind] = half
      end
    end
    eq(13, vim.tbl_count(half_of), "FR-071's kinds")
    eq({ "lookout.LoudError", "lookout.QuietError" }, sorted(aliases["lookout.Error"].types), "lookout.Error is the two halves")
    eq({ "lookout.LoudKind", "lookout.QuietKind" }, sorted(aliases["lookout.ErrorKind"].types), "lookout.ErrorKind is the two halves' kinds")
    local split = load_module("lookout.core.result").split
    local covered = {}
    for _, template in ipairs(KINDS) do
      truthy(half_of[template.kind], ("this file's kind %q is declared in types/errors.lua"):format(template.kind))
      covered[template.kind] = true
      for _, e in ipairs(alternatives(template, {})) do
        local s = split(e)
        eq(half_of[e.kind], s.kind, "result.split's half for " .. vim.inspect(e))
        eq(e, s.error, "result.split keeps the error " .. vim.inspect(e))
      end
    end
    eq(sorted(vim.tbl_keys(half_of)), sorted(vim.tbl_keys(covered)), "the kinds this file's lines cover")
  end)
end)

describe("CT-10 quiet error kinds", function()
  it("FR-071: SC-008 not_git_repo is quiet: BufEnter and FocusGained outside any repository notify nothing, draw nothing and query GitHub never", function()
    local dir = world.tmpdir("ct10-plain")
    local fd = assert(io.open(dir .. "/notes.txt", "wb"))
    fd:write("plain text\n")
    fd:close()
    gh.scenario({ responses = {} })
    world.git_log()
    vim.api.nvim_set_current_dir(dir)
    setup()
    vim.api.nvim_cmd({ cmd = "edit", args = { dir .. "/notes.txt" } }, {})
    local buf = vim.api.nvim_get_current_buf()
    buf_enter(buf)
    focus_gained()
    settle(QUIET_MS)
    focus_gained()
    settle(QUIET_MS)
    eq({}, messages(), "notifications")
    eq(0, lookout_marks(buf), "lookout extmarks")
    eq({}, api_calls(), "GitHub API calls")
  end)

  it("FR-071: SC-008 no_github_remote is quiet: with only a non-GitHub remote, BufEnter and FocusGained notify nothing, draw nothing and query GitHub never", function()
    local w = new_world()
    w.repo:git({ "remote", "set-url", "origin", w.repo.origin })
    setup()
    local buf = edit(w, FILE)
    buf_enter(buf)
    focus_gained()
    settle(QUIET_MS)
    focus_gained()
    settle(QUIET_MS)
    eq({}, messages(), "notifications")
    eq(0, lookout_marks(buf), "lookout extmarks")
    eq({}, api_calls(), "GitHub API calls")
  end)

  it("FR-071: SC-008 gh_missing is quiet: with no gh on PATH, BufEnter and FocusGained notify nothing and draw nothing", function()
    local w = new_world()
    local bin = world.tmpdir("ct10-no-gh")
    assert(vim.uv.fs_symlink(world.BIN .. "/git", bin .. "/git"))
    assert(vim.uv.fs_symlink(vim.fn.exepath("bash"), bin .. "/bash"))
    set_env("PATH", bin)
    eq("", vim.fn.exepath("gh"), "gh on the test PATH")
    setup()
    local buf = edit(w, FILE)
    buf_enter(buf)
    focus_gained()
    settle(QUIET_MS)
    focus_gained()
    settle(QUIET_MS)
    eq({}, messages(), "notifications")
    eq(0, lookout_marks(buf), "lookout extmarks")
  end)
end)

describe("CT-10 loud error kinds, one line each", function()
  it("FR-071: SC-008 gh_unauthenticated: :Review refresh with gh logged out shows exactly the gh_unauthenticated line for github.com", function()
    new_world({
      ["auth status"] = { stderr = "You are not logged into any GitHub hosts. To log in, run: gh auth login\n", exit = 1, repeats = true },
      [OPS.index] = {
        stderr = "To get started with GitHub CLI, please run:  gh auth login\nAlternatively, populate the GH_TOKEN environment variable with a GitHub API authentication token.\n",
        exit = 4,
        repeats = true,
      },
    })
    setup()
    review("refresh")
    expect_exact_line({ kind = "gh_unauthenticated", host = HOST }, ":Review refresh")
  end)

  it("FR-071: SC-008 rate_limited: each :Review refresh while gated shows the line naming the reset time, and the second runs no query", function()
    local reset = T0 + 600
    local limited = graphql_error("RATE_LIMITED", "API rate limit already exceeded for user ID 4242.")
    limited.stdout.errors[1].code = "graphql_rate_limit"
    local core = { limit = 5000, remaining = 4999, reset = reset, used = 1 }
    new_world({
      [OPS.index] = limited,
      ["rate_limit"] = answer({ resources = { core = core, graphql = { limit = 5000, remaining = 0, reset = reset, used = 5000 } }, rate = core }),
    })
    world.set_time(T0)
    setup()
    review("refresh")
    local line = expect_exact_line({ kind = "rate_limited", reset_at = reset }, "the first :Review refresh")
    local queries = gh.count(OPS.index)
    truthy(queries >= 1, "the first :Review refresh queried the index")
    local describe = load_module("lookout.core.result").describe
    truthy(describe({ kind = "rate_limited", reset_at = reset + 3600 }) ~= line, "the rate_limited line names the reset time")
    review("refresh")
    wait_for(function()
      return #vim.tbl_filter(function(m)
        return m == line
      end, messages()) == 2
    end, "the second :Review refresh's rate_limited line")
    settle(SETTLE_MS)
    eq(queries, gh.count(OPS.index), "index queries after the gated :Review refresh")
    assert_closed_set()
  end)

  it("FR-071: SC-008 fetch_failed: :Review refresh when GitHub answers HTTP 502 shows one fetch_failed line from GitHub", function()
    new_world({ [OPS.index] = { stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", exit = 1, repeats = true } })
    setup()
    review("refresh")
    expect_one_line({ kind = "fetch_failed", from = "github", op = ANY, detail = ANY }, ":Review refresh")
  end)

  it("FR-071: SC-008 pr_not_found: :Review 999 shows exactly the pr_not_found line for #999 and opens no tab", function()
    new_world({
      [OPS.detail] = graphql_error("NOT_FOUND", "Could not resolve to a PullRequest with the number of 999.", { "repository", "pullRequest" }),
    })
    setup()
    local tabs = #vim.api.nvim_list_tabpages()
    review("999")
    expect_exact_line({ kind = "pr_not_found", number = 999 }, ":Review 999")
    eq(tabs, #vim.api.nvim_list_tabpages(), "tab pages after :Review 999")
  end)

  it("FR-071: SC-008 object_missing: :Review <sha> of a commit neither the repository nor the origin has refetches it once, then shows exactly the object_missing line", function()
    local w = new_world()
    local sha = ("c0ffee"):rep(6) .. "c0ff"
    setup()
    review(sha)
    expect_exact_line({ kind = "object_missing", sha = sha }, ":Review " .. sha)
    local fetches = vim.tbl_filter(function(c)
      return vim.iter(c.argv):any(function(a)
        return a:find(sha, 1, true) ~= nil
      end)
    end, world.git_calls("fetch"))
    eq(1, #fetches, "git fetch calls asking for the missing commit (FR-074: one refetch)")
    truthy(vim.tbl_contains(fetches[1].argv, ("%s:refs/lookout/commit/%s"):format(sha, sha)), "the refetch asks for the commit by OID into refs/lookout/commit: git " .. table.concat(fetches[1].argv, " "))
    eq(nil, lookout_refs(w)["refs/lookout/commit/" .. sha], "a ref for the missing commit")
  end)

  it("FR-071: SC-008 submit_rejected: when GitHub rejects the review, one submit_rejected line carries GitHub's reason", function()
    local reason = "Review cannot be submitted: the conversation is locked."
    new_world({ [OPS.submit] = graphql_error("UNPROCESSABLE", reason, { "addPullRequestReview" }) })
    local seen = capture_events()
    setup()
    submit_review(open_review(seen, tostring(PR)), "Looks right.")
    local line = expect_one_line({ kind = "submit_rejected", per_thread = {}, reason = ANY }, "the rejected submission")
    truthy(line:find(reason, 1, true), "the submit_rejected line names GitHub's reason: " .. line)
  end)

  ---A submission of #7 left unanswered past submit_ms (the clock fixed at T0, its claim's started_at).
  ---Answers the review panel.
  local function lost_submission()
    new_world({ [OPS.submit] = { stdout = { data = vim.NIL }, delay_ms = LATE_MS, repeats = true } })
    local seen = capture_events()
    world.set_time(T0)
    setup({ timeouts = TIMEOUTS })
    local panel = open_review(seen, tostring(PR))
    submit_review(panel, "Looks right.")
    return panel
  end

  it("FR-071: SC-008 NFR-022 submit_unknown: a submission unanswered past submit_ms becomes exactly one submit_unknown line for PR #7", function()
    lost_submission()
    expect_exact_line({ kind = "submit_unknown", pr = PR }, "the submission past submit_ms")
  end)

  it("FR-071: SC-008 submit_unknown: s again inside the stored record's window names PR #7 and the retry window from that record, and sends nothing", function()
    local panel = lost_submission()
    expect_exact_line({ kind = "submit_unknown", pr = PR }, "the submission past submit_ms")
    local settle_until = T0 + math.ceil(TIMEOUTS.submit_ms / 1000) + 30 -- AD-5: started_at + ceil(submit_ms / 1000) + 30
    local submits = gh.count(OPS.submit)
    vim.api.nvim_set_current_win(panel)
    press("s")
    expect_exact_line({ kind = "submit_unknown", pr = PR, retry_after = settle_until }, "s inside the record's window")
    eq(submits, gh.count(OPS.submit), "nothing sent again inside the window")
  end)

  it("FR-071: SC-008 worktree_failed: :Review worktree when the private checkout cannot be created shows one worktree_failed line and keeps the review open", function()
    local w = new_world()
    vim.fn.mkdir(w.common .. "/lookout", "p")
    local fd = assert(io.open(w.common .. "/lookout/worktrees", "wb")) -- a file where the checkouts' directory goes
    fd:write("not a directory\n")
    fd:close()
    local seen = capture_events()
    setup()
    open_review(seen, tostring(PR))
    local tabs = #vim.api.nvim_list_tabpages()
    review("worktree")
    expect_one_line({ kind = "worktree_failed", detail = ANY }, ":Review worktree")
    eq(tabs, #vim.api.nvim_list_tabpages(), "tab pages: the snapshot review stays open")
    truthy(panel_win(), "the snapshot review's panel is still there")
  end)

  it("FR-071: SC-008 reply_refused: a reply GitHub refuses shows one reply_refused line carrying GitHub's reason", function()
    local reason = "Resource not accessible by integration"
    new_world({ [OPS.reply] = graphql_error("FORBIDDEN", reason, { "addPullRequestReviewThreadReply" }) })
    local seen = capture_events()
    setup()
    reply_in_thread(seen, "On it.")
    local line = expect_one_line({ kind = "reply_refused", action = "reply", reason = ANY }, "the refused reply")
    truthy(line:find(reason, 1, true), "the reply_refused line names GitHub's reason: " .. line)
  end)

  it("FR-071: SC-008 local_failed: with lookout's state directory read-only, marking a file viewed shows one local_failed line", function()
    local w = new_world()
    local state = w.common .. "/lookout"
    vim.fn.mkdir(state, "p")
    assert(vim.uv.fs_chmod(state, tonumber("555", 8)))
    on_cleanup(function()
      assert(vim.uv.fs_chmod(state, tonumber("755", 8)))
    end)
    if vim.fn.filewritable(state) ~= 0 then
      -- chmod cannot make the directory read-only here (root, or a filesystem that ignores modes): the
      -- precondition is the environment's, not lookout's, so the case is pending rather than failed.
      pending("the state directory stays writable after chmod 555 (running as root, or the filesystem ignores modes)")
    end
    local seen = capture_events()
    setup()
    local panel = open_review(seen, tostring(PR))
    cursor_to(panel, FILE)
    press("<Space>")
    expect_one_line({ kind = "local_failed", op = ANY, detail = ANY }, "<Space> with a read-only state directory")
  end)
end)

describe("CT-10 timeouts end to end", function()
  it("FR-071: NFR-022 with gh_ms = 300 and the index answer delayed 1500 ms, :Review refresh shows one fetch_failed line from GitHub naming the timeout", function()
    new_world({ [OPS.index] = { stdout = { data = vim.NIL }, delay_ms = LATE_MS, repeats = true } })
    setup({ timeouts = TIMEOUTS })
    review("refresh")
    local line = expect_one_line({ kind = "fetch_failed", from = "github", op = ANY, detail = ANY }, ":Review refresh past gh_ms")
    truthy(names_timeout(line), "the fetch_failed line names the timeout: " .. line)
  end)

  it("FR-071: NFR-022 with fetch_ms = 400 and the shim delaying git fetch 1500 ms, :Review 7 shows one fetch_failed line from the remote naming the timeout", function()
    new_world()
    world.slow_git({ fetch = LATE_MS })
    setup({ timeouts = TIMEOUTS })
    review(tostring(PR))
    local line = expect_one_line({ kind = "fetch_failed", from = "remote", op = ANY, detail = ANY }, ":Review 7 past fetch_ms")
    truthy(names_timeout(line), "the fetch_failed line names the timeout: " .. line)
  end)

  it("FR-071: NFR-022 with git_ms = 200 and the shim delaying local git reads 1000 ms, :Review 7 shows a local_failed line naming the timeout and no other kind", function()
    local w = new_world()
    local seen = capture_events()
    setup({ timeouts = TIMEOUTS })
    review("refresh")
    wait_for(function()
      return seen.refreshed > 0 and lookout_refs(w)["refs/lookout/pr/7"] == w.head
    end, "the PR head fetched by an undelayed refresh")
    local slow = {}
    for _, sub in ipairs({ "diff", "diff-tree", "show", "log", "check-attr", "cat-file", "merge-base", "rev-list", "ls-tree" }) do
      slow[sub] = DELAY_MS
    end
    world.slow_git(slow)
    local before = #messages()
    review(tostring(PR))
    local template = { kind = "local_failed", op = ANY, detail = ANY }
    local line = wait_for(function()
      return lines_of(template)[1]
    end, ("a local_failed line; notifications so far: %s"):format(vim.inspect(messages())))
    truthy(names_timeout(line), "the local_failed line names the timeout: " .. line)
    settle(SETTLE_MS)
    for _, m in ipairs(vim.list_slice(messages(), before + 1)) do
      eq("local_failed", kind_of(m), "the kind of every line after :Review 7: " .. m)
    end
    assert_closed_set()
  end)
end)

describe("CT-10 GitHub only through the user's gh", function()
  it("FR-150: NFR-010 with GH_TOKEN set, no gh or git argv, ring-log line, buffer, notification or stored file holds the token; lookout never prompts and never runs gh auth", function()
    local token = "ghp_ct10CanaryToken0123456789abcdefABCDEF"
    set_env("GH_TOKEN", token)
    set_env("GITHUB_TOKEN", token)
    local prompts = {}
    for _, name in ipairs({ "input", "inputsecret", "inputlist", "confirm" }) do
      local original = vim.fn[name]
      vim.fn[name] = function(...)
        prompts[#prompts + 1] = name
        return original(...)
      end
      on_cleanup(function()
        vim.fn[name] = original
      end)
    end
    stub_ui_input(prompts)
    local w = new_world()
    local seen = capture_events()
    setup()
    local buf = edit(w, FILE)
    buf_enter(buf)
    review("refresh")
    wait_for(function()
      return seen.refreshed > 0
    end, "LookoutRefreshed")
    reply_in_thread(seen, "Thanks, fixed.")
    wait_for(function()
      return gh.count(OPS.reply) > 0
    end, OPS.reply)
    settle(SETTLE_MS)
    vim.api.nvim_cmd({ cmd = "Lookout", args = { "log" } }, {})
    settle(SETTLE_MS)
    local seen_text = {}
    for _, c in ipairs(gh.calls()) do
      seen_text[#seen_text + 1] = "gh " .. table.concat(c.argv, " ") .. "\n" .. (c.stdin or "")
      local words = table.concat(vim.list_slice(c.argv, 1, 2), " ")
      truthy(not vim.tbl_contains({ "auth login", "auth token", "auth refresh", "auth setup-git" }, words), "lookout ran gh " .. words)
    end
    for _, c in ipairs(world.git_calls()) do
      seen_text[#seen_text + 1] = "git " .. table.concat(c.argv, " ")
      truthy(c.sub ~= "credential", "lookout ran git credential")
    end
    vim.list_extend(seen_text, messages())
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(b) then
        seen_text[#seen_text + 1] = table.concat(buf_lines(b), "\n")
      end
    end
    for _, dir in ipairs({ w.common .. "/lookout", vim.fn.stdpath("data"), vim.fn.stdpath("state"), vim.fn.stdpath("cache") }) do
      for rel, digest in pairs(files_under(dir)) do
        -- A file that cannot be read cannot be shown free of the credential: it fails the scan. A link
        -- is not followed: lookout writes none, so a link here (a test dependency's) is not its file.
        truthy(not vim.startswith(digest, UNREADABLE), ("cannot scan %s/%s for the credential: %s"):format(dir, rel, digest))
        if not vim.startswith(digest, "link ") then
          local fd = assert(io.open(dir .. "/" .. rel, "rb"))
          seen_text[#seen_text + 1] = fd:read("*a")
          fd:close()
        end
      end
    end
    for _, t in ipairs(seen_text) do
      truthy(not t:find(token, 1, true), "the credential leaked into: " .. t:sub(1, 200))
    end
    eq({}, prompts, "prompts lookout opened")
    truthy(#api_calls() > 0, "GitHub was read through gh")
  end)

  it("FR-150: on GitHub Enterprise every gh call names the GHE host, and a logged-out gh gives the gh_unauthenticated line for that host with no prompt", function()
    local w = new_world({
      ["auth status"] = { stderr = ("You are not logged into any accounts on %s\n"):format(GHE_HOST), exit = 1, repeats = true },
      [OPS.index] = { stderr = "To get started with GitHub CLI, please run:  gh auth login\n", exit = 4, repeats = true },
    })
    w.repo:git({ "remote", "set-url", "origin", GHE_URL })
    local prompted = stub_ui_input()
    setup()
    review("refresh")
    expect_exact_line({ kind = "gh_unauthenticated", host = GHE_HOST }, ":Review refresh on GHE")
    truthy(#gh.calls() > 0, "lookout asked gh")
    for _, c in ipairs(gh.calls()) do
      local names_host = vim.iter(c.argv):any(function(a) -- --hostname <host>, --hostname=<host>, <host>/<owner>/<repo>
        return a == GHE_HOST or a == "--hostname=" .. GHE_HOST or vim.startswith(a, GHE_HOST .. "/")
      end)
      truthy(names_host, "a gh call that does not name " .. GHE_HOST .. ": gh " .. table.concat(c.argv, " "))
      truthy(table.concat(vim.list_slice(c.argv, 1, 2), " ") ~= "auth login", "lookout ran gh auth login")
    end
    eq({}, prompted, "prompts")
  end)

  for _, text in ipairs(ENCODING_CASES) do
    it(("FR-150: a reply whose text is exactly %q reaches gh's stdin JSON as that string, and no gh argv holds -F or -f"):format(text), function()
      new_world()
      local seen = capture_events()
      setup()
      reply_in_thread(seen, text)
      local call = wait_for(function()
        return first_call(OPS.reply)
      end, OPS.reply)
      assert_delivered_verbatim(call, text, "reply")
    end)
  end

  for _, text in ipairs(ENCODING_CASES) do
    it(("FR-150: a review body whose text is exactly %q reaches gh's stdin JSON as that string, and no gh argv holds -F or -f"):format(text), function()
      new_world()
      local seen = capture_events()
      setup()
      submit_review(open_review(seen, tostring(PR)), text)
      local call = wait_for(function()
        return first_call(OPS.submit)
      end, OPS.submit)
      assert_delivered_verbatim(call, text, "review body")
    end)
  end

  it("FR-150: NFR-001 :Review 7 returns before gh's PR detail answer arrives and the editor keeps running", function()
    local w = new_world()
    rescenario(w, { [OPS.detail] = { stdout = pr_detail(w), delay_ms = DELAY_MS, repeats = true } })
    setup()
    local o = observe(function()
      review(tostring(PR))
    end, gh_exit(OPS.detail), ":Review 7")
    assert_non_blocking(o, ":Review 7")
  end)

  it("FR-150: NFR-001 <C-s> in the reply area and <C-r> in the thread view each return before gh answers and the editor keeps running", function()
    local w = new_world()
    local seen = capture_events()
    setup()
    compose_reply(seen, "Done in the next push.")
    rescenario(w, {
      [OPS.reply] = { stdout = responses(w)[OPS.reply].stdout, delay_ms = DELAY_MS, repeats = true },
      [OPS.resolve] = { stdout = responses(w)[OPS.resolve].stdout, delay_ms = DELAY_MS, repeats = true },
    })
    local reply = observe(function()
      press("<C-s>")
    end, gh_exit(OPS.reply), "<C-s> (reply)")
    assert_non_blocking(reply, "<C-s> (reply)")
    local view = wait_for(editor_win, "the thread view after the reply")
    vim.api.nvim_set_current_win(view)
    local resolve = observe(function()
      press("<C-r>")
    end, gh_exit(OPS.resolve), "<C-r> (resolve)")
    assert_non_blocking(resolve, "<C-r> (resolve)")
  end)

  it("FR-150: NFR-001 confirming a submission returns before gh answers and the editor keeps running", function()
    local w = new_world()
    local seen = capture_events()
    setup()
    local panel = open_review(seen, tostring(PR))
    rescenario(w, { [OPS.submit] = { stdout = responses(w)[OPS.submit].stdout, delay_ms = DELAY_MS, repeats = true } })
    compose_submission(panel, "Looks right.")
    local o = observe(function()
      press("<C-s>")
    end, gh_exit(OPS.submit), "<C-s> (confirm the submission)")
    assert_non_blocking(o, "<C-s> (confirm the submission)")
  end)

  it("FR-150: NFR-001 :Review since <sha> returns before its git log exits and the editor keeps running", function()
    local w = new_world()
    setup()
    world.slow_git({ log = DELAY_MS })
    local o = observe(function()
      review("since", w.since)
    end, git_exit("log"), ":Review since")
    assert_non_blocking(o, ":Review since")
  end)

  it("FR-150: NFR-001 <leader>rb returns before its git blame exits and the editor keeps running", function()
    local w = new_world()
    setup()
    local buf = edit(w, FILE)
    vim.api.nvim_win_set_cursor(0, { 30, 0 })
    world.slow_git({ blame = DELAY_MS })
    local floats = #float_wins()
    local o = observe(function()
      press("<leader>rb")
    end, git_exit("blame"), "<leader>rb")
    assert_non_blocking(o, "<leader>rb")
    truthy(vim.api.nvim_buf_is_loaded(buf), "the working file stays loaded")
    wait_for(function()
      return #float_wins() > floats
    end, "the blame answer's float")
  end)
end)
