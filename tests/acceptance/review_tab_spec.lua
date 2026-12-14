-- CT-5 acceptance: the review tab (AS-021, AS-022, AS-026 to AS-037; FR-030, FR-034 to FR-036,
-- FR-038 to FR-040). Production path only (AD-15): the real `setup`, `:Review` through Neovim's command
-- dispatcher, keys through Neovim's input with mappings applied, the real event loop and the stand-in gh;
-- observed on tabs, windows, buffers, the panel's lines, the stand-in captures and the repository.
-- review_panel_spec.lua fixes the panel format these tests read (header line, byline, sections, file
-- lines `  <mark> <change> <path>…`); support/review_world.lua documents the repository and PR #142.

local world = require("support.world")
local rw = require("acceptance.support.review_world")

local WAIT = world.WAIT_MS
local HEAD = rw.lines("head", "src/auth.lua")

---The real setup (lua/lookout/init.lua).
local function setup(w, extra)
  require("lookout").setup(w:setup_opts(extra))
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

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

---@param opts { before: fun(w: review_world.World)?, checkout: table?, threads: boolean?, serve: table?, setup: table? }?
---@return review_world.World
local function start(opts)
  opts = opts or {}
  local w = rw.new()
  if opts.checkout then
    w:checkout(opts.checkout)
  end
  if opts.threads then
    w:with_threads()
  end
  if opts.before then
    opts.before(w)
  end
  w:serve(opts.serve)
  w:enter()
  setup(w, opts.setup)
  return w
end

---Polled from right after `:Review`, before the tab exists: no panel yet is "not ready".
local function panel_ready()
  if rw.panel() == nil then
    return false
  end
  local lines = rw.panel_lines()
  return lines[1] == "#142 Refactor auth" and rw.section(lines, "Files") ~= nil
end

local function open_review(...)
  review(...)
  wait_for("the review panel of #142", panel_ready)
end

---<CR> on a file's panel line; waits until the pane shows it (with `lines`, when given).
local function open_file(path, lines)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil
      and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
      and (lines == nil or vim.deep_equal(lines, rw.buf_lines(buf)))
  end)
  local win, buf = rw.pane()
  return assert(win), assert(buf)
end

local function compose(text)
  wait_for("the composer float", rw.in_float)
  press("<Esc>ggcG" .. text .. "<Esc>")
  vim.api.nvim_cmd({ cmd = "write" }, {})
  if rw.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

local function files_header()
  local lines = rw.panel_lines()
  local row = rw.section(lines, "Files")
  return row and lines[row]
end

local function byline()
  return rw.panel_lines()[2]
end

---`get` for a poll that spans a reopening (`:Review worktree`): nil while the current tab has no
---lookout panel, so the poll keeps waiting; the read after the poll then fails on the mismatch.
local function once_panel(get)
  return function()
    if rw.panel() == nil then
      return nil
    end
    return get()
  end
end

local function status()
  return require("lookout").review_status()
end

---The user's layout outside the tab `except`.
local function layout_without(except)
  return vim.tbl_filter(function(t)
    return t.tab ~= except
  end, rw.layout())
end

---A layout of two tabs: README.md beside src/user.lua, then src/util.lua. Ends in the first tab.
local function user_layout(w)
  vim.api.nvim_cmd({ cmd = "vsplit", args = { w:path("src/user.lua") } }, {})
  vim.api.nvim_cmd({ cmd = "tabedit", args = { w:path("src/util.lua") } }, {})
  vim.api.nvim_cmd({ cmd = "tabfirst" }, {})
end

