-- CT-5 acceptance: the review tab (AS-021, AS-022, AS-026 to AS-037; FR-030, FR-034 to FR-036,
-- FR-038 to FR-040). Production path only (AD-15): the real `setup`, `:Review` through Neovim's command
-- dispatcher, keys through Neovim's input with mappings applied, the real event loop and the stand-in gh;
-- observed on tabs, windows, buffers, the panel's lines, the stand-in captures and the repository.
-- review_panel_spec.lua fixes the panel format these tests read (header line, byline, sections, file
-- lines `  <mark> <change> <path>…`); support/review_world.lua documents the repository and PR #142.

local world = require("support.world")
local content = require("acceptance.support.review_content")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")
local rd = require("acceptance.support.review_driver")
local private_worktree = rw.private_worktree
local files_header = screen.files_header

local WAIT = world.WAIT_MS
local HEAD = content.lines("head", "src/auth.lua")

-- The production-path driver (support.driver through review_driver): `:Review` through Neovim's command
-- dispatcher, keys through Neovim's input queue with mappings applied, every wait bounded.
local press, review, wait_for, wait_eq, settle = rd.press, rd.review, rd.wait_for, rd.wait_eq, rd.settle
local start, panel_ready, open_review, open_file, compose, wait_pane = rd.start, rd.panel_ready, rd.open_review, rd.open_file, rd.compose, rd.wait_pane

local function byline()
  return screen.panel_lines()[2]
end

---`get` for a poll that spans a reopening (`:Review worktree`): nil while the current tab has no
---lookout panel, so the poll keeps waiting; the read after the poll then fails on the mismatch.
local function once_panel(get)
  return function()
    if screen.panel() == nil then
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
  end, screen.layout())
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
    local before = screen.layout()
    local user_tab = vim.api.nvim_get_current_tabpage()
    review()
    wait_for("the review panel of #142", panel_ready)
    local tab = vim.api.nvim_get_current_tabpage()
    truthy(tab ~= user_tab, "the review is in a new tab")
    eq(#before + 1, #vim.api.nvim_list_tabpages(), "one tab more")
    eq(before, layout_without(tab), "the other tabs and windows unchanged")
  end)

  for _, form in ipairs({ "142", "#142", content.URL .. "/pull/142" }) do
    it(("AS-022: :Review %s opens #142, its files show the PR's content and are read-only"):format(form), function()
      start()
      open_review(form)
      local _, buf = open_file("src/auth.lua", HEAD)
      eq(HEAD, screen.buf_lines(buf), "the PR head's content")
      eq(false, vim.bo[buf].modifiable, "read-only")
      local _, token = open_file("src/token.lua")
      eq(content.lines("head", "src/token.lua"), screen.buf_lines(token), "a file the working tree lacks")
      eq(false, vim.bo[token].modifiable, "read-only")
    end)
  end

  it("AS-032: :Review 99999 opens no tab and one message says the PR was not found", function()
    start({ serve = { details = {}, missing = { 99999 } } })
    local before = screen.layout()
    review("99999")
    wait_for("a message", function()
      return #world.notifications() > 0
    end)
    settle(300)
    eq(before, screen.layout(), "no tab, no window")
    local notes = world.notifications()
    eq(1, #notes, "one message: " .. vim.inspect(notes))
    truthy(tostring(notes[1].msg):find("99999", 1, true), "it names the PR: " .. tostring(notes[1].msg))
    truthy(tostring(notes[1].msg):lower():find("not found", 1, true), "it says not found: " .. tostring(notes[1].msg))
  end)

  it("FR-030: :Review 142 opens a new tab holding the review; the user's tabs, windows and buffers stay as they were", function()
    local w = start()
    user_layout(w)
    local before = screen.layout()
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
    truthy(screen.panel(tab) ~= nil, "the new tab holds the review panel")
  end)

  it("FR-030: NFR-001 :Review returns within 50 ms and the editor keeps running while the PR detail takes 1 s", function()
    local limits = require("support.budget").nfr001(1000)
    start({ serve = { detail_delay_ms = 1000 } })
    local nb = require("acceptance.support.nonblocking")
    local monitor = require("support.loop_monitor").start()
    local elapsed_ms = nb.timed(function()
      review("142")
    end)
    local shown = vim.wait(WAIT + 1000, panel_ready, 5)
    local gap = monitor.stop()
    truthy(elapsed_ms <= limits.return_ms, ("nvim_cmd returned after %.1f ms"):format(elapsed_ms))
    truthy(shown, "the panel shows once the detail answers")
    truthy(gap <= limits.gap_ms, ("the loop was blocked for %.1f ms"):format(gap))
  end)
end)

