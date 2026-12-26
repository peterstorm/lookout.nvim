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
local driver = require("support.driver")
local closed = require("acceptance.support.closed_set")
local confinement = require("acceptance.support.confinement")
local nb = require("acceptance.support.nonblocking")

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
-- NFR-001: a dispatch returns within LIMITS.return_ms, and nonblocking's 10 ms timer never goes LIMITS.gap_ms
-- without firing while lookout works (both scaled for a loaded host, capped below DELAY_MS: support/budget.lua)
local LIMITS = require("support.budget").nfr001(DELAY_MS)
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
      data = { addPullRequestReview = { pullRequestReview = { id = "PRR_ct10_1", state = "COMMENTED", submittedAt = "2026-12-10T15:20:00Z", url = PR_URL .. "#pullrequestreview-1" } } },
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

-- support.driver: bounded waits answering the predicate's value (wait_for(what, pred, ms)), `:Review`
-- through the command dispatcher, keys as typed (mode "mx"), autocommands with modelines off.
local wait_for, settle, review, press = driver.wait_for, driver.settle, driver.review, driver.press

-- Dispatching -----------------------------------------------------------------------------------------------

---Opens a file of the repository in the current window (its BufEnter runs lookout's handler).
local function edit(w, rel)
  vim.api.nvim_cmd({ cmd = "edit", args = { w.repo:path(rel) } }, {})
  return vim.api.nvim_get_current_buf()
end

local function buf_enter(buf)
  driver.fire("BufEnter", buf)
end

local function focus_gained()
  driver.fire("FocusGained")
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
  wait_for((":Review %s's panel (LookoutReviewChanged what = panel)"):format(table.concat({ ... }, " ")), function()
    return panel_renders(seen) > before
  end)
  return wait_for("the review panel listing " .. FILE, panel_win)
end

---Opens the thread view from the panel's thread line; returns its reply area.
local function open_thread()
  -- the threads load after the panel first draws ("Threads  0 open · 0 resolved" until then): expanding
  -- the section before they arrive would list nothing
  local function holds(win, pattern, plain)
    for _, line in ipairs(buf_lines(vim.api.nvim_win_get_buf(win))) do
      if line:find(pattern, 1, plain) then
        return true
      end
    end
    return false
  end
  local function counted(win)
    for _, line in ipairs(buf_lines(vim.api.nvim_win_get_buf(win))) do
      local open, resolved = line:match("Threads%s+(%d+) open · (%d+) resolved")
      if open and tonumber(open) + tonumber(resolved) > 0 then
        return true
      end
    end
    return false
  end
  local panel = wait_for("the PR's thread to load into the panel", function()
    local win = panel_win()
    return win and (holds(win, "named constant", true) or counted(win)) and win
  end)
  if not holds(panel, "named constant", true) then -- a collapsed Threads section: <CR> on its heading expands it
    vim.api.nvim_set_current_win(panel)
    cursor_to(panel, "Threads")
    press("<CR>")
    panel = wait_for("the panel's Threads section to expand and list the thread", function()
      local win = panel_win()
      return win and holds(win, "named constant", true) and win
    end)
  end
  cursor_to(panel, "named constant")
  press("<CR>")
  return wait_for("the thread view's reply area (an acwrite lookout buffer)", editor_win)
end

---Replaces the text of the editor window with `text`, typed as a user types it.
local function type_text(win, text)
  require("acceptance.support.review_driver").type_text(text, { win = win })
end

---Opens the submit view from the panel and types `text` into its body editor: one <C-s> confirms it
---with the default event (Comment).
local function compose_submission(panel, text)
  vim.api.nvim_set_current_win(panel)
  press("s")
  type_text(wait_for("the submit view's body editor", editor_win), text)
end

---Submits a review of `text` from the panel through the submit view.
local function submit_review(panel, text)
  compose_submission(panel, text)
  press("<C-s>")
end

---Opens #7's review and its thread view, and types `text` into the reply area: one <C-s> posts it.
local function compose_reply(seen, text)
  open_review(seen, tostring(PR))
  type_text(open_thread(), text)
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

local messages = driver.messages

-- FR-071's closed set (support/closed_set.lua): kind templates, the line matcher, the set check.
local ANY, KINDS, matches_kind, kind_of, alternatives = closed.ANY, closed.KINDS, closed.matches_kind, closed.kind_of, closed.alternatives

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

local assert_closed_set = closed.assert_closed_set

---The lines so far that are lines of `template`'s kind.
local function lines_of(template)
  return vim.tbl_filter(function(m)
    return matches_kind(m, template)
  end, messages())
end

---Waits for the first line of `template`'s kind, lets a further line arrive, and asserts that the
---failure reached the user as exactly one line, drawn from the closed set. Returns that line.
local function expect_one_line(template, what)
  local found = wait_for(("a %s line (%s); notifications so far: %s"):format(template.kind, what, vim.inspect(messages())), function()
    return lines_of(template)[1]
  end)
  settle(SETTLE_MS)
  eq(1, #lines_of(template), ("%s lines after %s; notifications: %s"):format(template.kind, what, vim.inspect(messages())))
  assert_closed_set()
  return found
end

---The line for an error whose every field the scenario fixes: result.describe(e), exactly once.
local function expect_exact_line(e, what)
  local line = load_module("lookout.core.result").describe(e)
  wait_for(("the line %q (%s); notifications so far: %s"):format(line, what, vim.inspect(messages())), function()
    return vim.tbl_contains(messages(), line)
  end)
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

-- support/confinement.lua: the baseline taken before lookout runs, the check after it, and the git policy.
local files_under, UNREADABLE = confinement.files_under, confinement.UNREADABLE
local baseline, assert_confined = confinement.baseline, confinement.assert_confined

---Refs under refs/lookout/ of the world's working repository: name → OID.
local function lookout_refs(w)
  return confinement.lookout_refs(w.repo)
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

---support/nonblocking.lua's observer with this file's delay: runs `dispatch` with its 10 ms timer going,
---then the event loop until the delayed process has exited.
local function observe(dispatch, exits_at, what)
  return nb.observe(dispatch, exits_at, what, { delay_ms = DELAY_MS })
end

---NFR-001 within this file's limits: returned at once, before its process exited, the editor running.
local function assert_non_blocking(o, what)
  nb.assert_non_blocking(o, what, LIMITS)
end

---Runs `fn` with vim.uv.fs_fsync answering success at once, and restores it even when `fn` raises.
---@param fn fun()
local function without_disk_flush(fn)
  local fsync = vim.uv.fs_fsync
  vim.uv.fs_fsync = function()
    return true
  end
  local ok, err = pcall(fn)
  vim.uv.fs_fsync = fsync
  if not ok then
    error(err, 0)
  end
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
    wait_for("LookoutRefreshed", function()
      return seen.refreshed > 0
    end)
    wait_for("refs/lookout/pr/7 at PR #7's head", function()
      return lookout_refs(w)["refs/lookout/pr/7"] == w.head
    end)
    wait_for("LookoutOverlayChanged (the overlay drawn)", function()
      return seen.overlay > 0
    end)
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
    wait_for("refs/lookout/reviewed/7 at the reviewed head", function()
      return lookout_refs(w)["refs/lookout/reviewed/7"] == w.head
    end)
    review("close")
    wait_for("the review tab to close", function()
      return #vim.api.nvim_list_tabpages() == tabs
    end)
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
    local checkout = wait_for("a private checkout under " .. root, function()
      local entry
      for block in (w.repo:query({ "worktree", "list", "--porcelain" }) .. "\n"):gmatch("(.-)\n\n") do
        local path = block:match("^worktree ([^\n]+)")
        if path and vim.startswith(vim.fs.normalize(vim.fn.resolve(path)) .. "/", root) then
          entry = { path = path, head = block:match("\nHEAD (%x+)"), detached = block:find("\ndetached", 1, true) ~= nil }
        end
      end
      -- git worktree add registers the entry with an all-zero HEAD before the checkout writes the commit
      return entry and entry.head and not entry.head:match("^0+$") and entry or nil
    end)
    eq(w.head, checkout.head, "the private checkout's HEAD")
    eq(true, checkout.detached, "the private checkout is detached")
    wait_for("the review reopened checked out", function()
      return panel_renders(seen) > renders
    end)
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
    wait_for("refs/lookout/last-look/main at main's head", function()
      return lookout_refs(w)["refs/lookout/last-look/main"] == w.base
    end)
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
    wait_for(OPS.submit, function()
      return gh.count(OPS.submit) > 0
    end)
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
    wait_for("the second :Review refresh's rate_limited line", function()
      return #vim.tbl_filter(function(m)
        return m == line
      end, messages()) == 2
    end)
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

  it("FR-071: SC-008 reply_refused: resolving a thread GitHub refuses shows one reply_refused line for resolve carrying GitHub's reason", function()
    local reason = "Resource not accessible by integration"
    new_world({ [OPS.resolve] = graphql_error("FORBIDDEN", reason, { "resolveReviewThread" }) })
    local seen = capture_events()
    setup()
    open_review(seen, tostring(PR))
    vim.api.nvim_set_current_win(open_thread())
    press("<C-r>")
    local line = expect_one_line({ kind = "reply_refused", action = "resolve", reason = ANY }, "the refused resolve")
    truthy(line:find(reason, 1, true), "the reply_refused line names GitHub's reason: " .. line)
  end)

  it("FR-071: SC-008 reply_refused: unresolving a resolved thread GitHub refuses shows one reply_refused line for unresolve carrying GitHub's reason", function()
    local reason = "Resource not accessible by integration"
    local w = new_world()
    local threads = review_threads(w)
    local thread = threads.data.repository.pullRequest.reviewThreads.nodes[1]
    thread.isResolved, thread.viewerCanResolve, thread.viewerCanUnresolve = true, false, true
    rescenario(w, {
      [OPS.threads] = answer(threads),
      [OPS.unresolve] = graphql_error("FORBIDDEN", reason, { "unresolveReviewThread" }),
    })
    local seen = capture_events()
    setup()
    open_review(seen, tostring(PR))
    vim.api.nvim_set_current_win(open_thread())
    press("<C-r>")
    local line = expect_one_line({ kind = "reply_refused", action = "unresolve", reason = ANY }, "the refused unresolve")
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
    wait_for("the PR head fetched by an undelayed refresh", function()
      return seen.refreshed > 0 and lookout_refs(w)["refs/lookout/pr/7"] == w.head
    end)
    local slow = {}
    for _, sub in ipairs({ "diff", "diff-tree", "show", "log", "check-attr", "cat-file", "merge-base", "rev-list", "ls-tree" }) do
      slow[sub] = DELAY_MS
    end
    world.slow_git(slow)
    local before = #messages()
    review(tostring(PR))
    local template = { kind = "local_failed", op = ANY, detail = ANY }
    local line = wait_for(("a local_failed line; notifications so far: %s"):format(vim.inspect(messages())), function()
      return lines_of(template)[1]
    end)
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
    wait_for("LookoutRefreshed", function()
      return seen.refreshed > 0
    end)
    reply_in_thread(seen, "Thanks, fixed.")
    wait_for(OPS.reply, function()
      return gh.count(OPS.reply) > 0
    end)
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
      local call = wait_for(OPS.reply, function()
        return first_call(OPS.reply)
      end)
      assert_delivered_verbatim(call, text, "reply")
    end)
  end

  for _, text in ipairs(ENCODING_CASES) do
    it(("FR-150: a review body whose text is exactly %q reaches gh's stdin JSON as that string, and no gh argv holds -F or -f"):format(text), function()
      new_world()
      local seen = capture_events()
      setup()
      submit_review(open_review(seen, tostring(PR)), text)
      local call = wait_for(OPS.submit, function()
        return first_call(OPS.submit)
      end)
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
    local view = wait_for("the thread view after the reply", editor_win)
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
    local o
    -- This case bounds the wait for gh. The store also flushes the review file and its directory
    -- synchronously, for as long as the disk takes: a slow disk would fail the gap bound.
    without_disk_flush(function()
      o = observe(function()
        press("<C-s>")
      end, gh_exit(OPS.submit), "<C-s> (confirm the submission)")
    end)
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
    wait_for("the blame answer's float", function()
      return #float_wins() > floats
    end)
  end)
end)