describe("opening a review", function()
  it("AS-021: :Review on the PR's branch opens a new tab on that PR and leaves the other tabs and windows unchanged", function()
    local w = start({ checkout = {} })
    user_layout(w)
    local before = rw.layout()
    local user_tab = vim.api.nvim_get_current_tabpage()
    review()
    wait_for("the review panel of #142", panel_ready)
    local tab = vim.api.nvim_get_current_tabpage()
    truthy(tab ~= user_tab, "the review is in a new tab")
    eq(#before + 1, #vim.api.nvim_list_tabpages(), "one tab more")
    eq(before, layout_without(tab), "the other tabs and windows unchanged")
  end)

  for _, form in ipairs({ "142", "#142", rw.URL .. "/pull/142" }) do
    it(("AS-022: :Review %s opens #142, its files show the PR's content and are read-only"):format(form), function()
      start()
      open_review(form)
      local _, buf = open_file("src/auth.lua", HEAD)
      eq(HEAD, rw.buf_lines(buf), "the PR head's content")
      eq(false, vim.bo[buf].modifiable, "read-only")
      local _, token = open_file("src/token.lua")
      eq(rw.lines("head", "src/token.lua"), rw.buf_lines(token), "a file the working tree lacks")
      eq(false, vim.bo[token].modifiable, "read-only")
    end)
  end

  it("AS-032: :Review 99999 opens no tab and one message says the PR was not found", function()
    start({ serve = { details = {}, missing = { 99999 } } })
    local before = rw.layout()
    review("99999")
    wait_for("a message", function()
      return #world.notifications() > 0
    end)
    settle(300)
    eq(before, rw.layout(), "no tab, no window")
    local notes = world.notifications()
    eq(1, #notes, "one message: " .. vim.inspect(notes))
    truthy(tostring(notes[1].msg):find("99999", 1, true), "it names the PR: " .. tostring(notes[1].msg))
    truthy(tostring(notes[1].msg):lower():find("not found", 1, true), "it says not found: " .. tostring(notes[1].msg))
  end)

  it("FR-030: :Review 142 opens a new tab holding the review; the user's tabs, windows and buffers stay as they were", function()
    local w = start()
    user_layout(w)
    local before = rw.layout()
    local function buffer_names(layout)
      local names = {}
      for _, t in ipairs(layout) do
        for _, x in ipairs(t.wins) do
          names[#names + 1] = vim.api.nvim_buf_get_name(x.buf)
        end
      end
      return names
    end
    local names = buffer_names(before)
    open_review("142")
    local tab = vim.api.nvim_get_current_tabpage()
    eq(#before + 1, #vim.api.nvim_list_tabpages(), "one tab more")
    eq(before, layout_without(tab), "the user's tabs and windows unchanged")
    eq(names, buffer_names(layout_without(tab)), "the same buffers in them")
    truthy(rw.panel(tab) ~= nil, "the new tab holds the review panel")
  end)

  it("FR-030: NFR-001 :Review returns within 50 ms and the editor keeps running while the PR detail takes 1 s", function()
    start({ serve = { detail_delay_ms = 1000 } })
    local ticks = {}
    local timer = assert(vim.uv.new_timer())
    timer:start(10, 10, function()
      ticks[#ticks + 1] = vim.uv.hrtime()
    end)
    local t0 = vim.uv.hrtime()
    review("142")
    local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6
    local shown = vim.wait(WAIT + 1000, panel_ready, 5)
    timer:stop()
    timer:close()
    truthy(elapsed_ms <= 50, ("nvim_cmd returned after %.1f ms"):format(elapsed_ms))
    truthy(shown, "the panel shows once the detail answers")
    local gap = (ticks[1] and (ticks[1] - t0) or math.huge) / 1e6
    for i = 2, #ticks do
      gap = math.max(gap, (ticks[i] - ticks[i - 1]) / 1e6)
    end
    truthy(gap <= 100, ("the longest gap between 10 ms timer ticks was %.1f ms"):format(gap))
  end)
end)

describe("file content", function()
  it("FR-034: a snapshot review's files are read-only object buffers, never the working tree's files", function()
    local w = start()
    open_review("142")
    for _, path in ipairs({ "src/auth.lua", "src/user.lua" }) do
      local _, buf = open_file(path, rw.lines("head", path))
      eq(false, vim.bo[buf].modifiable, path .. " is read-only")
      truthy(rw.buf_path(buf) ~= w:path(path), path .. " is not the working tree's file")
    end
  end)

  it("FR-034: a checked-out review's files are the real files, editable", function()
    local w = start({ checkout = {} })
    open_review()
    local _, buf = open_file("src/auth.lua", HEAD)
    eq(w:path("src/auth.lua"), rw.buf_path(buf), "the working tree's file")
    eq("", vim.bo[buf].buftype, "a normal file buffer")
    eq(true, vim.bo[buf].modifiable, "editable")
  end)

  it("AS-034: :Review on the checked-out PR branch shows the real files, editable and savable, and says checked out", function()
    local w = start({ checkout = {} })
    open_review()
    wait_eq("line 2", "alice → main · ✓ checks · checked out", byline)
    local win, buf = open_file("src/auth.lua", HEAD)
    eq(w:path("src/auth.lua"), rw.buf_path(buf), "the working tree's file")
    eq("lua", vim.bo[buf].filetype, "detected like any file, so LSP attaches")
    vim.api.nvim_set_current_win(win)
    press("ggOlocal edited = 1<Esc>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    local fd = assert(io.open(w:path("src/auth.lua"), "rb"))
    local first = fd:read("*l")
    fd:close()
    eq("local edited = 1", first, "saved to disk")
    w.repo:snapshot() -- the user's own edit
  end)

  it("AS-035: a checked-out branch 2 commits ahead and 1 behind shows the divergence and anchors comments to the pushed head", function()
    local function prepend(n)
      local lines = rw.lines("base", "src/user.lua")
      for i = n, 1, -1 do
        table.insert(lines, 1, ("-- local note %d"):format(i))
      end
      return lines
    end
    local w = start({
      before = function(w)
        w:checkout({
          at = w:pr().commits[1],
          local_commits = {
            { files = { ["src/user.lua"] = prepend(1) }, message = "local one" },
            { files = { ["src/user.lua"] = prepend(2) }, message = "local two" },
          },
        })
      end,
    })
    open_review()
    wait_for("the divergence line", function()
      return rw.find(rw.panel_lines(), "^⚠ local %+2 / PR %+1 %(reviewing PR head%)$") ~= nil
    end)
    local win, buf = open_file("src/user.lua")
    eq(w:path("src/user.lua"), rw.buf_path(buf), "the real file")
    eq("local u8 = 8", rw.buf_lines(buf)[10], "local line 10 is the PR head's line 8")
    rw.focus(win, 10)
    press("<leader>rc")
    compose("anchored to the pushed head")
    wait_for("the draft at the pushed head's line 8", function()
      local lines = rw.panel_lines()
      local row = rw.find(lines, "src/user.lua:8", 1)
      return row ~= nil and rw.find(lines, "^Pending  1 draft") ~= nil
    end)
  end)

  it("FR-039: no divergence line when the checked-out branch is at the PR's head", function()
    start({ checkout = {} })
    open_review()
    wait_eq("line 2", "alice → main · ✓ checks · checked out", byline)
    eq(nil, rw.find(rw.panel_lines(), "^⚠"), "no divergence line")
  end)

  it("FR-039: a local commit the PR lacks reads local +1 / PR +0", function()
    start({
      checkout = { local_commits = { { files = { ["src/extra.lua"] = { "local x = 1" } }, message = "local only" } } },
    })
    open_review()
    wait_for("the divergence line", function()
      return rw.find(rw.panel_lines(), "^⚠ local %+1 / PR %+0 %(reviewing PR head%)$") ~= nil
    end)
  end)
end)

describe("private checkout", function()
  local function private_worktree(w)
    local root = w.git_dir .. "/lookout/worktrees/"
    for _, wt in ipairs(rw.worktrees(w.repo)) do
      if vim.startswith(wt.path, root) then
        return wt
      end
    end
    return nil
  end

  it("AS-036: :Review worktree reopens the snapshot review on a private detached checkout of #142", function()
    local w = start()
    open_review("142")
    wait_eq("line 2", "alice → main · ✓ checks · snapshot", byline)
    review("worktree")
    wait_eq("line 2", "alice → main · ✓ checks · checked out · private", once_panel(byline), WAIT * 2)
    local wt = private_worktree(w)
    truthy(wt ~= nil, "a worktree under <common>/lookout/worktrees: " .. vim.inspect(rw.worktrees(w.repo)))
    eq(true, wt.detached, "detached")
    eq(w:pr().head, wt.head, "at the PR head")
    truthy(vim.endswith(wt.path, "-142"), "named for #142: " .. wt.path)
    local _, buf = open_file("src/auth.lua", HEAD)
    eq(wt.path .. "/src/auth.lua", rw.buf_path(buf), "the private checkout's file")
    eq(true, vim.bo[buf].modifiable, "editable")
    eq("main", vim.trim(w.repo:query({ "rev-parse", "--abbrev-ref", "HEAD" })), "my branch unchanged")
  end)

  it("FR-040: :Review worktree leaves the user's own checkout, uncommitted changes and stash untouched", function()
    local w = start({
      before = function(w)
        w.repo:write({ ["src/util.lua"] = "local mine = true\n" })
        w.repo:git({ "stash", "push", "-q", "-m", "mine" })
        w.repo:write({ ["README.md"] = "edited by me\n" })
        w.repo:snapshot()
      end,
    })
    open_review("142")
    review("worktree")
    wait_eq("line 2", "alice → main · ✓ checks · checked out · private", once_panel(byline), WAIT * 2)
    truthy(private_worktree(w) ~= nil, "a private worktree")
    local fd = assert(io.open(w:path("README.md"), "rb"))
    eq("edited by me\n", fd:read("*a"), "the uncommitted edit stays")
    fd:close()
    eq(" M README.md\n", w.repo:query({ "status", "--porcelain" }), "the user's status unchanged")
    -- branch, index, stash and other refs: the after-each SC-002 check
  end)

  it("AS-037: when the private checkout cannot be created one message explains it and the snapshot review stays usable", function()
    local w = start({
      before = function(w)
        w:block_worktrees()
      end,
    })
    open_review("142")
    review("worktree")
    wait_for("a message", function()
      return #world.notifications() > 0
    end, WAIT * 2)
    settle(300)
    eq(1, #world.notifications(), "one message: " .. vim.inspect(world.notifications()))
    eq("alice → main · ✓ checks · snapshot", byline(), "still the snapshot review")
    eq(nil, private_worktree(w), "no worktree")
    local _, buf = open_file("src/auth.lua", HEAD)
    eq(false, vim.bo[buf].modifiable, "the snapshot's read-only file")
  end)
end)

describe("viewed marks", function()
  it("AS-027: <Space> marks the file viewed, counts it and moves to the next unviewed file", function()
    start()
    open_review("142")
    wait_eq("the header count", "Files  0/7 viewed", files_header)
    rw.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    local lines = rw.panel_lines()
    eq("viewed", assert(rw.file(lines, "src/auth.lua")).status)
    eq(assert(rw.file(lines, "src/old.lua")).row, rw.panel_cursor(), "the cursor on the next unviewed file")
  end)

  it("AS-027: <Space> skips viewed files when moving on", function()
    start()
    open_review("142")
    rw.focus_file("src/old.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    rw.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  2/7 viewed", files_header)
    eq(assert(rw.file(rw.panel_lines(), "src/token.lua")).row, rw.panel_cursor(), "past the viewed src/old.lua")
  end)

  it("AS-028: a push that changes a viewed file marks it changed; a viewed file the push left alone stays viewed", function()
    local w = start()
    open_review("142")
    rw.focus_file("src/auth.lua")
    press("<Space>")
    rw.focus_file("src/user.lua")
    press("<Space>")
    wait_eq("the header count", "Files  2/7 viewed", files_header)
    local pushed = rw.lines("head", "src/auth.lua")
    pushed[62] = "local v60 = 600"
    w:push({ ["src/auth.lua"] = pushed }, "Tweak v60")
    w:serve()
    rw.focus_panel("^#142")
    press("R")
    wait_for("src/auth.lua marked changed", function()
      local f = rw.file(rw.panel_lines(), "src/auth.lua")
      return f ~= nil and f.status == "changed"
    end)
    local lines = rw.panel_lines()
    eq("changed", rw.file(lines, "src/auth.lua").status, "•")
    truthy(vim.startswith(rw.file(lines, "src/auth.lua").text, "  • M src/auth.lua"), lines[rw.file(lines, "src/auth.lua").row])
    eq("viewed", assert(rw.file(lines, "src/user.lua")).status, "✓ kept")
  end)

  it("FR-035: <Space> on a viewed file toggles it back to unviewed", function()
    start()
    open_review("142")
    rw.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    rw.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  0/7 viewed", files_header)
    eq("unviewed", assert(rw.file(rw.panel_lines(), "src/auth.lua")).status)
  end)

  it("FR-035: ]u moves to the next unviewed file", function()
    start()
    open_review("142")
    rw.focus_file("src/old.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    rw.focus_file("src/auth.lua")
    press("]u")
    wait_for("the pane on src/token.lua, past the viewed src/old.lua", function()
      local _, buf = rw.pane()
      return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/src/token.lua")
    end)
  end)

  it("FR-035: viewed marks survive closing Neovim and reopening the review", function()
    local w = start()
    open_review("142")
    rw.focus_file("src/user.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    world.restart()
    world.reset()
    w:serve()
    w:enter()
    setup(w)
    open_review("142")
    wait_eq("the header count after restart", "Files  1/7 viewed", files_header)
    eq("viewed", assert(rw.file(rw.panel_lines(), "src/user.lua")).status)
  end)
end)

describe("narrowing", function()
  local function expand_commits()
    rw.focus_panel("^▸ Commits")
    press("<CR>")
    wait_for("the commit list", function()
      return rw.find(rw.panel_lines(), "Harden session cookie", 1) ~= nil
    end)
  end

  it("AS-029: <CR> on a commit narrows the review to that commit, <BS> widens it back", function()
    start()
    open_review("142")
    local all = { "src/auth.lua", "src/old.lua", "src/token.lua", "src/user.lua", "src/util.lua" }
    wait_eq("the files", all, function()
      return rw.paths(rw.panel_lines())
    end)
    expand_commits()
    rw.focus_panel("Harden session cookie")
    press("<CR>")
    wait_eq("the narrowed files", { "src/auth.lua" }, function()
      return rw.paths(rw.panel_lines())
    end)
    rw.focus(assert(rw.panel()), 1)
    press("<BS>")
    wait_eq("the widened files", all, function()
      return rw.paths(rw.panel_lines())
    end)
  end)

  it("FR-036: a narrowed review shows the file as that commit left it", function()
    start()
    open_review("142")
    expand_commits()
    rw.focus_panel("Harden session cookie")
    press("<CR>")
    wait_eq("the narrowed files", { "src/auth.lua" }, function()
      return rw.paths(rw.panel_lines())
    end)
    local _, buf = open_file("src/auth.lua", rw.lines("c1", "src/auth.lua"))
    eq(rw.lines("c1", "src/auth.lua"), rw.buf_lines(buf))
  end)
end)

describe("split and working tree", function()
  it("AS-026: t turns the inline pane into base left, head right, carrying the cursor line and folds; t again goes back", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    rw.focus(win, 47)
    press("t")
    wait_for("the side-by-side diff", function()
      return rw.split() ~= nil
    end)
    local s = assert(rw.split())
    eq(rw.lines("base", "src/auth.lua"), rw.buf_lines(vim.api.nvim_win_get_buf(s.base)), "base left")
    eq(HEAD, rw.buf_lines(vim.api.nvim_win_get_buf(s.head)), "head right")
    eq(47, vim.api.nvim_win_get_cursor(s.head)[1], "the cursor line")
    truthy(rw.foldclosed(s.head, 10) ~= -1, "the unchanged run folded")
    eq(-1, rw.foldclosed(s.head, 47), "the change open")
    vim.api.nvim_set_current_win(s.head)
    press("t")
    wait_for("the inline pane", function()
      return rw.split() == nil and rw.pane() ~= nil
    end)
    eq(47, vim.api.nvim_win_get_cursor((assert(rw.pane())))[1], "the cursor line back") -- pane() answers (win, buf)
  end)

  it("AS-030: gF on line 40 of a read-only PR file opens the working tree's file at the matching line", function()
    local w = start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    rw.focus(win, 40)
    press("gF")
    wait_for("the working tree's src/auth.lua", function()
      return rw.buf_path(vim.api.nvim_get_current_buf()) == w:path("src/auth.lua")
    end)
    local buf = vim.api.nvim_get_current_buf()
    eq("", vim.bo[buf].buftype, "a real file buffer, so LSP attaches")
    eq("lua", vim.bo[buf].filetype)
    eq(39, vim.api.nvim_win_get_cursor(0)[1], "head line 40 is the working tree's line 39")
    eq("local v39 = 39", vim.api.nvim_get_current_line())
  end)
end)

describe("status and closing", function()
  it("FR-038: the review status reads #<n> · <viewed>/<total> · <k> drafts and follows the marks", function()
    start()
    open_review("142")
    wait_eq("the status", "#142 · 0/7 · 0 drafts", status)
    rw.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the status", "#142 · 1/7 · 0 drafts", status)
  end)

  it("AS-031: with 3 files viewed and one draft the status reads #142 · 3/7 · 1 draft", function()
    start()
    open_review("142")
    for _, path in ipairs({ "src/auth.lua", "src/user.lua", "src/util.lua" }) do
      rw.focus_file(path)
      press("<Space>")
    end
    wait_eq("the header count", "Files  3/7 viewed", files_header)
    local win = open_file("src/auth.lua", HEAD)
    rw.focus(win, 40)
    press("c")
    compose("a draft")
    wait_eq("the status", "#142 · 3/7 · 1 draft", status)
  end)

  it("AS-033: q in the panel closes the review tab and the rest of the layout is unchanged", function()
    local w = start()
    user_layout(w)
    local before = rw.layout()
    open_review("142")
    local tab = vim.api.nvim_get_current_tabpage()
    rw.focus(assert(rw.panel()), 1)
    press("q")
    wait_for("the review tab to close", function()
      return not vim.api.nvim_tabpage_is_valid(tab)
    end)
    eq(before, rw.layout())
  end)

  it("AS-033: :Review close closes the review tab and the rest of the layout is unchanged", function()
    local w = start()
    user_layout(w)
    local before = rw.layout()
    open_review("142")
    local tab = vim.api.nvim_get_current_tabpage()
    open_file("src/auth.lua", HEAD)
    review("close")
    wait_for("the review tab to close", function()
      return not vim.api.nvim_tabpage_is_valid(tab)
    end)
    eq(before, rw.layout())
  end)
end)