describe("file content", function()
  it("FR-034: a snapshot review's files are read-only object buffers, never the working tree's files", function()
    local w = start()
    open_review("142")
    for _, path in ipairs({ "src/auth.lua", "src/user.lua" }) do
      local _, buf = open_file(path, content.lines("head", path))
      eq(false, vim.bo[buf].modifiable, path .. " is read-only")
      truthy(screen.buf_path(buf) ~= w:path(path), path .. " is not the working tree's file")
    end
  end)

  it("FR-034: a checked-out review's files are the real files, editable", function()
    local w = start({ checkout = {} })
    open_review()
    local _, buf = open_file("src/auth.lua", HEAD)
    eq(w:path("src/auth.lua"), screen.buf_path(buf), "the working tree's file")
    eq("", vim.bo[buf].buftype, "a normal file buffer")
    eq(true, vim.bo[buf].modifiable, "editable")
  end)

  it("AS-034: :Review on the checked-out PR branch shows the real files, editable and savable, and says checked out", function()
    local w = start({ checkout = {} })
    open_review()
    wait_eq("line 2", "alice → main · ✓ checks · checked out", byline)
    local win, buf = open_file("src/auth.lua", HEAD)
    eq(w:path("src/auth.lua"), screen.buf_path(buf), "the working tree's file")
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
      local lines = content.lines("base", "src/user.lua")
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
      return screen.find(screen.panel_lines(), "^⚠ local %+2 / PR %+1 %(reviewing PR head%)$") ~= nil
    end)
    local win, buf = open_file("src/user.lua")
    eq(w:path("src/user.lua"), screen.buf_path(buf), "the real file")
    eq("local u8 = 8", screen.buf_lines(buf)[10], "local line 10 is the PR head's line 8")
    screen.focus(win, 10)
    press("<leader>rc")
    compose("anchored to the pushed head")
    wait_for("the draft at the pushed head's line 8", function()
      local lines = screen.panel_lines()
      local row = screen.find(lines, "src/user.lua:8", 1)
      return row ~= nil and screen.find(lines, "^Pending  1 draft") ~= nil
    end)
  end)

  it("FR-039: no divergence line when the checked-out branch is at the PR's head", function()
    start({ checkout = {} })
    open_review()
    wait_eq("line 2", "alice → main · ✓ checks · checked out", byline)
    eq(nil, screen.find(screen.panel_lines(), "^⚠"), "no divergence line")
  end)

  it("FR-039: a local commit the PR lacks reads local +1 / PR +0", function()
    start({
      checkout = { local_commits = { { files = { ["src/extra.lua"] = { "local x = 1" } }, message = "local only" } } },
    })
    open_review()
    wait_for("the divergence line", function()
      return screen.find(screen.panel_lines(), "^⚠ local %+1 / PR %+0 %(reviewing PR head%)$") ~= nil
    end)
  end)
end)

