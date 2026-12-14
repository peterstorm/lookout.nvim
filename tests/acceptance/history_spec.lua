-- CT-9 acceptance: merged code, catch-up, interdiff and branch review (US9 to US13; AS-053 to AS-069,
-- FR-058, FR-060 to FR-064, FR-104, FR-107; AD-15, AD-17, AD-19, AD-20). Production path only: each
-- testcase calls the real `require("lookout").setup`, runs `:Review` through Neovim's command dispatcher
-- (nvim_cmd), presses keys through Neovim's input with mappings applied (nvim_feedkeys, "mx"), makes
-- every unsaved edit as AD-15 makes one (nvim_buf_set_lines, then TextChanged or TextChangedI through
-- nvim_exec_autocmds) and runs the event loop and the 150 ms debounce with vim.wait. git is real (behind
-- the logging shim); GitHub is the stand-in gh. No testcase calls a review, buffer or Session function.
--
-- The world is review_world's repository (tests/acceptance/support/review_world.lua: main, PR #142 open
-- in the origin), plus, where a case asks for it, this file's history on main:
--   base (main as review_world builds it)
--   ── #120 "Add login form" by carol: one commit on branch login (src/user.lua lines 3 and 7), merged
--      with a merge commit "Merge pull request #120 from lookout/login" by bob
--   ── #121 "Speed up util" by dave: one commit (src/util.lua line 4), merged the same way by erin
--   ── a direct push "Trim the old module" (src/old.lua line 4), no PR
-- all pushed; refs/pull/120/head and refs/pull/121/head point at the two PR commits in the origin.
--
-- The surface this contract freezes, beyond the plan's interfaces:
--   * LookoutCommitPrs (gh_query's commit→PRs read) takes the commit as the GraphQL variable `oid` and
--     reads data.repository.object.associatedPullRequests.nodes, shaped as
--     tests/fixtures/graphql/history/commit_prs.json (number, title, url, state, merged, mergedAt,
--     baseRefName, author.login). The stand-in answers it per `oid`; any other commit has no PR.
--   * The blame answer shows in a lookout float: for a PR its `#<n>` and title, for a commit its 7-char
--     SHA and subject. `o` there opens the review (the float is focused, as the peek float is).
--   * Panel headers (AD-19): a merged PR's lines name `merged by <who> · <age>` (`unknown` for a null
--     merger), a closed one's `closed without merging by <who> · <age>`; a commit review shows its 7-char
--     SHA and subject; a catch-up `<branch> · <from short>..<to short>`; a branch review
--     `<branch> → <merge-base short>`. Shorts are 7 characters; ages read `<n>d ago`.
--   * A catch-up panel shows each PR group as a line holding `#<n> <title>`, followed by that group's
--     file lines before the next group's line. File lines keep CT-5's form, at any indentation:
--     `<mark> <change> <path>` then `  +<added> −<removed>`.
--   * The open-PR `↻` line is exactly `↻ <n> commits since your last look [i]`; the interdiff's header
--     names a rebase with the word "rebased" and says it includes base-branch changes.
--   * The first catch-up's start choice is the native vim.ui.select (no telescope loaded); each entry
--     shows its merge's subject, and choosing a merge starts the catch-up with that merge included.
--   * `y` in the panel copies every local note of the review to the unnamed register as markdown, each
--     with `<path>:<line>` and its quoted code; an outdated note quotes its original code.
--   * Comment keys: bare `c` in object buffers; `<leader>rc` in the real files of branch and catch-up
--     reviews (AD-17). The composer saves with `:write`.

local world = require("support.world")
local gh = require("support.gh")
local rw = require("acceptance.support.review_world")

local WAIT = world.WAIT_MS
local DAY = 86400
local BASE_TIME = 1765411200 -- 2025-12-11T00:00:00Z
local T120 = BASE_TIME + 2 * 3600 -- #120 merged (tests/fixtures/graphql/history/commit_prs.json's mergedAt)
local T121 = BASE_TIME + 3 * 3600
local OID_VAR = "oid"
local COMMIT_PRS_FIXTURE = "graphql/history/commit_prs.json"
local BRANCH = "feature/notes" -- the branch without a PR
local REVIEWED = "refs/lookout/reviewed/" .. rw.PR
local OPS = {
  reply = "LookoutAddPullRequestReviewThreadReply",
  submit = "LookoutAddPullRequestReview",
  my_reviews = "LookoutMyReviews",
}
local iso, texts = rw.iso, rw.texts

-- Content (pure) -------------------------------------------------------------------------------------------

local function numbered(prefix, n, overrides)
  local lines = {}
  for i = 1, n do
    lines[i] = overrides and overrides[i] or ("local %s%d = %d"):format(prefix, i, i)
  end
  return lines
end

local USER_120 = numbered("u", 20, { [3] = 'local u3 = "login"', [7] = 'local u7 = "form"' })
local UTIL_121 = numbered("t", 10, { [4] = "local t4 = 44" })
local OLD_D1 = numbered("o", 10, { [4] = "local o4 = 44" })
local NOTES = numbered("n", 5)
local UTIL_BRANCH = numbered("t", 10, { [2] = 'local t2 = "two"' })

-- Dispatching (the production seams) ------------------------------------------------------------------------

---The real setup (lua/lookout/init.lua): real ports and wiring.
local function setup(w)
  require("lookout").setup(w:setup_opts())
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Keys through Neovim's input queue, mappings applied ("mx": remap, execute now).
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---An unsaved edit as AD-15 makes one: the lines change, then Neovim's TextChanged (or TextChangedI)
---runs lookout's handler and its debounce.
local function edit_buffer(buf, first, last, lines, event)
  vim.api.nvim_buf_set_lines(buf, first, last, false, lines)
  vim.api.nvim_exec_autocmds(event or "TextChanged", { buffer = buf, modeline = false })
end

---Runs the event loop until pred() holds, or fails naming `what`.
local function wait_for(what, pred, ms)
  if not vim.wait(ms or WAIT, pred, 10) then
    error("timed out waiting for " .. what, 2)
  end
end

---Runs the event loop until get() equals `expected`, then asserts it.
local function wait_eq(what, expected, get, ms)
  vim.wait(ms or WAIT, function()
    return vim.deep_equal(expected, get())
  end, 10)
  eq(expected, get(), what)
end

---Runs the event loop for `ms` with nothing to wait for.
local function settle(ms)
  vim.wait(ms or 300, function()
    return false
  end, 10)
end

-- Reading the screen and the repository -----------------------------------------------------------------------

local function find_plain(lines, needle)
  for i, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      return i
    end
  end
  return nil
end

local function panel_has(needle)
  return rw.panel() ~= nil and find_plain(rw.panel_lines(), needle) ~= nil
end

---Waits for the current tab's panel to hold `needle` (polled from before the tab exists).
local function wait_panel(needle)
  wait_for("a review panel showing " .. needle, function()
    return panel_has(needle)
  end)
end

local function panel_text()
  return rw.panel() and table.concat(rw.panel_lines(), "\n") or ""
end

