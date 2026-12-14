-- CT-3: overlay navigation, the peek float and the picker of PRs touching a file, through the production
-- path (AD-15) in the CT-2 world (tests/acceptance/support/overlay_world.lua). Each testcase requires
-- lookout first (a missing module fails it before any world is built), builds a copy of the overlay
-- world, points the stand-in gh at a scenario, calls setup, draws the overlay with a dispatched BufEnter
-- (nvim_exec_autocmds), presses every key through nvim_feedkeys in mode "mx" and runs the event loop
-- with vim.wait.
--
-- What these specs fix about the screen (beyond CT-2's marks and labels):
--   * ]p and [p move to the first line of the next or previous region. Past the last region (or before
--     the first) the spec leaves wrapping open: the cursor either stays or wraps to the region at the
--     other end, and lands on no other line. In a file with no regions it stays. Neither key ever falls
--     through to Vim's own ]p/[p (paste with indent): the buffer never changes, and no error is raised.
--   * The peek float is the one float whose title reads "#<n> <title> · <author> · <age>" (age from
--     updated_at: the clock stands between two days and an hour and two days and two hours after each
--     fixture update, so every PR is "2d ago"). Its text holds the PR's version diffed against the
--     buffer's current lines as unified diff lines: "-<current line>" and "+<PR line>" (context lines,
--     hunk and file headers are free). Its keys act on the float, which therefore has focus; closing it
--     returns to the file. At most one peek float is open: peeking again replaces it. On a line no PR
--     touches, <leader>rp opens no float. On a line one PR touches, <Tab>/<S-Tab> leave the float as it is.
--   * `y` writes the PR's URL to the unnamed and "+" registers. The system clipboard is an OS boundary:
--     a capturing g:clipboard provider stands in for it.
--   * A picker entry reads "#<n> <title> · <author> · <updated> · +<additions> −<deletions>", the counts
--     being this file's (lookout.PickerEntry.text); <updated> is the same age the peek shows.
--   * A preview of a PR holds exactly its hunks in this file: its "-" and "+" lines are those of the
--     diff from main to the PR's head.
--   * Telescope (pinned in tests/deps, loaded with world.use_deps before setup) is read through
--     telescope.actions.state.get_current_picker on its prompt buffer. A user types into the prompt in
--     Insert mode; each "x" feed ends Insert mode, so prompt keys re-enter it with "A" first, as
--     telescope's own find() does, after running whatever telescope queued.
--   * Without telescope, the picker is vim.ui.select (world's stand-in) beside a float titled
--     "lookout preview" whose buffer has b:lookout_safe and which lists every entry's preview under
--     "<i>. #<n> <title>", in entry order (AD-11). The stand-in reads an item's text through
--     opts.format_item, as any vim.ui.select UI does.
--   * A cancelled pick (telescope's <C-c>, or vim.ui.select answering nil) closes every picker window
--     and opens nothing. In a file no PR touches, <leader>rP offers no entry: either no picker opens, or
--     one opens empty and cancelling it leaves nothing open.

local world = require("support.world")
local gh = require("support.gh")
local ow = require("acceptance.support.overlay_world")
local rw = require("acceptance.support.review_world")

local AUTH = ow.AUTH
local NOW = ow.T0 + 2 * 86400 + 3600 -- each fixture update is between 2 days 1 hour and 2 days 2 hours before this
local AGE = "2d ago"
local REVIEW_WAIT_MS = 2 * world.WAIT_MS
local TELESCOPE = { "plenary.nvim", "telescope.nvim" }

-- The overlays the testcases start from (CT-2's marks, waited for before any key is pressed).
local THREE = { prs = { 142, 151, 160 }, marks = { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" }, [63] = { "insert:open" } } }
local ONE = { prs = { 142 }, marks = { [40] = { "exact:open" }, [41] = { "exact:open" } } }
local TWO_ON_41 = { prs = { 170, 171 }, marks = { [41] = { "exact:open", "exact:open" } } }
local NONE = { prs = { 210, 211 }, marks = {} } -- both PRs touch only src/other.lua and src/third.lua
local FOUR = {
  prs = { 142, 145, 151, 160 },
  marks = {
    [30] = { "exact:open" },
    [40] = { "exact:open" },
    [41] = { "exact:open" },
    [50] = { "exact:open" },
    [63] = { "insert:open" },
    [70] = { "exact:open" },
    [71] = { "exact:open" },
    [72] = { "exact:open" },
  },
}

-- Triggers: Neovim's own dispatchers ---------------------------------------------------------------------------

---@param event string
---@param bufnr integer
local function autocmd(event, bufnr)
  vim.api.nvim_exec_autocmds(event, { buffer = bufnr, modeline = false })
end

---@param lhs string
local function keys(lhs)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
end

---Keys typed into telescope's prompt in Insert mode (see the header).
---@param lhs string
local function prompt_keys(lhs)
  vim.api.nvim_feedkeys("", "x", false)
  keys("A" .. lhs)
end

---Runs the event loop until `pred` answers a value other than nil/false, or fails naming `what`.
---@param what string
---@param pred fun(): any
---@param ms integer?
---@param detail (fun(): any)?  shown on timeout
local function wait_until(what, pred, ms, detail)
  local got
  local ok = vim.wait(ms or world.WAIT_MS, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 10)
  if not ok then
    error(("timed out waiting for %s%s"):format(what, detail and ("; now: " .. vim.inspect(detail())) or ""), 2)
  end
  return got
end

---Runs the event loop for `ms` with nothing to wait for (an absence is checked after it).
---@param ms integer
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

-- Stand-ins for this testcase's OS and screen boundaries -------------------------------------------------------

---Runs `restore` once, after this testcase (the runner's after-each checks are process-wide).
---@param restore fun()
local function after_this_testcase(restore)
  local unregister
  unregister = after_each_check(function()
    unregister()
    restore()
  end)
end

local function reload_clipboard_provider()
  vim.g.loaded_clipboard_provider = nil
  vim.cmd("runtime autoload/provider/clipboard.vim")
end

---Installs a capturing clipboard provider until the testcase ends; answers what each of "+" and "*"
---was last given, as one string.
---@return table<string, string>
local function capture_clipboard()
  local copied = {}
  local saved = vim.g.clipboard
  local function copy(reg)
    return function(lines)
      copied[reg] = table.concat(lines, "\n")
    end
  end
  local function paste(reg)
    return function()
      return { vim.split(copied[reg] or "", "\n"), "v" }
    end
  end
  vim.g.clipboard = {
    name = "lookout-test",
    copy = { ["+"] = copy("+"), ["*"] = copy("*") },
    paste = { ["+"] = paste("+"), ["*"] = paste("*") },
  }
  reload_clipboard_provider()
  after_this_testcase(function()
    vim.g.clipboard = saved
    reload_clipboard_provider()
  end)
  return copied
end

---Fills the unnamed register with a line until the testcase ends, so a key falling through to Vim's own
---]p/[p (paste with indent) would change the buffer.
local function prime_unnamed_register()
  local saved = vim.fn.getreginfo('"')
  vim.fn.setreg('"', { "-- pasted by Vim's own ]p or [p" }, "l")
  after_this_testcase(function()
    vim.fn.setreg('"', saved)
  end)
end

---Wraps a testcase body so it ends with no float open, failed or not: world.reset keeps whichever
---window is current, and a testcase may end with focus in the peek float, a preview or telescope.
---@param body fun()
---@return fun()
local function tidy(body)
  return function()
    local ok, e = xpcall(body, debug.traceback)
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        pcall(vim.api.nvim_win_close, w, true)
      end
    end
    if not ok then
      error(e, 0)
    end
  end
end

---A screen wide enough for telescope's previewer (hidden below 120 columns) until the testcase ends.
local function wide_screen()
  local columns, lines = vim.o.columns, vim.o.lines
  vim.o.columns, vim.o.lines = 200, 50
  after_this_testcase(function()
    vim.o.columns, vim.o.lines = columns, lines
  end)
end

-- The model: what each PR is and changes ------------------------------------------------------------------------

---The PR as the stand-in gh reports it (the fixture's node, with its real OIDs).
---@param n integer
---@return table
local function pr_node(n)
  return ow.index({ n }).data.repository.pullRequests.nodes[1]
end

---@param lines string[]
---@return string
local function join(lines)
  return table.concat(lines, "\n") .. "\n"
end

---src/auth.lua at the PR's head.
---@param n integer
---@return string[]
local function head_lines(n)
  return ow.PRS[n].edits[AUTH](ow.base_lines(AUTH))
end

---@alias Changes { removed: string[], added: string[] }

---The PR's version of src/auth.lua diffed against `current` (default: main's lines), as unified diff
---lines in file order.
---@param n integer
---@param current string[]?
---@return Changes
local function pr_changes(n, current)
  local old, new = current or ow.base_lines(AUTH), head_lines(n)
  local removed, added = {}, {}
  for _, h in ipairs(vim.diff(join(old), join(new), { result_type = "indices" })) do
    local a, a_count, b, b_count = unpack(h)
    for i = a, a + a_count - 1 do
      removed[#removed + 1] = "-" .. old[i]
    end
    for i = b, b + b_count - 1 do
      added[#added + 1] = "+" .. new[i]
    end
  end
  return { removed = removed, added = added }
end

---The diffed lines of a text on screen: "-" and "+" lines in order, file headers excepted.
---@param lines string[]
---@return Changes
local function changes(lines)
  local removed, added = {}, {}
  for _, l in ipairs(lines) do
    if l:find("^%-") and not l:find("^%-%-%- ") then
      removed[#removed + 1] = l
    elseif l:find("^%+") and not l:find("^%+%+%+ ") then
      added[#added + 1] = l
    end
  end
  return { removed = removed, added = added }
end

---@param n integer
---@return string
local function peek_title(n)
  local node = pr_node(n)
  return ("#%d %s · %s · %s"):format(n, node.title, node.author.login, AGE)
end

---@param n integer
---@return string
local function entry_text(n)
  local node = pr_node(n)
  for _, f in ipairs(node.files.nodes) do
    if f.path == AUTH then
      return ("#%d %s · %s · %s · +%d −%d"):format(n, node.title, node.author.login, AGE, f.additions, f.deletions)
    end
  end
  error(("#%d does not touch %s"):format(n, AUTH))
end

---@param list string[]
---@return string[]
local function sorted(list)
  local out = vim.list_slice(list, 1)
  table.sort(out)
  return out
end

---The PR a line of text names first ("#<n>").
---@param text string?
---@return integer?
local function named_pr(text)
  return text and tonumber(text:match("#(%d+)"))
end

-- The world ---------------------------------------------------------------------------------------------------

---The stand-in gh for testcases that open a review: the index lists `prs`, and each one's detail and
---threads are answered (CT-5's operations, matched on the number variable).
---@param prs integer[]
local function serve_with_reviews(prs)
  local detail, threads = {}, {}
  for _, n in ipairs(prs) do
    local node = pr_node(n)
    local body = rw.detail_body({
      number = n,
      title = node.title,
      body = "",
      author = node.author.login,
      head_ref = node.headRefName,
      base_ref = node.baseRefName,
      head = node.headRefOid,
      base = node.baseRefOid,
      checks = "SUCCESS",
      state = "OPEN",
      is_draft = node.isDraft,
      viewer_did_author = node.viewerDidAuthor,
      updated_at = ow.T0,
    })
    body.data.repository.pullRequest.url = node.url
    body.data.repository.pullRequest.updatedAt = node.updatedAt
    local when = { [rw.NUMBER_VAR] = n }
    detail[#detail + 1] = { stdout = body, when = when, repeats = true }
    local none = { totalCount = 0, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = {} }
    threads[#threads + 1] = { stdout = { data = { repository = { pullRequest = { reviewThreads = none } } } }, when = when, repeats = true }
  end
  gh.scenario({
    responses = {
      [ow.OP.index] = { { stdout = ow.index(prs), repeats = true } },
      [ow.OP.viewer] = { { stdout = { data = { viewer = { login = ow.VIEWER } } }, repeats = true } },
      [rw.OPS.detail] = detail,
      [rw.OPS.threads] = threads,
      user = { { stdout = { login = ow.VIEWER }, repeats = true } },
      [rw.OPS.commit_prs] = {
        { stdout = { data = { repository = { object = { associatedPullRequests = { nodes = {} } } } } }, repeats = true },
      },
    },
  })
end

---@class OverlayViewCase
---@field lookout table
---@field repo lookout.test.Repo
---@field buf integer

---Builds the world, calls setup, draws the overlay on src/auth.lua with a BufEnter and waits for its marks.
---@param overlay { prs: integer[], marks: table<integer, string[]> }
---@param opts { reviews: boolean?, deps: string[]?, edit: fun(bufnr: integer)? }?
---@return OverlayViewCase
local function start(overlay, opts)
  opts = opts or {}
  local lookout = require("lookout") -- first: fails fast, before any world is built
  local r = ow.repo()
  if opts.reviews then
    serve_with_reviews(overlay.prs)
  else
    ow.scenario({ { prs = overlay.prs } })
  end
  world.git_log()
  world.set_time(NOW)
  vim.cmd("noautocmd cd " .. vim.fn.fnameescape(r.dir))
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(r:path(AUTH)))
  local buf = vim.api.nvim_get_current_buf()
  if opts.deps then
    world.use_deps(opts.deps)
  end
  lookout.setup({})
  autocmd("BufEnter", buf)
  if next(overlay.marks) == nil then
    -- An overlay with no marks looks the same before and after it draws: wait for the index it reads.
    wait_until("the open-PR index query", function()
      return ow.index_queries() >= 1
    end)
    settle(300)
  end
  wait_until("marks " .. vim.inspect(overlay.marks), function()
    return vim.deep_equal(overlay.marks, ow.marks(buf))
  end, nil, function()
    return ow.view(buf)
  end)
  return { lookout = lookout, repo = r, buf = buf }
end

---@return integer
local function cursor_line()
  return vim.api.nvim_win_get_cursor(0)[1]
end

---@param line integer
local function cursor_to(line)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
end

---Presses `lhs` and waits for the cursor to land on `line`.
---@param lhs string
---@param line integer
local function move(lhs, line)
  keys(lhs)
  wait_until(("%s to reach line %d"):format(lhs, line), function()
    return cursor_line() == line
  end, nil, cursor_line)
end

---Presses `lhs` on line `from`, where no region lies ahead in its direction: the cursor stays on `from`,
---or wraps to `wrap_to` (nil: there is nowhere to wrap to). The buffer stays as it was (the key never
---falls through to Vim's own paste) and nothing raises an error. Call prime_unnamed_register() first.
---@param t OverlayViewCase
---@param lhs string
---@param from integer
---@param wrap_to integer?
local function press_with_no_region_ahead(t, lhs, from, wrap_to)
  cursor_to(from)
  local before = vim.api.nvim_buf_get_lines(t.buf, 0, -1, false)
  vim.v.errmsg = ""
  keys(lhs)
  settle(200)
  local at = cursor_line()
  truthy(at == from or (wrap_to ~= nil and at == wrap_to), ("%s from line %d stays%s; it went to %d"):format(lhs, from, wrap_to and (" or wraps to " .. wrap_to) or "", at))
  eq(t.buf, vim.api.nvim_get_current_buf(), "still in the file")
  eq(before, vim.api.nvim_buf_get_lines(t.buf, 0, -1, false), lhs .. " leaves the buffer as it was")
  eq("", vim.v.errmsg, lhs .. " raises no error")
end

-- The peek float ----------------------------------------------------------------------------------------------

---@class PeekFloat
---@field pr integer
---@field title string
---@field lines string[]
---@field win integer

---The peek float: the float whose title names a PR; nil when none is open.
---@return PeekFloat?
local function peek()
  for _, f in ipairs(ow.floats()) do
    local title = vim.trim(f.title)
    local n = title:match("^#(%d+) ")
    if n then
      return { pr = tonumber(n), title = title, lines = f.lines, win = f.win }
    end
  end
  return nil
end

---Waits for the peek float to show PR n under its title; with `current`, also its version diffed
---against those lines (the buffer's lines), else only that it is that PR's float.
---@param n integer
---@param current string[]?
---@return PeekFloat
local function expect_peek(n, current)
  local want = current and pr_changes(n, current)
  local p = wait_until(("the peek float on #%d"):format(n), function()
    local p = peek()
    return p and p.pr == n and (want == nil or vim.deep_equal(want, changes(p.lines))) and p
  end, nil, ow.floats)
  eq(peek_title(n), p.title, "the peek title")
  return p
end

---Peeks line 41, which #170 and #171 both change (TWO_ON_41); answers the PR shown first and the other.
---@return integer first
---@return integer other
local function peek_line_41()
  cursor_to(41)
  keys("<leader>rp")
  local first = wait_until("the peek float", peek, nil, ow.floats).pr
  truthy(first == 170 or first == 171, "the peek shows #170 or #171: " .. first)
  return first, first == 170 and 171 or 170
end

---@param what string
local function wait_no_floats(what)
  wait_until(what, function()
    return #ow.floats() == 0
  end, nil, ow.floats)
end

-- The pickers -------------------------------------------------------------------------------------------------

---The open telescope picker's prompt buffer, or nil.
---@return integer?
local function telescope_prompt()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt" then
      return b
    end
  end
  return nil
end

---The picker's entries as displayed.
---@param picker table
---@return string[]
local function telescope_entries(picker)
  local out = {}
  for entry in picker.manager:iter() do
    local display = entry.display
    if type(display) == "function" then
      display = display(entry)
    end
    out[#out + 1] = display
  end
  return out
end

---The PR of the selected entry.
---@param picker table
---@return integer?
local function telescope_selected(picker)
  local entry = picker:get_selection()
  if entry == nil then
    return nil
  end
  local display = type(entry.display) == "function" and entry.display(entry) or entry.display
  return named_pr(display)
end

---The buffer in telescope's preview window, or nil.
---@param picker table
---@return integer?
local function telescope_preview(picker)
  local win = picker.preview_win
  if win and vim.api.nvim_win_is_valid(win) then
    return vim.api.nvim_win_get_buf(win)
  end
  return nil
end

---Waits until the previewer shows PR n's hunks in this file; answers the preview's lines.
---@param picker table
---@param n integer
---@return string[]
local function wait_preview_of(picker, n)
  local want = pr_changes(n)
  return wait_until(("the preview of #%d"):format(n), function()
    local buf = telescope_preview(picker)
    local lines = buf and vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    return lines and vim.deep_equal(want, changes(lines)) and lines
  end, nil, function()
    local buf = telescope_preview(picker)
    return buf and vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end)
end

---The native picker's preview float, or nil.
---@return { win: integer, title: string, lines: string[] }?
local function preview_float()
  for _, f in ipairs(ow.floats()) do
    if vim.trim(f.title) == "lookout preview" then
      return f
    end
  end
  return nil
end

---@param sel lookout.test.Select
---@return string[]
local function select_texts(sel)
  return vim.tbl_map(function(item)
    return sel.opts.format_item and sel.opts.format_item(item) or tostring(item)
  end, sel.items)
end

---The preview float's sections: each heading line "<i>. #<n> …" with the lines under it.
---@param lines string[]
---@return { heading: string, lines: string[] }[]
local function preview_sections(lines)
  local sections = {}
  for _, l in ipairs(lines) do
    if l:find("^%d+%. #%d+ ") then
      sections[#sections + 1] = { heading = l, lines = {} }
    elseif sections[#sections] then
      table.insert(sections[#sections].lines, l)
    end
  end
  return sections
end

-- Region navigation ---------------------------------------------------------------------------------------------

describe("overlay region navigation", function()
  it("AS-011: ]p pressed three times from above the first region visits the three regions in file order", tidy(function()
    start(THREE)
    cursor_to(1)
    move("]p", 40)
    move("]p", 50)
    move("]p", 63)
  end))

  it("AS-011: [p pressed three times from below the last region visits the three regions in reverse", tidy(function()
    start(THREE)
    cursor_to(100)
    move("[p", 63)
    move("[p", 50)
    move("[p", 40)
  end))

  it("FR-011: ]p lands on each region and <leader>rp there peeks that region's PR", tidy(function()
    local t = start(THREE)
    cursor_to(1)
    for _, stop in ipairs({ { line = 40, pr = 142 }, { line = 50, pr = 151 }, { line = 63, pr = 160 } }) do
      move("]p", stop.line)
      keys("<leader>rp")
      expect_peek(stop.pr, ow.base_lines(AUTH))
      keys("q")
      wait_no_floats("the peek float to close")
      eq(t.buf, vim.api.nvim_get_current_buf(), "back in the file")
    end
  end))

  it("FR-011: ]p from inside a region moves on to the next region's first line", tidy(function()
    start(THREE)
    cursor_to(41) -- the second line of #142's region 40-41
    move("]p", 50)
  end))

  it("FR-011: ]p on the last region, or below it, stays put or wraps to the first region, and never pastes", tidy(function()
    prime_unnamed_register()
    local t = start(THREE)
    press_with_no_region_ahead(t, "]p", 63, 40)
    press_with_no_region_ahead(t, "]p", 90, 40)
    press_with_no_region_ahead(t, "]p", 100, 40)
  end))

  it("FR-011: [p on the first region, or above it, stays put or wraps to the last region, and never pastes", tidy(function()
    prime_unnamed_register()
    local t = start(THREE)
    press_with_no_region_ahead(t, "[p", 40, 63)
    press_with_no_region_ahead(t, "[p", 10, 63)
    press_with_no_region_ahead(t, "[p", 1, 63)
  end))

  it("FR-011: ]p and [p in a file no open PR touches leave the cursor where it is and never paste", tidy(function()
    prime_unnamed_register()
    local t = start(NONE)
    eq({}, ow.marks(t.buf), "no regions")
    press_with_no_region_ahead(t, "]p", 50)
    press_with_no_region_ahead(t, "[p", 50)
    press_with_no_region_ahead(t, "]p", 1)
    press_with_no_region_ahead(t, "[p", 100)
  end))
end)

-- The peek float ------------------------------------------------------------------------------------------------

describe("overlay peek float", function()
  it("AS-012: <leader>rp on a line #142 touches opens a float titled #142 refactor auth · alice · 2d ago showing its version diffed against my lines", tidy(function()
    start(ONE)
    cursor_to(40)
    keys("<leader>rp")
    expect_peek(142, ow.base_lines(AUTH))
    eq("#142 refactor auth · alice · 2d ago", peek().title)
    eq(1, #ow.floats(), "one float")
  end))

  it("AS-012: the peek diffs the PR's version against my unsaved rewrite of the lines, not the committed ones", tidy(function()
    local t = start(ONE)
    vim.api.nvim_buf_set_lines(t.buf, 39, 41, false, { "local mine_040 = 0", "local mine_041 = 0" })
    autocmd("TextChanged", t.buf)
    wait_until("the nearby marks on my rewrite", function()
      return vim.deep_equal({ [40] = { "nearby:open" }, [41] = { "nearby:open" } }, ow.marks(t.buf))
    end, nil, function()
      return ow.view(t.buf)
    end)
    cursor_to(40)
    keys("<leader>rp")
    local current = vim.api.nvim_buf_get_lines(t.buf, 0, -1, false)
    local p = expect_peek(142, current)
    eq({
      removed = { "-local mine_040 = 0", "-local mine_041 = 0" },
      added = { '+local auth_040 = "refactored"', '+local auth_041 = "refactored"' },
    }, changes(p.lines))
  end))

  it("AS-013: <Tab> and <S-Tab> cycle the float between the two PRs on the line, in place", tidy(function()
    start(TWO_ON_41)
    local first, other = peek_line_41()
    local lines = ow.base_lines(AUTH)
    expect_peek(first, lines)
    keys("<Tab>")
    expect_peek(other, lines)
    keys("<Tab>")
    expect_peek(first, lines)
    keys("<S-Tab>")
    expect_peek(other, lines)
    keys("<S-Tab>")
    expect_peek(first, lines)
    eq(1, #ow.floats(), "one float, cycled in place")
  end))

  it("AS-013: y copies the shown PR's URL to the unnamed and + registers", tidy(function()
    local copied = capture_clipboard()
    start(TWO_ON_41)
    local _, other = peek_line_41()
    keys("<Tab>")
    expect_peek(other)
    keys("y")
    local url = pr_node(other).url
    wait_until("the shown PR's URL in the unnamed register", function()
      return vim.fn.getreg('"') == url
    end, nil, function()
      return vim.fn.getreg('"')
    end)
    eq(url, copied["+"], "the + register")
  end))

  it("AS-013: o opens a full review of the shown PR at this file and line", tidy(function()
    start(TWO_ON_41, { reviews = true })
    local _, other = peek_line_41()
    keys("<Tab>")
    expect_peek(other)
    keys("o")
    local header = ("#%d %s"):format(other, pr_node(other).title)
    wait_until("the review panel of #" .. other, function()
      return rw.panel() ~= nil and rw.panel_lines()[1] == header
    end, REVIEW_WAIT_MS, function()
      return rw.panel() and rw.panel_lines()
    end)
    eq(2, #vim.api.nvim_list_tabpages(), "the review opens in its own tab")
    local win = wait_until(AUTH .. " at line 41 in the review's file pane", function()
      local w, b = rw.pane()
      return w ~= nil and vim.endswith(vim.api.nvim_buf_get_name(b), "/" .. AUTH) and vim.api.nvim_win_get_cursor(w)[1] == 41 and w
    end, REVIEW_WAIT_MS, function()
      local w, b = rw.pane()
      return w and { name = vim.api.nvim_buf_get_name(b), cursor = vim.api.nvim_win_get_cursor(w) }
    end)
    local buf = vim.api.nvim_win_get_buf(win)
    eq(head_lines(other)[41], vim.api.nvim_buf_get_lines(buf, 40, 41, false)[1], "the PR's line 41")
  end))

  it("AS-013: q closes the float, and so does <Esc>, each back in the file", tidy(function()
    local t = start(ONE)
    cursor_to(40)
    keys("<leader>rp")
    expect_peek(142)
    keys("q")
    wait_no_floats("q to close the peek float")
    eq(t.buf, vim.api.nvim_get_current_buf(), "back in the file after q")
    keys("<leader>rp")
    expect_peek(142)
    keys("<Esc>")
    wait_no_floats("<Esc> to close the peek float")
    eq(t.buf, vim.api.nvim_get_current_buf(), "back in the file after <Esc>")
  end))

  it("FR-011: <leader>rp on a line no PR touches opens no float and leaves the cursor in the file", tidy(function()
    local t = start(THREE)
    cursor_to(45) -- between #142's region 40-41 and #151's line 50
    vim.v.errmsg = ""
    keys("<leader>rp")
    settle(300)
    eq({}, ow.floats(), "no float on an untouched line")
    eq(t.buf, vim.api.nvim_get_current_buf(), "still in the file")
    eq(45, cursor_line(), "the cursor stays")
    eq("", vim.v.errmsg, "no error")
  end))

  it("FR-011: <Tab> and <S-Tab> on a line one PR touches leave the float on that PR, with focus", tidy(function()
    local t = start(ONE)
    cursor_to(40)
    keys("<leader>rp")
    local shown = expect_peek(142, ow.base_lines(AUTH))
    for _, lhs in ipairs({ "<Tab>", "<S-Tab>" }) do
      keys(lhs)
      settle(200)
      eq(1, #ow.floats(), "one float after " .. lhs)
      local p = peek()
      truthy(p ~= nil, "the peek float is still open after " .. lhs)
      eq(shown.title, p.title, "the same PR after " .. lhs)
      eq(shown.lines, p.lines, "the same diff after " .. lhs)
      eq(p.win, vim.api.nvim_get_current_win(), "the float keeps focus after " .. lhs)
    end
    keys("q")
    wait_no_floats("q to close the peek float")
    eq(t.buf, vim.api.nvim_get_current_buf(), "back in the file")
  end))

  it("FR-011: peeking another line while a peek float is open replaces it: one float, on the new line's PR", tidy(function()
    local t = start(THREE)
    cursor_to(40)
    keys("<leader>rp")
    expect_peek(142, ow.base_lines(AUTH))
    keys("<C-w>p") -- back to the file, the peek float still open
    wait_until("focus back in the file", function()
      return vim.api.nvim_get_current_buf() == t.buf
    end, nil, vim.api.nvim_get_current_buf)
    cursor_to(50)
    keys("<leader>rp")
    local p = expect_peek(151, ow.base_lines(AUTH))
    eq(1, #ow.floats(), "one peek float")
    eq(p.win, vim.api.nvim_get_current_win(), "the new float has focus")
    keys("q")
    wait_no_floats("q to close the peek float")
    eq(t.buf, vim.api.nvim_get_current_buf(), "back in the file")
  end))
end)

-- The picker of PRs touching the file ---------------------------------------------------------------------------

describe("overlay picker", function()
  it("AS-014: with telescope, <leader>rP lists the 4 PRs touching the file and previews the selected PR's hunks; <CR> peeks it", tidy(function()
    wide_screen()
    start(FOUR, { deps = TELESCOPE })
    keys("<leader>rP")
    local prompt = wait_until("the telescope prompt", telescope_prompt)
    local picker = require("telescope.actions.state").get_current_picker(prompt)
    wait_until("4 entries", function()
      return type(picker.manager) == "table" and picker.manager:num_results() == 4
    end, nil, function()
      return type(picker.manager) == "table" and telescope_entries(picker) or nil
    end)
    eq(sorted(vim.tbl_map(entry_text, FOUR.prs)), sorted(telescope_entries(picker)), "title, author, updated and this file's +/− counts")
    eq({}, world.selects(), "no vim.ui.select with telescope loaded")

    local first = wait_until("a selected entry", function()
      return telescope_selected(picker)
    end)
    local before = wait_preview_of(picker, first)
    eq(true, vim.b[telescope_preview(picker)].lookout_safe, "the preview buffer is lookout's safe buffer")

    prompt_keys("<C-n>")
    local second = wait_until("<C-n> to select another entry", function()
      local n = telescope_selected(picker)
      return n ~= first and n
    end)
    local after = wait_preview_of(picker, second)
    truthy(not vim.deep_equal(before, after), "the preview changed with the selection")
    eq(true, vim.b[telescope_preview(picker)].lookout_safe, "the preview buffer is lookout's safe buffer")

    prompt_keys("<CR>")
    wait_until("the picker to close", function()
      return telescope_prompt() == nil
    end)
    expect_peek(second)
  end))

  it("AS-014: without telescope, <leader>rP asks vim.ui.select for the 4 PRs beside a preview float of each one's hunks; choosing the second peeks it", tidy(function()
    start(FOUR)
    keys("<leader>rP")
    local sel = wait_until("the vim.ui.select call", function()
      return world.selects()[1]
    end)
    local float = wait_until("the lookout preview float", preview_float, nil, ow.floats)
    eq(false, sel.answered, "the choice is held open")
    eq(1, #world.selects())

    local texts = select_texts(sel)
    eq(sorted(vim.tbl_map(entry_text, FOUR.prs)), sorted(texts), "title, author, updated and this file's +/− counts")
    local order = vim.tbl_map(named_pr, texts)
    eq(true, vim.b[vim.api.nvim_win_get_buf(float.win)].lookout_safe, "the preview float's buffer is lookout's safe buffer")
    local sections = preview_sections(float.lines)
    local headings = {}
    for i, n in ipairs(order) do
      headings[i] = ("%d. #%d %s"):format(i, n, pr_node(n).title)
    end
    eq(headings, vim.tbl_map(function(s)
      return s.heading
    end, sections), "one heading per entry, in entry order")
    for i, s in ipairs(sections) do
      eq(pr_changes(order[i]), changes(s.lines), ("the hunks under %q"):format(s.heading))
    end

    sel.choose(2)
    wait_until("the preview float to close and the peek to open on #" .. order[2], function()
      local p = peek()
      return preview_float() == nil and p ~= nil and p.pr == order[2]
    end, nil, ow.floats)
    expect_peek(order[2])
  end))

  it("FR-011: a cancelled native pick closes the preview float and opens nothing", tidy(function()
    start(FOUR)
    keys("<leader>rP")
    local sel = wait_until("the vim.ui.select call", function()
      return world.selects()[1]
    end)
    wait_until("the lookout preview float", preview_float, nil, ow.floats)
    sel.cancel()
    wait_until("the preview float to close", function()
      return preview_float() == nil
    end, nil, ow.floats)
    settle(200)
    eq({}, ow.floats(), "nothing opens on a cancelled pick")
  end))

  it("FR-011: a cancelled telescope pick closes the picker and its preview and opens nothing", tidy(function()
    wide_screen()
    local t = start(FOUR, { deps = TELESCOPE })
    keys("<leader>rP")
    local prompt = wait_until("the telescope prompt", telescope_prompt)
    local picker = require("telescope.actions.state").get_current_picker(prompt)
    wait_until("4 entries", function()
      return type(picker.manager) == "table" and picker.manager:num_results() == 4
    end)
    wait_preview_of(picker, wait_until("a selected entry", function()
      return telescope_selected(picker)
    end))
    prompt_keys("<C-c>")
    wait_until("the picker to close", function()
      return telescope_prompt() == nil
    end)
    wait_no_floats("telescope's windows to close")
    settle(200)
    eq({}, ow.floats(), "nothing opens on a cancelled pick")
    eq(t.buf, vim.api.nvim_get_current_buf(), "back in the file")
    eq({}, world.selects(), "no vim.ui.select with telescope loaded")
  end))

  it("FR-011: without telescope, <leader>rP in a file no open PR touches offers no entry and leaves nothing open", tidy(function()
    local t = start(NONE)
    keys("<leader>rP")
    settle(300)
    for _, sel in ipairs(world.selects()) do
      eq({}, select_texts(sel), "no PR to offer")
      if not sel.answered then
        sel.cancel()
      end
    end
    wait_no_floats("every picker window to close")
    settle(200)
    eq({}, ow.floats(), "no preview and no peek")
    eq(t.buf, vim.api.nvim_get_current_buf(), "still in the file")
  end))

  it("FR-011: with telescope, <leader>rP in a file no open PR touches offers no entry and leaves nothing open", tidy(function()
    local t = start(NONE, { deps = TELESCOPE })
    keys("<leader>rP")
    settle(300)
    local prompt = telescope_prompt()
    if prompt then
      local picker = require("telescope.actions.state").get_current_picker(prompt)
      eq(0, type(picker.manager) == "table" and picker.manager:num_results() or 0, "no PR to offer")
      prompt_keys("<C-c>")
      wait_until("the picker to close", function()
        return telescope_prompt() == nil
      end)
    end
    wait_no_floats("every picker window to close")
    settle(200)
    eq({}, ow.floats(), "no preview and no peek")
    eq(t.buf, vim.api.nvim_get_current_buf(), "still in the file")
    eq({}, world.selects(), "no vim.ui.select with telescope loaded")
  end))
end)