describe("private checkout", function()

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
    open_file("src/auth.lua", HEAD)
    wait_eq("the private checkout's file in the pane", wt.path .. "/src/auth.lua", function() -- after the read-only copy
      local _, buf = screen.pane()
      return buf and screen.buf_path(buf)
    end)
    eq(true, vim.bo[assert(select(2, screen.pane()))].modifiable, "editable")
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
    eq("edited by me\n", require("support.files").read(w:path("README.md")), "the uncommitted edit stays")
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
    screen.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    local lines = screen.panel_lines()
    eq("viewed", assert(screen.file(lines, "src/auth.lua")).status)
    eq(assert(screen.file(lines, "src/old.lua")).row, screen.panel_cursor(), "the cursor on the next unviewed file")
  end)

  it("AS-027: <Space> skips viewed files when moving on", function()
    start()
    open_review("142")
    screen.focus_file("src/old.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    screen.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  2/7 viewed", files_header)
    eq(assert(screen.file(screen.panel_lines(), "src/token.lua")).row, screen.panel_cursor(), "past the viewed src/old.lua")
  end)

  it("AS-028: a push that changes a viewed file marks it changed; a viewed file the push left alone stays viewed", function()
    local w = start()
    open_review("142")
    screen.focus_file("src/auth.lua")
    press("<Space>")
    screen.focus_file("src/user.lua")
    press("<Space>")
    wait_eq("the header count", "Files  2/7 viewed", files_header)
    local pushed = content.lines("head", "src/auth.lua")
    pushed[62] = "local v60 = 600"
    w:push({ ["src/auth.lua"] = pushed }, "Tweak v60")
    w:serve()
    screen.focus_panel("^#142")
    press("R")
    wait_for("src/auth.lua marked changed", function()
      local f = screen.file(screen.panel_lines(), "src/auth.lua")
      return f ~= nil and f.status == "changed"
    end)
    local lines = screen.panel_lines()
    eq("changed", screen.file(lines, "src/auth.lua").status, "•")
    truthy(vim.startswith(screen.file(lines, "src/auth.lua").text, "  • M src/auth.lua"), lines[screen.file(lines, "src/auth.lua").row])
    eq("viewed", assert(screen.file(lines, "src/user.lua")).status, "✓ kept")
  end)

  it("FR-035: <Space> on a viewed file toggles it back to unviewed", function()
    start()
    open_review("142")
    screen.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    screen.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the header count", "Files  0/7 viewed", files_header)
    eq("unviewed", assert(screen.file(screen.panel_lines(), "src/auth.lua")).status)
  end)

  it("FR-035: ]u moves to the next unviewed file", function()
    start()
    open_review("142")
    screen.focus_file("src/old.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    screen.focus_file("src/auth.lua")
    press("]u")
    wait_for("the pane on src/token.lua, past the viewed src/old.lua", function()
      local _, buf = screen.pane()
      return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/src/token.lua")
    end)
  end)

  it("FR-035: viewed marks survive closing Neovim and reopening the review", function()
    local w = start()
    open_review("142")
    screen.focus_file("src/user.lua")
    press("<Space>")
    wait_eq("the header count", "Files  1/7 viewed", files_header)
    world.restart()
    world.reset()
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    open_review("142")
    wait_eq("the header count after restart", "Files  1/7 viewed", files_header)
    eq("viewed", assert(screen.file(screen.panel_lines(), "src/user.lua")).status)
  end)
end)