---A panel file line at any indentation: `<mark> <change> <path>` (mark ✓, • or a space).
---@return { status: "viewed"|"changed"|"unviewed", change: string, path: string }?
local function file_line(line)
  local rest = line:match("^%s+(.+)$")
  if rest == nil then
    return nil
  end
  local status = "unviewed"
  if vim.startswith(rest, "✓ ") then
    status, rest = "viewed", rest:sub(#"✓ " + 1)
  elseif vim.startswith(rest, "• ") then
    status, rest = "changed", rest:sub(#"• " + 1)
  end
  local change, path = rest:match("^([AMDRC]) (%S+)")
  if change == nil or not path:find("[/%.]") then
    return nil
  end
  return { status = status, change = change, path = path }
end

---The row of a path's first file line.
local function path_row(lines, path)
  for i, line in ipairs(lines) do
    local f = file_line(line)
    if f and f.path == path then
      return i
    end
  end
  return nil
end

---The distinct paths of the panel's file lines, sorted (none while the tab has no panel).
local function listed(lines)
  local seen, out = {}, {}
  for _, line in ipairs(lines or (rw.panel() and rw.panel_lines()) or {}) do
    local f = file_line(line)
    if f and not seen[f.path] then
      seen[f.path] = true
      out[#out + 1] = f.path
    end
  end
  table.sort(out)
  return out
end

local function status_of(path)
  if rw.panel() == nil then
    return nil
  end
  local lines = rw.panel_lines()
  local row = path_row(lines, path)
  return row and file_line(lines[row]).status
end

---True when the line holding `header` (a catch-up group) is followed by `path`'s file line before any
---other group line (a line holding `#<n> ` that is not a file line).
local function group_holds(lines, header, path)
  local row = find_plain(lines, header)
  if row == nil then
    return false
  end
  for i = row + 1, #lines do
    local f = file_line(lines[i])
    if f and f.path == path then
      return true
    end
    if not f and lines[i]:find("#%d+ ") then
      return false
    end
  end
  return false
end

local function float_text(f)
  local title = vim.api.nvim_win_get_config(f.win).title
  local parts = {}
  if type(title) == "string" then
    parts[1] = title
  elseif type(title) == "table" then
    for _, chunk in ipairs(title) do
      parts[#parts + 1] = type(chunk) == "table" and chunk[1] or tostring(chunk)
    end
  end
  return table.concat(parts) .. "\n" .. table.concat(f.lines, "\n")
end

---The first lookout float whose title or lines hold `needle`.
local function float_showing(needle)
  for _, f in ipairs(rw.floats()) do
    if f.safe and float_text(f):find(needle, 1, true) then
      return f
    end
  end
  return nil
end

local function wait_float(needle)
  wait_for("a lookout float showing " .. needle, function()
    return float_showing(needle) ~= nil
  end)
  return assert(float_showing(needle))
end

local function all_floats_text()
  local parts = {}
  for _, f in ipairs(rw.floats()) do
    parts[#parts + 1] = float_text(f)
  end
  return table.concat(parts, "\n")
end

---Closes every float of the current tab (a user's <Esc> or q), leaving the cursor in a normal window.
local function close_floats()
  for _, f in ipairs(rw.floats()) do
    pcall(vim.api.nvim_win_close, f.win, true)
  end
end

---A lookout-safe `acwrite` window of the current tab: the thread view's reply area or the submit view's
---body editor.
local function editor_win()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if rw.is_safe(buf) and vim.bo[buf].buftype == "acwrite" then
      return win
    end
  end
  return nil
end

---Replaces the text of an editor window, typed as a user types it.
local function type_text(win, text)
  vim.api.nvim_set_current_win(win)
  press('gg"_dGi' .. text .. "<Esc>")
end

---Types `text` into the composer that just opened and saves it with :write.
local function compose(text)
  wait_for("the composer float", rw.in_float)
  press("<Esc>ggcG" .. text .. "<Esc>")
  vim.api.nvim_cmd({ cmd = "write" }, {})
  if rw.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

---The value of a ref, or "" when it does not exist.
local function ref_at(w, name)
  return vim.trim((w.repo:query({ "rev-parse", "--verify", "-q", name }, { allow_failure = true })))
end

local function reviewed_refs(w)
  return vim.split(vim.trim(w.repo:query({ "for-each-ref", "--format=%(refname)", "refs/lookout/reviewed/" })), "\n", { trimempty = true })
end

local function last_look(w, branch)
  return ref_at(w, "refs/lookout/last-look/" .. branch)
end

---How many logged gh calls named a GraphQL mutation lookout posts to GitHub.
local function mutations()
  local n = 0
  for _, op in ipairs(rw.MUTATIONS) do
    n = n + gh.count(op)
  end
  return n
end

local function commit_prs_calls()
  return gh.count(rw.OPS.commit_prs)
end

---The texts the vim.ui.select stand-in's choice shows (format_item when given).
local function select_texts(sel)
  return vim.tbl_map(function(item)
    if sel.opts.format_item then
      return sel.opts.format_item(item)
    elseif type(item) == "string" then
      return item
    elseif type(item) == "table" and type(item.text) == "string" then
      return item.text
    end
    return vim.inspect(item)
  end, sel.items)
end

-- The world ---------------------------------------------------------------------------------------------------

---@class history.History
---@field base string  main before the history
---@field x120 string  #120's commit
---@field m120 string  #120's merge commit on main
---@field x121 string
---@field m121 string
---@field d1 string    the direct push: main's head

---@param n integer
---@param title string
---@param author string
---@param branch string
---@param head string
---@param base string
---@param merged_by string|userdata
---@param merged_at integer
---@return review_world.Pr
local function merged_pr(n, title, author, branch, head, base, merged_by, merged_at)
  return {
    number = n,
    title = title,
    body = title .. ".",
    author = author,
    head_ref = branch,
    base_ref = "main",
    head = head,
    base = base,
    commits = { head },
    files = {},
    checks = "SUCCESS",
    state = "MERGED",
    merged_by = merged_by,
    merged_at = merged_at,
    is_draft = false,
    viewer_did_author = false,
    updated_at = merged_at,
    threads = {},
  }
end

---Merges `branch` into main with GitHub's merge-commit message, at `at`, and deletes the branch.
local function merge_into_main(r, branch, n, at)
  r:checkout("main")
  local date = ("%d +0000"):format(at)
  r:git(
    { "merge", "-q", "--no-ff", "--no-edit", "-m", ("Merge pull request #%d from lookout/%s"):format(n, branch), branch },
    { env = { GIT_AUTHOR_DATE = date, GIT_COMMITTER_DATE = date } }
  )
  r:git({ "branch", "-q", "-d", branch })
  return r:rev("main")
end

---Builds this file's history on main (see the header) and adds #120 and #121 to the model.
---@param w review_world.World
---@return history.History
local function build_history(w)
  local r = w.repo
  local h = { base = r:rev("main") }
  r:checkout("login", { create = true })
  h.x120 = r:commit(texts({ ["src/user.lua"] = USER_120 }), "Add login form", { date = T120 - 600 })
  h.m120 = merge_into_main(r, "login", 120, T120)
  r:checkout("speed", { create = true })
  h.x121 = r:commit(texts({ ["src/util.lua"] = UTIL_121 }), "Speed up util", { date = T121 - 600 })
  h.m121 = merge_into_main(r, "speed", 121, T121)
  h.d1 = r:commit(texts({ ["src/old.lua"] = OLD_D1 }), "Trim the old module", { date = T121 + 600 })
  r:push("main")
  r:origin_git({ "update-ref", "refs/pull/120/head", h.x120 })
  r:origin_git({ "update-ref", "refs/pull/121/head", h.x121 })
  w.prs[120] = merged_pr(120, "Add login form", "carol", "login", h.x120, h.base, "bob", T120)
  w.prs[121] = merged_pr(121, "Speed up util", "dave", "speed", h.x121, h.m120, "erin", T121)
  return h
end

---The stand-in's LookoutCommitPrs answers: #120's commits get the fixture (a backport PR first, then
---#120), #121's their PR, any other commit none.
---@param w review_world.World
---@param h history.History?
local function commit_prs_answers(w, h)
  local out = {}
  if h then
    for _, oid in ipairs({ h.x120, h.m120 }) do
      out[#out + 1] = { stdout = fixture(COMMIT_PRS_FIXTURE), when = { [OID_VAR] = oid }, repeats = true }
    end
    for _, oid in ipairs({ h.x121, h.m121 }) do
      out[#out + 1] = { stdout = rw.commit_prs_body({ rw.commit_pr_node(w:pr(121)) }), when = { [OID_VAR] = oid }, repeats = true }
    end
  end
  out[#out + 1] = { stdout = rw.commit_prs_body({}), repeats = true }
  return out
end

---GitHub's answers to the review-work mutations on #142 (reply, submission) and my-reviews reads.
local function mutation_answers()
  local url = rw.URL .. "/pull/" .. rw.PR
  return {
    [OPS.reply] = {
      {
        stdout = {
          data = {
            addPullRequestReviewThreadReply = {
              comment = {
                id = "PRRC_9001",
                databaseId = 9001,
                body = "Fixed, thanks.",
                author = { login = rw.VIEWER },
                createdAt = iso(BASE_TIME + 7200),
                url = url .. "#discussion_r9001",
              },
            },
          },
        },
        repeats = true,
      },
    },
    [OPS.submit] = {
      {
        stdout = {
          data = {
            addPullRequestReview = {
              pullRequestReview = { id = "PRR_9002", databaseId = 9002, state = "COMMENTED", url = url .. "#pullrequestreview-9002" },
            },
          },
        },
        repeats = true,
      },
    },
    [OPS.my_reviews] = { { stdout = { data = { repository = { pullRequest = { reviews = { nodes = {} } } } } }, repeats = true } },
  }
end

---@class history.Case
---@field w review_world.World
---@field h history.History?
---@field extra table   stand-in responses by key over the case's own
local Case = {}
Case.__index = Case

---Points the stand-in gh at the model as it is now (a fresh call log).
function Case:serve()
  local responses = mutation_answers()
  responses[rw.OPS.commit_prs] = commit_prs_answers(self.w, self.h)
  self.w:serve({ responses = vim.tbl_extend("force", responses, self.extra) })
end

---A later Neovim session: lookout unloaded, the editor back to one empty tab, the stand-in re-served,
---Neovim entering the repository, setup again. Only disk state crosses.
function Case:session()
  world.restart()
  world.reset()
  self:serve()
  self.w:enter()
  setup(self.w)
end

---@param opts { history: boolean?, threads: boolean?, before: fun(c: history.Case)?, extra: table? }?
---@return history.Case
local function start(opts)
  opts = opts or {}
  local w = rw.new()
  local c = setmetatable({ w = w, extra = opts.extra or {} }, Case)
  if opts.history then
    c.h = build_history(w)
  end
  if opts.threads then
    w:with_threads()
  end
  if opts.before then
    opts.before(c)
  end
  c:serve()
  w:enter()
  setup(w)
  return c
end

---Checks out BRANCH (no PR) from main and commits "Add notes module" on it: src/notes.lua added,
---src/util.lua line 2 changed. Returns the merge base with main.
---@param w review_world.World
---@return string
local function on_branch(w)
  local base = w.repo:rev("main")
  w.repo:checkout(BRANCH, { create = true })
  w.repo:commit(texts({ ["src/notes.lua"] = NOTES, ["src/util.lua"] = UTIL_BRANCH }), "Add notes module")
  return base
end

-- Acting in the editor ------------------------------------------------------------------------------------------

---Opens a working-tree file in the current window (its BufEnter runs lookout's handlers).
local function edit(w, rel)
  vim.cmd.edit(vim.fn.fnameescape(w:path(rel)))
  return vim.api.nvim_get_current_buf()
end

---`<leader>rb` on a line of a working-tree file.
local function blame(w, rel, line)
  edit(w, rel)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  press("<leader>rb")
end

---`o` in a float (focusing it first, as a user would).
local function open_from(f)
  if vim.api.nvim_get_current_win() ~= f.win then
    vim.api.nvim_set_current_win(f.win)
  end
  press("o")
end

---`:Review <n>` for a PR of the model; waits for its panel (line 1 `#<n> <title>`, a Files section).
local function open_pr(c, n)
  local pr = c.w:pr(n)
  review(tostring(pr.number))
  local first = ("#%d %s"):format(pr.number, pr.title)
  wait_for("the review panel of #" .. pr.number, function()
    if rw.panel() == nil then
      return false
    end
    local lines = rw.panel_lines()
    return lines[1] == first and rw.section(lines, "Files") ~= nil
  end)
end

local function focus_path(path)
  local win = assert(rw.panel(), "no review panel in the current tab")
  local row = path_row(rw.panel_lines(), path)
  if row == nil then
    error(("the panel lists no %s:\n%s"):format(path, panel_text()), 2)
  end
  rw.focus(win, row)
end

---<CR> on a file's panel line; waits for the pane to show it. Returns the pane's window and buffer.
local function open_file(path)
  focus_path(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
  end)
  local win, buf = rw.pane()
  return assert(win), assert(buf)
end

---<Space> on a file's panel line; waits for it to show as viewed.
local function mark_viewed(path)
  focus_path(path)
  press("<Space>")
  wait_for(path .. " viewed", function()
    return status_of(path) == "viewed"
  end)
end

---A local note through the comment key on a line of the pane.
local function note(win, line, text, key)
  rw.focus(win, line)
  press(key or "c")
  compose(text)
end

---`y` in the panel; returns the unnamed register. With `expect`, presses again until the copy holds it
---(or the wait ends); without, presses once and lets it settle.
local function copy_notes(expect)
  local text = ""
  local deadline = vim.uv.hrtime() / 1e6 + WAIT
  repeat
    vim.fn.setreg('"', "")
    rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
    press("y")
    vim.wait(expect and 150 or 300, function()
      return expect ~= nil and vim.fn.getreg('"') ~= ""
    end, 10)
    text = vim.fn.getreg('"')
  until expect == nil or text:find(expect, 1, true) ~= nil or vim.uv.hrtime() / 1e6 > deadline
  return text
end

local function close_tab()
  rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
  press("q")
  wait_for("the review tab closed", function()
    return #vim.api.nvim_list_tabpages() == 1
  end)
end

---Pushes three commits on #142 (src/util.lua twice, src/token.lua once) and re-serves the stand-in.
local function push_three(c)
  local util = rw.lines("head", "src/util.lua")
  util[3] = "local t3 = 33"
  c.w:push({ ["src/util.lua"] = util }, "Tune util")
  local token = rw.lines("head", "src/token.lua")
  token[1] = "local k1 = 100"
  c.w:push({ ["src/token.lua"] = token }, "Tune token")
  util[9] = "local t9 = 99"
  c.w:push({ ["src/util.lua"] = util }, "Tune util again")
end

local SINCE_3 = "^↻ 3 commits since your last look %[i%]$"

local function has_line(pattern)
  return rw.panel() ~= nil and rw.find(rw.panel_lines(), pattern) ~= nil
end

---After review work at #142's head `head`: the ref is that head; three pushes later, a new session's
---`:Review 142` shows `↻ 3 commits since your last look [i]`, and `i` lists only what those changed.
local function assert_recorded(c, head)
  wait_eq(REVIEWED .. " at the tab's head", head, function()
    return ref_at(c.w, REVIEWED)
  end)
  push_three(c)
  c:session()
  open_pr(c)
  wait_for("the ↻ line", function()
    return has_line(SINCE_3)
  end)
  rw.focus(assert(rw.panel()), 1)
  press("i")
  wait_eq("the interdiff's files", { "src/token.lua", "src/util.lua" }, listed)
end

-- US9: which PR introduced a line --------------------------------------------------------------------------------

describe("blame to PR", function()
  it("AS-053: <leader>rb on a line last changed by PR #120's commit shows #120 in the float, and o opens a review of #120", function()
    local c = start({ history = true })
    blame(c.w, "src/user.lua", 3)
    local f = wait_float("#120")
    truthy(float_text(f):find("Add login form", 1, true), "the float names #120's title:\n" .. float_text(f))
    open_from(f)
    wait_for("the review of #120", function()
      return rw.panel() ~= nil and rw.panel_lines()[1] == "#120 Add login form"
    end)
    wait_panel("merged by bob")
    eq({ "src/user.lua" }, listed(), "#120's files")
  end)

  it("FR-060: the PR merged into the default branch is chosen over a backport PR into another branch holding the same commit", function()
    local c = start({ history = true })
    blame(c.w, "src/user.lua", 7)
    local f = wait_float("#120")
    eq(nil, float_text(f):find("#125", 1, true), "not the backport into release/1.x:\n" .. float_text(f))
    local calls = vim.tbl_filter(function(call)
      return call.operationName == rw.OPS.commit_prs
    end, gh.calls())
    eq(1, #calls, "one commit→PR lookup")
    eq(c.h.x120, (calls[1].variables or {})[OID_VAR], "asked for the line's last commit")
  end)

  it("AS-054: <leader>rb on a line from a direct push shows the commit, and o opens a review of that commit", function()
    local c = start({ history = true })
    blame(c.w, "src/old.lua", 4)
    local f = wait_float(rw.short(c.h.d1))
    truthy(float_text(f):find("Trim the old module", 1, true), "the float names the commit's subject:\n" .. float_text(f))
    eq(nil, float_text(f):find("#%d+"), "no PR in the float:\n" .. float_text(f))
    open_from(f)
    wait_panel("Trim the old module")
    truthy(panel_has(rw.short(c.h.d1)), "the commit review names its SHA:\n" .. panel_text())
    eq({ "src/old.lua" }, listed(), "the commit's files")
  end)

  it("AS-055: looking up another line of the same commit asks GitHub nothing, in this session and the next", function()
    local c = start({ history = true })
    blame(c.w, "src/user.lua", 3)
    wait_float("#120")
    eq(1, commit_prs_calls(), "the first lookup asks GitHub once")
    close_floats()
    blame(c.w, "src/user.lua", 7)
    wait_float("#120")
    settle()
    eq(1, commit_prs_calls(), "line 7 comes from the same commit: no second lookup")

    c:session()
    blame(c.w, "src/user.lua", 3)
    wait_float("#120")
    settle()
    eq(0, commit_prs_calls(), "a later session asks GitHub nothing")
  end)

  it("FR-104: a remembered commit→PR answer is used in a later session even while GitHub fails", function()
    local c = start({ history = true })
    blame(c.w, "src/user.lua", 3)
    wait_float("#120")
    c.extra[rw.OPS.commit_prs] = {
      { stdout = "", stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", exit = 1, repeats = true },
    }
    c:session()
    blame(c.w, "src/user.lua", 7)
    wait_float("#120")
    settle()
    eq(0, commit_prs_calls(), "no lookup: the answer is remembered by commit")
  end)

  -- GitHub failing is not "no PR" (FR-060's fallback to the commit is for a commit GitHub associates with
  -- none): the blame ends in one visible error and no answer (NFR-022), never a guessed commit card.
  it("NFR-022: <leader>rb on a never-looked-up commit while GitHub fails shows one error line naming the failure, no answer float and no Lua error", function()
    local c = start({
      history = true,
      extra = {
        [rw.OPS.commit_prs] = {
          { stdout = "", stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", exit = 1, repeats = true },
        },
      },
    })
    vim.v.errmsg = ""
    blame(c.w, "src/user.lua", 3)
    wait_for("one notification", function()
      return #world.notifications() >= 1
    end)
    settle()
    local notes = world.notifications()
    eq(1, #notes, "one line: " .. vim.inspect(notes))
    eq(vim.log.levels.ERROR, notes[1].level, "at ERROR")
    truthy(notes[1].msg:find("502", 1, true), "names GitHub's failure: " .. notes[1].msg)
    eq(1, commit_prs_calls(), "asked GitHub once, no retry")
    eq({}, rw.floats(), "no answer float:\n" .. all_floats_text())
    eq("", vim.v.errmsg, "no Lua error")

    c.extra[rw.OPS.commit_prs] = nil
    c:session()
    blame(c.w, "src/user.lua", 3)
    wait_float("#120")
    eq(1, commit_prs_calls(), "the failure was not remembered: a later session asks again")
  end)

  it("FR-060: <leader>rb on an unsaved line asks GitHub nothing and shows the line as not committed, with no error", function()
    local c = start({ history = true })
    local buf = edit(c.w, "src/user.lua")
    edit_buffer(buf, 2, 2, { "local unsaved = true" })
    vim.v.errmsg = ""
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<leader>rb")
    local f = wait_float("not committed yet")
    eq(nil, float_text(f):find("#%d+"), "no PR in the float:\n" .. float_text(f))
    settle()
    eq(0, commit_prs_calls(), "no commit→PR lookup")
    eq({}, world.notifications(), "no notification")
    eq("", vim.v.errmsg, "no Lua error")
  end)
end)

-- US10: merged PRs, closed PRs and single commits -------------------------------------------------------------

describe("merged, closed and commit reviews", function()
  it("AS-056: :Review 120 on a merged PR shows merged by bob · 3d ago, read-only files and Comment as the only submission option", function()
    local c = start({ history = true })
    world.set_time(T120 + 3 * DAY + 600)
    open_pr(c, 120)
    wait_panel("merged by bob · 3d ago")
    local _, buf = open_file("src/user.lua")
    eq(false, vim.bo[buf].modifiable, "a merged PR's file is read-only")
    rw.focus(assert(rw.panel()), 1)
    press("s")
    wait_float("Comment")
    local shown = all_floats_text()
    eq(nil, shown:find("Approve", 1, true), "no Approve:\n" .. shown)
    eq(nil, shown:find("Request changes", 1, true), "no Request changes:\n" .. shown)
  end)

  it("AS-056: a merged PR whose merger GitHub reports as null shows merged by unknown · 3d ago", function()
    local c = start({
      history = true,
      before = function(c0)
        c0.w:pr(120).merged_by = vim.NIL
      end,
    })
    world.set_time(T120 + 3 * DAY + 600)
    open_pr(c, 120)
    wait_panel("merged by unknown · 3d ago")
  end)

  ---Closed, unmerged PR #130 by dave (src/util.lua line 5), closed by carol, with one open thread.
  local function with_closed(c)
    local w = c.w
    local util = rw.lines("base", "src/util.lua")
    util[5] = 'local t5 = "five"'
    local head = w.repo:pr_head(130, { files = texts({ ["src/util.lua"] = util }), message = "Rewrite util", branch = "legacy" })
    w.prs[130] = {
      number = 130,
      title = "Rewrite util",
      body = "Rewrites util.",
      author = "dave",
      head_ref = "legacy",
      base_ref = "main",
      head = head,
      base = w.repo:rev("main"),
      commits = { head },
      files = {},
      checks = "SUCCESS",
      state = "CLOSED",
      closed_by = "carol",
      closed_at = BASE_TIME + 4 * 3600,
      is_draft = false,
      viewer_did_author = false,
      updated_at = BASE_TIME + 4 * 3600,
      threads = {
        {
          id = "PRRT_closed",
          path = "src/util.lua",
          line = 5,
          resolved = false,
          author = "bob",
          body = "why drop the cache here?",
          database_id = 1301,
          url = rw.URL .. "/pull/130#discussion_r1301",
        },
      },
    }
  end

  it("AS-059: :Review 130 on a PR closed without merging opens read-only with its header, its threads and Comment only", function()
    local c = start({ before = with_closed })
    world.set_time(BASE_TIME + 4 * 3600 + 2 * DAY + 600)
    open_pr(c, 130)
    wait_panel("closed without merging by carol · 2d ago")
    wait_panel("why drop the cache here?") -- its thread is visible
    local _, buf = open_file("src/util.lua")
    eq(false, vim.bo[buf].modifiable, "a closed PR's file is read-only")
    rw.focus(assert(rw.panel()), 1)
    press("s")
    wait_float("Comment")
    local shown = all_floats_text()
    eq(nil, shown:find("Approve", 1, true), "no Approve:\n" .. shown)
    eq(nil, shown:find("Request changes", 1, true), "no Request changes:\n" .. shown)
  end)

  it("FR-063: review work in merged and closed PR reviews records no reviewed head", function()
    local c = start({ history = true, before = with_closed })
    open_pr(c, 120)
    mark_viewed("src/user.lua")
    close_tab()
    open_pr(c, 130)
    mark_viewed("src/util.lua")
    settle()
    eq({}, reviewed_refs(c.w), "no refs/lookout/reviewed/*")
  end)

  it("AS-057: :Review <sha> shows that commit's changes with its message in the header", function()
    local c = start({ history = true })
    review(c.h.x121)
    wait_panel("Speed up util")
    local lines = rw.panel_lines()
    local files_row = rw.section(lines, "Files") or path_row(lines, "src/util.lua")
    local subject_row = find_plain(lines, "Speed up util")
    truthy(files_row and subject_row < files_row, "the subject is in the header, above the files:\n" .. panel_text())
    truthy(find_plain(lines, rw.short(c.h.x121)), "the header names the commit:\n" .. panel_text())
    eq({ "src/util.lua" }, listed(), "the commit's files")
    local _, buf = open_file("src/util.lua")
    wait_for("line 4 shown as added", function()
      return rw.line_highlighted(buf, 4, "DiffAdd")
    end)
    eq(false, rw.line_highlighted(buf, 3, "DiffAdd"), "an unchanged line is not")
  end)

  it("AS-058: a comment in a direct-push commit review is a local note, and y copies it as markdown with path:line and the quoted code", function()
    local c = start({ history = true })
    review(c.h.d1)
    wait_panel("Trim the old module")
    local win = open_file("src/old.lua")
    note(win, 4, "why 44 here?")
    local copied = copy_notes("why 44 here?")
    truthy(copied:find("src/old.lua:4", 1, true), "path:line in the copy:\n" .. copied)
    truthy(copied:find("local o4 = 44", 1, true), "the quoted code in the copy:\n" .. copied)
    truthy(copied:find("why 44 here?", 1, true), "the note in the copy:\n" .. copied)
  end)

  it("FR-058: local notes on a target without a PR never reach GitHub, and y copies every one of them", function()
    local c = start({ history = true })
    review(c.h.d1)
    wait_panel("Trim the old module")
    local win = open_file("src/old.lua")
    note(win, 4, "first note")
    note(win, 9, "second note")
    local copied = copy_notes("second note")
    truthy(copied:find("first note", 1, true), "both notes in the copy:\n" .. copied)
    truthy(copied:find("src/old.lua:9", 1, true), "the second note's path:line:\n" .. copied)
    truthy(copied:find("local o9 = 9", 1, true), "the second note's code:\n" .. copied)
    settle()
    eq(0, mutations(), "no GitHub mutation")
  end)

  it("FR-107: a commit review's notes are found again by its SHA in a later session", function()
    local c = start({ history = true })
    review(c.h.d1)
    wait_panel("Trim the old module")
    note(open_file("src/old.lua"), 4, "kept across sessions")
    copy_notes("kept across sessions")
    c:session()
    review(c.h.d1)
    wait_panel("Trim the old module")
    local copied = copy_notes("kept across sessions")
    truthy(copied:find("kept across sessions", 1, true), "the note is back:\n" .. copied)
    truthy(copied:find("src/old.lua:4", 1, true), "at its line:\n" .. copied)
  end)
end)

-- US11: catch up on what landed since the last look --------------------------------------------------------------

describe("catch-up", function()
  local function range(branch, from, to)
    return ("%s · %s..%s"):format(branch, rw.short(from), rw.short(to))
  end

  it("AS-060: :Review on the default branch after an earlier catch-up covers last look..head, each merged PR a section with its files", function()
    local c = start({
      history = true,
      before = function(c0)
        c0.w.repo:git({ "update-ref", "refs/lookout/last-look/main", c0.h.m120 })
      end,
    })
    review()
    wait_panel(range("main", c.h.m120, c.h.d1))
    local lines = rw.panel_lines()
    truthy(group_holds(lines, "#121 Speed up util", "src/util.lua"), "#121's section holds its file:\n" .. panel_text())
    eq(nil, find_plain(lines, "#120 Add login form"), "#120 landed before the last look:\n" .. panel_text())
    eq({ "src/old.lua", "src/util.lua" }, listed(lines), "the range's files: #121's and the direct push's")
  end)

  it("AS-061: the first :Review on a branch asks for a start point among recent merges; choosing #120 catches up from it", function()
    local c = start({ history = true })
    review()
    wait_for("the start-point choice", function()
      return #world.selects() > 0
    end)
    local sel = world.selects()[1]
    local shown = select_texts(sel)
    local at120
    for i, text in ipairs(shown) do
      if text:find("#120", 1, true) then
        at120 = i
      end
    end
    truthy(at120, "#120's merge is offered:\n" .. table.concat(shown, "\n"))
    truthy(vim.iter(shown):any(function(t)
      return t:find("#121", 1, true) ~= nil
    end), "#121's merge is offered:\n" .. table.concat(shown, "\n"))
    sel.choose(at120)
    wait_panel(range("main", c.h.base, c.h.d1))
    local lines = rw.panel_lines()
    truthy(group_holds(lines, "#120 Add login form", "src/user.lua"), "#120's section:\n" .. panel_text())
    truthy(group_holds(lines, "#121 Speed up util", "src/util.lua"), "#121's section:\n" .. panel_text())
    eq(false, group_holds(lines, "#120 Add login form", "src/util.lua"), "#121's file is not under #120:\n" .. panel_text())
  end)

  it("FR-062: once a catch-up was marked done, the next :Review asks for no start point", function()
    local c = start({ history = true })
    review("since", c.h.m120)
    wait_panel(range("main", c.h.m120, c.h.d1))
    review("done")
    wait_eq("the last-look point", c.h.d1, function()
      return last_look(c.w, "main")
    end)
    close_tab()
    c.w.repo:commit(texts({ ["src/user.lua"] = numbered("u", 20, { [15] = "local u15 = 150" }) }), "Tune user")
    review()
    wait_panel(range("main", c.h.d1, c.w.repo:rev("main")))
    eq(0, #world.selects(), "no start-point choice")
  end)

  it("AS-062: :Review done moves the last-look point to the reviewed head, and the next catch-up starts there", function()
    local c = start({ history = true })
    review("since", c.h.base)
    wait_panel(range("main", c.h.base, c.h.d1))
    review("done")
    wait_eq("the last-look point", c.h.d1, function()
      return last_look(c.w, "main")
    end)
    close_tab()
    local d2 = c.w.repo:commit(texts({ ["src/user.lua"] = numbered("u", 20, { [15] = "local u15 = 150" }) }), "Tune user")
    review()
    wait_panel(range("main", c.h.d1, d2))
    eq({ "src/user.lua" }, listed(), "only what landed after the last look")
  end)

  it("AS-062: D in the catch-up panel moves the last-look point to the reviewed head", function()
    local c = start({ history = true })
    review("since", c.h.base)
    wait_panel(range("main", c.h.base, c.h.d1))
    rw.focus(assert(rw.panel()), 1)
    press("D")
    wait_eq("the last-look point", c.h.d1, function()
      return last_look(c.w, "main")
    end)
  end)

  it("FR-061: marking a catch-up done moves the point to the head it reviewed, not to a head that landed while it was open", function()
    local c = start({ history = true })
    review("since", c.h.m120)
    wait_panel(range("main", c.h.m120, c.h.d1))
    local d2 = c.w.repo:commit(texts({ ["src/user.lua"] = numbered("u", 20, { [15] = "local u15 = 150" }) }), "Tune user")
    review("done")
    wait_eq("the last-look point at the reviewed head", c.h.d1, function()
      return last_look(c.w, "main")
    end)
    close_tab()
    review()
    wait_panel(range("main", c.h.d1, d2))
    eq({ "src/user.lua" }, listed(), "the next catch-up holds the commit that landed meanwhile")
  end)

  it("AS-063: :Review since <rev> catches up from <rev>, whatever the stored last-look point", function()
    local c = start({
      history = true,
      before = function(c0)
        c0.w.repo:git({ "update-ref", "refs/lookout/last-look/main", c0.h.d1 })
      end,
    })
    review("since", c.h.m120)
    wait_panel(range("main", c.h.m120, c.h.d1))
    local lines = rw.panel_lines()
    truthy(group_holds(lines, "#121 Speed up util", "src/util.lua"), "#121's section:\n" .. panel_text())
    eq({ "src/old.lua", "src/util.lua" }, listed(lines))
    eq(c.h.d1, last_look(c.w, "main"), "the stored point is unchanged")
  end)

  it("AS-063: :Review since <rev> on a branch other than the default catches that branch up from <rev>", function()
    local c = start()
    local base = on_branch(c.w)
    local head = c.w.repo:rev("HEAD")
    review("since", base)
    wait_panel(range(BRANCH, base, head))
    eq({ "src/notes.lua", "src/util.lua" }, listed())
  end)

  it("FR-107: a catch-up's notes are found again by branch and start point in a later session, not under another start point", function()
    local c = start({ history = true })
    review("since", c.h.m120)
    wait_panel(range("main", c.h.m120, c.h.d1))
    local win = open_file("src/util.lua")
    note(win, 4, "catch-up note", "<leader>rc")
    copy_notes("catch-up note")

    c:session()
    review("since", c.h.m120)
    wait_panel(range("main", c.h.m120, c.h.d1))
    local copied = copy_notes("catch-up note")
    truthy(copied:find("catch-up note", 1, true), "found again by branch and start point:\n" .. copied)
    truthy(copied:find("src/util.lua:4", 1, true), "at its line:\n" .. copied)

    review("since", c.h.base)
    wait_panel(range("main", c.h.base, c.h.d1))
    local other = copy_notes(nil)
    eq(nil, other:find("catch-up note", 1, true), "another start point is another catch-up:\n" .. other)
  end)

  -- The validation and negative paths: each ends in a visible outcome, raises no Lua error and leaves
  -- every refs/lookout/last-look/* ref where it was (NFR-022, FR-061).

  ---Every refs/lookout/last-look/* ref and its value.
  local function last_look_refs(w)
    return vim.split(vim.trim(w.repo:query({ "for-each-ref", "--format=%(refname) %(objectname)", "refs/lookout/last-look/" })), "\n", { trimempty = true })
  end

  local function tabs()
    return #vim.api.nvim_list_tabpages()
  end

  ---Waits for the first notification, lets the loop settle, and answers the only one.
  local function one_notification()
    wait_for("a notification", function()
      return #world.notifications() >= 1
    end)
    settle()
    local notes = world.notifications()
    eq(1, #notes, "one line: " .. vim.inspect(notes))
    return notes[1]
  end

  it("FR-022: :Review since with an unknown revision says so in one error line, opens no tab and moves no last-look point", function()
    local c = start({
      history = true,
      before = function(c0)
        c0.w.repo:git({ "update-ref", "refs/lookout/last-look/main", c0.h.m120 })
      end,
    })
    local refs = last_look_refs(c.w)
    vim.v.errmsg = ""
    review("since", "no-such-rev")
    local line = one_notification()
    eq(vim.log.levels.ERROR, line.level, "at ERROR: " .. line.msg)
    truthy(line.msg:find("no-such-rev", 1, true), "names the revision: " .. line.msg)
    eq(1, tabs(), "no tab")
    eq(0, #world.selects(), "no start-point choice")
    eq(refs, last_look_refs(c.w), "the last-look point is unchanged")
    eq("", vim.v.errmsg, "no Lua error")
  end)

  -- Nothing landed since the last look: the catch-up of the empty range opens and says so (its range
  -- from..to with from = to, no file), asks for nothing, and neither opening nor marking it done moves
  -- the point.
  it("FR-061: :Review on the default branch already at its last-look point shows the empty range with no file and leaves the point", function()
    local c = start({
      history = true,
      before = function(c0)
        c0.w.repo:git({ "update-ref", "refs/lookout/last-look/main", c0.h.d1 })
      end,
    })
    local refs = last_look_refs(c.w)
    vim.v.errmsg = ""
    review()
    wait_panel(range("main", c.h.d1, c.h.d1))
    eq({}, listed(), "no file: nothing landed")
    truthy(panel_has("0/0 viewed"), "the Files section says there is none:\n" .. panel_text())
    eq(0, #world.selects(), "no start-point choice: the point is stored")
    review("done")
    wait_for("the done line", function()
      return #world.notifications() >= 1
    end)
    settle()
    eq(refs, last_look_refs(c.w), "the last-look point is unchanged")
    eq("", vim.v.errmsg, "no Lua error")
  end)

  it("FR-062: the first :Review on a branch with no merge to start from says how to start one, offers no empty choice and opens no tab", function()
    local c = start()
    vim.v.errmsg = ""
    review()
    local line = one_notification()
    truthy(line.msg:find(":Review since", 1, true), "says how to start a catch-up: " .. line.msg)
    eq(0, #world.selects(), "no empty start-point choice")
    eq(1, tabs(), "no tab")
    eq({}, last_look_refs(c.w), "no last-look point")
    eq("", vim.v.errmsg, "no Lua error")
  end)

  it("FR-061: :Review done with no catch-up tab open, or in a PR review's tab, warns and moves no last-look point", function()
    local c = start({
      history = true,
      before = function(c0)
        c0.w.repo:git({ "update-ref", "refs/lookout/last-look/main", c0.h.m120 })
      end,
    })
    local refs = last_look_refs(c.w)
    review("done")
    local line = one_notification()
    eq(vim.log.levels.WARN, line.level, "at WARN: " .. line.msg)
    eq(1, tabs(), "no tab opened")
    eq(refs, last_look_refs(c.w), "the last-look point is unchanged")

    open_pr(c)
    local before = tabs()
    review("done")
    wait_for("the second line", function()
      return #world.notifications() >= 2
    end)
    settle()
    eq(2, #world.notifications(), "one line for the PR tab: " .. vim.inspect(world.notifications()))
    eq(vim.log.levels.WARN, world.notifications()[2].level, "at WARN")
    eq(before, tabs(), "the PR tab stays and nothing opens")
    eq(refs, last_look_refs(c.w), "a PR review's tab never writes a last-look point")
  end)
end)

-- US12: only what changed since my last review -----------------------------------------------------------------

describe("interdiff", function()
  it("AS-064: opening #142, reading a file and closing record no reviewed head, so a push brings no ↻ line", function()
    local c = start()
    open_pr(c)
    open_file("src/auth.lua")
    close_tab()
    settle()
    eq("", ref_at(c.w, REVIEWED), "no reviewed ref after a look")
    local util = rw.lines("head", "src/util.lua")
    util[3] = "local t3 = 33"
    c.w:push({ ["src/util.lua"] = util }, "Tune util")
    c:session()
    open_pr(c)
    settle()
    eq(nil, rw.find(rw.panel_lines(), "^↻"), "no ↻ line:\n" .. panel_text())
  end)

  it("AS-064: <Space> records the tab's head; three pushes later a new session shows ↻ 3 commits since your last look [i]", function()
    local c = start()
    open_pr(c)
    local head = c.w:pr().head
    mark_viewed("src/user.lua")
    assert_recorded(c, head)
  end)

  it("AS-064: a draft saved in the composer records the tab's head", function()
    local c = start()
    open_pr(c)
    local head = c.w:pr().head
    local win = open_file("src/auth.lua")
    note(win, 45, "a draft at 45")
    assert_recorded(c, head)
  end)

  it("AS-064: a reply posted with <C-s> records the tab's head", function()
    local c = start({ threads = true })
    open_pr(c)
    local head = c.w:pr().head
    wait_panel("should this be httpOnly?")
    rw.focus_panel("should this be httpOnly%?")
    press("<CR>")
    wait_for("the thread view's reply area", function()
      return editor_win() ~= nil
    end)
    type_text(assert(editor_win()), "Fixed, thanks.")
    press("<C-s>")
    wait_for("the reply posted", function()
      return gh.count(OPS.reply) > 0
    end)
    assert_recorded(c, head)
  end)

  it("AS-064: a confirmed submission records the tab's head", function()
    local c = start()
    open_pr(c)
    local head = c.w:pr().head
    rw.focus(assert(rw.panel()), 1)
    press("s")
    wait_for("the submit view's body editor", function()
      return editor_win() ~= nil
    end)
    type_text(assert(editor_win()), "Looks good overall.")
    press("<C-s>")
    wait_for("the submission posted", function()
      return gh.count(OPS.submit) > 0
    end)
    assert_recorded(c, head)
  end)

  it("AS-065: i shows only the changes between the last-reviewed head and the current head, limited to the PR's files", function()
    local c = start()
    open_pr(c)
    mark_viewed("src/user.lua")
    wait_eq("the reviewed ref", c.w:pr().head, function()
      return ref_at(c.w, REVIEWED)
    end)
    push_three(c)
    c:session()
    open_pr(c)
    wait_for("the ↻ line", function()
      return has_line(SINCE_3)
    end)
    local whole = listed()
    eq(true, vim.tbl_contains(whole, "src/auth.lua"), "the whole PR before i")
    rw.focus(assert(rw.panel()), 1)
    press("i")
    wait_eq("the interdiff's files", { "src/token.lua", "src/util.lua" }, listed)
    local _, buf = open_file("src/util.lua")
    wait_for("lines 3 and 9 shown as changed since the last look", function()
      return rw.line_highlighted(buf, 3, "DiffAdd") and rw.line_highlighted(buf, 9, "DiffAdd")
    end)
    eq(false, rw.line_highlighted(buf, 2, "DiffAdd"), "line 2 changed before the last look: not shown as changed")
  end)

  it("AS-066: after a rebase the interdiff's header says the PR was rebased and that it includes base-branch changes", function()
    local c = start()
    open_pr(c)
    mark_viewed("src/user.lua")
    wait_eq("the reviewed ref", c.w:pr().head, function()
      return ref_at(c.w, REVIEWED)
    end)
    -- main moves on (a new file and a change to a PR file), and #142 is rebuilt on it
    local r = c.w.repo
    local user_b1 = rw.lines("base", "src/user.lua")
    user_b1[10] = 'local u10 = "ten"'
    r:commit(texts({ ["docs/guide.md"] = { "# Guide" }, ["src/user.lua"] = user_b1 }), "Add the guide")
    r:push("main")
    local b1 = r:rev("main")
    local c2 = vim.deepcopy(rw.COMMITS[2].files)
    local user_head = rw.lines("head", "src/user.lua")
    user_head[10] = 'local u10 = "ten"'
    c2["src/user.lua"] = user_head
    local pr = c.w:pr()
    local head = r:pr_head(rw.PR, {
      base = b1,
      commits = {
        { files = texts(rw.COMMITS[1].files), message = rw.COMMITS[1].message },
        { files = texts(c2), message = rw.COMMITS[2].message },
      },
      branch = pr.head_ref,
    })
    pr.base, pr.head = b1, head
    pr.commits = { vim.trim(r:origin_git({ "rev-parse", head .. "~1" })), head }
    pr.updated_at = pr.updated_at + 60
    c:session()
    open_pr(c)
    wait_for("the ↻ line", function()
      return has_line("^↻ %d+ commits? since your last look %[i%]$")
    end)
    rw.focus(assert(rw.panel()), 1)
    press("i")
    wait_for("the rebased interdiff's header", function()
      local text = panel_text():lower()
      return text:find("rebased", 1, true) ~= nil and (text:find("base-branch", 1, true) ~= nil or text:find("base branch", 1, true) ~= nil)
    end)
    local files = listed()
    eq(false, vim.tbl_contains(files, "docs/guide.md"), "a base-only file is outside the PR's files:\n" .. panel_text())
    truthy(vim.tbl_contains(files, "src/user.lua"), "the base change to a PR file is in the interdiff:\n" .. panel_text())
    for _, path in ipairs(files) do
      truthy(path_row(rw.panel_lines(), path) and vim.tbl_contains({
        "gen/schema.lua", "package-lock.json", "src/auth.lua", "src/old.lua", "src/token.lua", "src/user.lua", "src/util.lua",
      }, path), path .. " is one of the PR's files")
    end
  end)

  it("FR-063: in a tab opened with a ↻ line, <Space> moves the ref once while the ↻ line and i stay until the tab closes", function()
    local c = start()
    open_pr(c)
    mark_viewed("src/user.lua")
    wait_eq("the reviewed ref", c.w:pr().head, function()
      return ref_at(c.w, REVIEWED)
    end)
    push_three(c)
    c:session()
    open_pr(c)
    wait_for("the ↻ line", function()
      return has_line(SINCE_3)
    end)
    world.git_log()
    mark_viewed("src/auth.lua")
    wait_eq("the ref at the new head", c.w:pr().head, function()
      return ref_at(c.w, REVIEWED)
    end)
    truthy(has_line(SINCE_3), "the ↻ line stays:\n" .. panel_text())
    mark_viewed("src/old.lua")
    settle()
    local writes = vim.tbl_filter(function(call)
      return vim.tbl_contains(call.argv, REVIEWED)
    end, world.git_calls("update-ref"))
    eq(1, #writes, "one update-ref of " .. REVIEWED .. " per head")
    rw.focus(assert(rw.panel()), 1)
    press("i")
    wait_eq("the interdiff still from the earlier head", { "src/token.lua", "src/util.lua" }, listed)
    close_tab()
    open_pr(c)
    settle()
    eq(nil, rw.find(rw.panel_lines(), "^↻"), "after close the ref is at the head: no ↻ line:\n" .. panel_text())
  end)

  it("FR-063: review work in commit, catch-up and branch reviews records no reviewed head", function()
    local c = start({ history = true })
    review(c.h.x121)
    wait_panel("Speed up util")
    mark_viewed("src/util.lua")
    close_tab()
    review("since", c.h.m120)
    wait_panel(("main · %s..%s"):format(rw.short(c.h.m120), rw.short(c.h.d1)))
    mark_viewed("src/old.lua")
    close_tab()
    local base = on_branch(c.w)
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    mark_viewed("src/notes.lua")
    settle()
    eq({}, reviewed_refs(c.w), "no refs/lookout/reviewed/*")
  end)
end)

-- US13: review my own branch before it has a PR -------------------------------------------------------------------

describe("branch review", function()
  it("AS-067: :Review on a branch without a PR covers merge base..head with the real files on the right", function()
    local c = start()
    local base = on_branch(c.w)
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    eq({ "src/notes.lua", "src/util.lua" }, listed(), "the branch's files")
    local _, buf = open_file("src/util.lua")
    eq(c.w:path("src/util.lua"), rw.buf_path(buf), "the real file")
    eq(false, rw.is_safe(buf), "not a lookout object buffer")
    eq(true, vim.bo[buf].modifiable, "editable")
    wait_for("line 2 shown as changed on the branch", function()
      return rw.line_highlighted(buf, 2, "DiffAdd")
    end)
  end)

  it("AS-068: a comment in a branch review is a local note, and y copies it as markdown with path:line and the quoted code", function()
    local c = start()
    local base = on_branch(c.w)
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    local win = open_file("src/notes.lua")
    note(win, 3, "rename n3?", "<leader>rc")
    local copied = copy_notes("rename n3?")
    truthy(copied:find("src/notes.lua:3", 1, true), "path:line in the copy:\n" .. copied)
    truthy(copied:find("local n3 = 3", 1, true), "the quoted code in the copy:\n" .. copied)
    settle()
    eq(0, mutations(), "no GitHub mutation")
  end)

  it("AS-069: with uncommitted and unsaved changes, the branch review covers merge base..what I have now", function()
    local c = start()
    local base = on_branch(c.w)
    c.w.repo:write(texts({ ["src/user.lua"] = numbered("u", 20, { [12] = "local u12 = 120" }) }))
    local util = edit(c.w, "src/util.lua")
    edit_buffer(util, 4, 4, { "local unsaved = true" })
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    eq({ "src/notes.lua", "src/user.lua", "src/util.lua" }, listed(), "committed, uncommitted and unsaved changes")
    local lines = rw.panel_lines()
    local row = assert(path_row(lines, "src/util.lua"))
    truthy(lines[row]:find("+2 −1", 1, true), "src/util.lua counts the unsaved line: " .. lines[row])
    local _, buf = open_file("src/util.lua")
    eq(util, buf, "the pane shows the loaded buffer, unsaved edit included")
    wait_for("lines 2 and 5 shown as changed", function()
      return rw.line_highlighted(buf, 2, "DiffAdd") and rw.line_highlighted(buf, 5, "DiffAdd")
    end)
    eq(false, rw.line_highlighted(buf, 3, "DiffAdd"), "an unchanged line is not")
  end)

  it("FR-064: entering the working file and editing it updates that file's diff once after the pause, with no git call for other files", function()
    local c = start()
    local base = on_branch(c.w)
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    local win, buf = open_file("src/util.lua")
    local events = rw.record_events()
    world.git_log()
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_exec_autocmds("BufEnter", { buffer = buf, modeline = false })
    edit_buffer(buf, 6, 6, { "local live = 1" })
    wait_for("the new line 7 shown as added", function()
      return rw.line_highlighted(buf, 7, "DiffAdd")
    end)
    settle(400)
    local file_updates = vim.tbl_filter(function(e)
      return e.what == "file"
    end, events.changes)
    eq(1, #file_updates, "one file update")
    for _, call in ipairs(world.git_calls()) do
      eq(false, vim.tbl_contains(call.argv, "src/notes.lua"), "a git call for another file: " .. table.concat(call.argv, " "))
    end
  end)

  it("FR-064: as the content changes, a note on moved lines follows them (↷), a note on rewritten lines is outdated with its code quoted, and a viewed file shows as changed", function()
    local c = start()
    local base = on_branch(c.w)
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    mark_viewed("src/util.lua")
    local win, buf = open_file("src/util.lua")
    note(win, 8, "note on t8", "<leader>rc")
    note(win, 3, "note on t3", "<leader>rc")
    copy_notes("note on t3")
    edit_buffer(buf, 0, 0, { "-- one", "-- two" }, "TextChangedI")
    edit_buffer(buf, 4, 5, { "local t3 = nil -- rewritten" })
    wait_for("src/util.lua changed since viewed", function()
      return status_of("src/util.lua") == "changed"
    end)
    wait_for("the Outdated section", function()
      return rw.panel() ~= nil and rw.section(rw.panel_lines(), "Outdated") ~= nil
    end)
    local copied = copy_notes("src/util.lua:10")
    truthy(copied:find("src/util.lua:10", 1, true), "the moved note at its new line:\n" .. copied)
    truthy(copied:find("local t8 = 8", 1, true), "the moved note's code:\n" .. copied)
    truthy(copied:find("note on t3", 1, true), "the outdated note is still copied:\n" .. copied)
    truthy(copied:find("local t3 = 3", 1, true), "the outdated note quotes its original code:\n" .. copied)
    local function has_arrow(chunks)
      return vim.iter(chunks or {}):any(function(chunk)
        return chunk[1]:find("↷", 1, true) ~= nil
      end)
    end
    local function moved_mark()
      if panel_text():find("↷", 1, true) then
        return true
      end
      return vim.iter(rw.marks(buf)):any(function(m)
        local d = m.details
        return has_arrow(d.virt_text)
          or vim.iter(d.virt_lines or {}):any(has_arrow)
          or (type(d.sign_text) == "string" and d.sign_text:find("↷", 1, true) ~= nil)
      end)
    end
    wait_for("the moved note's ↷", moved_mark)
  end)

  it("FR-107: a branch review's notes are found again by branch in a later session and follow the code as the branch moves", function()
    local c = start()
    local base = on_branch(c.w)
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    note(open_file("src/util.lua"), 8, "branch note", "<leader>rc")
    local first = copy_notes("branch note")
    truthy(first:find("src/util.lua:8", 1, true), "the note at line 8:\n" .. first)

    c:session()
    c.w.repo:commit(texts({ ["src/util.lua"] = vim.list_extend({ "-- header" }, vim.deepcopy(UTIL_BRANCH)) }), "Add a header")
    review()
    wait_panel(("%s → %s"):format(BRANCH, rw.short(base)))
    local copied = copy_notes("branch note")
    truthy(copied:find("branch note", 1, true), "found again by branch:\n" .. copied)
    truthy(copied:find("src/util.lua:9", 1, true), "followed its line as the branch moved:\n" .. copied)
    truthy(copied:find("local t8 = 8", 1, true), "its code:\n" .. copied)
  end)
end)