describe("narrowing", function()

  it("AS-029: <CR> on a commit narrows the review to that commit, <BS> widens it back", function()
    start()
    open_review("142")
    local all = { "src/auth.lua", "src/old.lua", "src/token.lua", "src/user.lua", "src/util.lua" }
    wait_eq("the files", all, function()
      return screen.paths(screen.panel_lines())
    end)
    rd.expand_commits()
    screen.focus_panel("Harden session cookie")
    press("<CR>")
    wait_eq("the narrowed files", { "src/auth.lua" }, function()
      return screen.paths(screen.panel_lines())
    end)
    screen.focus(assert(screen.panel()), 1)
    press("<BS>")
    wait_eq("the widened files", all, function()
      return screen.paths(screen.panel_lines())
    end)
  end)

  it("FR-036: a narrowed review shows the file as that commit left it, the cursor on the same code, and <BS> the PR's again", function()
    start()
    open_review("142")
    local head_win = wait_pane("src/auth.lua", HEAD)
    screen.focus(head_win, 47)
    rd.expand_commits()
    screen.focus_panel("Harden session cookie")
    press("<CR>")
    wait_eq("the narrowed files", { "src/auth.lua" }, function()
      return screen.paths(screen.panel_lines())
    end)
    local c1 = content.lines("c1", "src/auth.lua")
    local win = wait_pane("src/auth.lua", c1)
    local at = vim.api.nvim_win_get_cursor(win)[1]
    eq(HEAD[47], c1[at], "on the code it was on")
    screen.focus(assert(screen.panel()), 1)
    press("<BS>")
    wait_pane("src/auth.lua", HEAD)
  end)
end)

describe("split and working tree", function()
  it("AS-026: t turns the inline pane into base left, head right, carrying the cursor line and folds; t again goes back", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 47)
    press("t")
    wait_for("the side-by-side diff", function()
      return screen.split() ~= nil
    end)
    local s = assert(screen.split())
    eq(content.lines("base", "src/auth.lua"), screen.buf_lines(vim.api.nvim_win_get_buf(s.base)), "base left")
    eq(HEAD, screen.buf_lines(vim.api.nvim_win_get_buf(s.head)), "head right")
    eq(47, vim.api.nvim_win_get_cursor(s.head)[1], "the cursor line")
    truthy(screen.foldclosed(s.head, 10) ~= -1, "the unchanged run folded")
    eq(-1, screen.foldclosed(s.head, 47), "the change open")
    vim.api.nvim_set_current_win(s.head)
    press("t")
    wait_for("the inline pane", function()
      return screen.split() == nil and screen.pane() ~= nil
    end)
    eq(47, vim.api.nvim_win_get_cursor((assert(screen.pane())))[1], "the cursor line back") -- pane() answers (win, buf)
  end)

  it("AS-030: gF on line 40 of a read-only PR file opens the working tree's file at the matching line", function()
    local w = start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 40)
    press("gF")
    wait_for("the working tree's src/auth.lua", function()
      return screen.buf_path(vim.api.nvim_get_current_buf()) == w:path("src/auth.lua")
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
    screen.focus_file("src/auth.lua")
    press("<Space>")
    wait_eq("the status", "#142 · 1/7 · 0 drafts", status)
  end)

  it("AS-031: with 3 files viewed and one draft the status reads #142 · 3/7 · 1 draft", function()
    start()
    open_review("142")
    for _, path in ipairs({ "src/auth.lua", "src/user.lua", "src/util.lua" }) do
      screen.focus_file(path)
      press("<Space>")
    end
    wait_eq("the header count", "Files  3/7 viewed", files_header)
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 40)
    press("c")
    compose("a draft")
    wait_eq("the status", "#142 · 3/7 · 1 draft", status)
  end)

  it("AS-033: q in the panel closes the review tab and the rest of the layout is unchanged", function()
    local w = start()
    user_layout(w)
    local before = screen.layout()
    open_review("142")
    local tab = vim.api.nvim_get_current_tabpage()
    screen.focus(assert(screen.panel()), 1)
    press("q")
    wait_for("the review tab to close", function()
      return not vim.api.nvim_tabpage_is_valid(tab)
    end)
    eq(before, screen.layout())
  end)

  it("AS-033: :Review close closes the review tab and the rest of the layout is unchanged", function()
    local w = start()
    user_layout(w)
    local before = screen.layout()
    open_review("142")
    local tab = vim.api.nvim_get_current_tabpage()
    open_file("src/auth.lua", HEAD)
    review("close")
    wait_for("the review tab to close", function()
      return not vim.api.nvim_tabpage_is_valid(tab)
    end)
    eq(before, screen.layout())
  end)
end)
