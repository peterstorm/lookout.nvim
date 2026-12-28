-- CT-5 acceptance: every FR-037 key in the review tab, in the buffer kinds AD-17 gives it, plus remapping
-- and disabling through `keys`, and the worktree-buffer lhs that keep Vim's c, S, C and t. Production path
-- only (AD-15): the real `setup`, `:Review` through Neovim's command dispatcher, keys through Neovim's
-- input with mappings applied (never a lookout function), the real event loop and the stand-in gh;
-- observed on windows, buffers, the panel's lines, lookout's buffer-local maps (desc "lookout: …"), the
-- vim.ui.open and LSP-hover stand-ins, the stand-in gh's call log and the repository's refs.
--
-- The g? help this file fixes: a float listing each active key on its own line, the lhs first (after
-- optional indentation, in key notation: `<CR>`, `<Space>`, `]c`), then whitespace and its description.

local world = require("support.world")
local gh = require("support.gh")
local content = require("acceptance.support.review_content")
local github = require("acceptance.support.review_github")
local screen = require("acceptance.support.review_screen")
local cw = require("acceptance.support.comments_world")
local rd = require("acceptance.support.review_driver")

local HEAD = content.lines("head", "src/auth.lua")

-- The production-path driver (support.driver through review_driver): `:Review` through Neovim's command
-- dispatcher, keys through Neovim's input queue with mappings applied, every wait bounded.
local press, review, wait_for, wait_eq, settle = rd.press, rd.review, rd.wait_for, rd.wait_eq, rd.settle
local start, open_review, open_file, compose, pane_shows = rd.start, rd.open_review, rd.open_file, rd.compose, rd.pane_shows

local function cursor_line()
  return vim.api.nvim_win_get_cursor(0)[1]
end

---A window of the current tab other than the panel whose lookout buffer contains `needle`.
local function shown_elsewhere(needle)
  local _, panel_buf = screen.panel()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if buf ~= panel_buf and screen.is_safe(buf) and table.concat(screen.buf_lines(buf), "\n"):find(needle, 1, true) then
      return win
    end
  end
  return nil
end

---The lines of the g? help float, once one shows.
local function help_float()
  wait_for("the g? help float", function()
    for _, f in ipairs(screen.floats()) do
      if f.safe and screen.find(f.lines, "^%s*g%?%s") then
        return true
      end
    end
    return false
  end)
  for _, f in ipairs(screen.floats()) do
    if f.safe and screen.find(f.lines, "^%s*g%?%s") then
      return f.lines
    end
  end
  return {}
end

---True when the help lists `lhs` at the start of a line.
local function lists(lines, lhs)
  return screen.find(lines, "^%s*" .. vim.pesc(lhs) .. "%s") ~= nil
end

local function opened_last()
  local opened = world.opened()
  return opened[#opened]
end

describe("hunk, file and thread motions", function()
  it("FR-037: ]c and [c jump between the hunks of the inline pane", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 10)
    press("]c")
    eq(32, cursor_line(), "]c from line 10")
    press("]c")
    eq(47, cursor_line(), "]c from line 32")
    press("[c")
    eq(32, cursor_line(), "[c from line 47")
  end)

  it("FR-037: ]c and [c jump between hunks in the side-by-side mode", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 10)
    press("t")
    wait_for("the side-by-side diff", function()
      return screen.split() ~= nil
    end)
    local s = assert(screen.split())
    screen.focus(s.head, 10)
    press("]c")
    eq(32, cursor_line(), "]c from line 10")
    press("]c")
    eq(47, cursor_line(), "]c from line 32")
    press("[c")
    eq(32, cursor_line(), "[c from line 47")
  end)

  it("FR-037: ]f and [f open the next and previous file in panel order", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    vim.api.nvim_set_current_win(win)
    press("]f")
    wait_for("src/old.lua in the pane", function()
      return pane_shows("src/old.lua")
    end)
    vim.api.nvim_set_current_win((assert(screen.pane())))
    press("]f")
    wait_for("src/token.lua in the pane", function()
      return pane_shows("src/token.lua")
    end)
    vim.api.nvim_set_current_win((assert(screen.pane())))
    press("[f")
    wait_for("src/old.lua in the pane again", function()
      return pane_shows("src/old.lua")
    end)
  end)

  it("FR-037: ]u opens the next unviewed file", function()
    start()
    open_review("142")
    screen.focus_file("src/old.lua")
    press("<Space>")
    wait_for("src/old.lua viewed", function()
      local f = screen.file(screen.panel_lines(), "src/old.lua")
      return f ~= nil and f.status == "viewed"
    end)
    local win = open_file("src/auth.lua", HEAD)
    vim.api.nvim_set_current_win(win)
    press("]u")
    wait_for("src/token.lua in the pane, past the viewed src/old.lua", function()
      return pane_shows("src/token.lua")
    end)
  end)

  -- The ends of the order: ]f and [f stop at the last and first file (no wrap), and ]u finds nothing
  -- once every file is viewed. Each leaves the pane where it is, raising nothing and saying nothing.

  ---Presses `lhs` in the pane and lets the loop run: the pane must still show `path` in the same buffer.
  local function press_stays(lhs, path)
    local _, buf = screen.pane()
    vim.api.nvim_set_current_win((assert(screen.pane())))
    press(lhs)
    settle(300)
    truthy(pane_shows(path), ("%s on %s leaves the pane on it"):format(lhs, path))
    eq(buf, select(2, screen.pane()), lhs .. " keeps the pane's buffer")
  end

  it("FR-037: ]f on the last panel file and [f on the first leave the pane on that file, with no error or message", function()
    start()
    open_review("142")
    local paths = screen.paths(screen.panel_lines())
    truthy(#paths > 1, "the panel lists several files")
    vim.v.errmsg = ""
    open_file(paths[#paths])
    press_stays("]f", paths[#paths])
    open_file(paths[1])
    press_stays("[f", paths[1])
    eq("", vim.v.errmsg, "no error")
    eq({}, world.notifications(), "no message")
  end)

  it("FR-037: ]u with every file viewed leaves the pane on its file, with no error or message", function()
    start()
    open_review("142")
    local paths = screen.paths(screen.panel_lines())
    for _, path in ipairs(paths) do
      screen.focus_file(path)
      press("<Space>")
      wait_for(path .. " viewed", function()
        local f = screen.file(screen.panel_lines(), path)
        return f ~= nil and f.status == "viewed"
      end)
    end
    vim.v.errmsg = ""
    open_file(paths[2])
    press_stays("]u", paths[2])
    eq("", vim.v.errmsg, "no error")
    eq({}, world.notifications(), "no message")
  end)

  it("FR-037: ]t and [t jump between threads and drafts in the file", function()
    start({ threads = true })
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 45)
    press("c")
    compose("a draft at 45")
    wait_for("the draft listed", function()
      return screen.find(screen.panel_lines(), "^Pending  1 draft") ~= nil
    end)
    cw.wait_signs(win, { 40, 45 }) -- ]t moves between threads and drafts already placed
    screen.focus(assert(screen.pane()), 1)
    press("]t")
    eq(40, cursor_line(), "]t to the open thread")
    press("]t")
    eq(45, cursor_line(), "]t to the draft")
    press("[t")
    eq(40, cursor_line(), "[t back to the thread")
  end)

  ---Presses `lhs` in the current window and expects the cursor to stay on `line`, with no error or message.
  local function stays(lhs, line, what)
    press(lhs)
    settle(300)
    eq(line, cursor_line(), what)
    eq("", vim.v.errmsg, lhs .. ": no error")
    eq({}, world.notifications(), lhs .. ": no message")
  end

  it("FR-037: ]c past the last hunk and [c before the first leave the cursor where it is, with no error or message", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    settle(300) -- the pane places its cursor after it shows the file: let that land before moving it
    vim.v.errmsg = ""
    screen.focus(win, 47) -- the last hunk (head line 47 added)
    stays("]c", 47, "]c on the last hunk")
    screen.focus(win, 55) -- after the last hunk
    stays("]c", 55, "]c after the last hunk")
    screen.focus(win, 1) -- the first hunk (head lines 1-2 added)
    stays("[c", 1, "[c on the first hunk")
    screen.focus(win, 20)
    press("[c")
    eq(1, cursor_line(), "[c from line 20 reaches the first hunk, so the boundary above is the file's first hunk")
  end)

  it("FR-037: ]t past the last thread and [t before the first leave the cursor where it is, with no error or message", function()
    start({ threads = true })
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    cw.wait_signs(win, { 40, 52 }) -- the open thread at 40, the resolved one at 52
    settle(300) -- the pane places its cursor after it shows the file: let that land before moving it
    vim.v.errmsg = ""
    screen.focus(win, 52)
    stays("]t", 52, "]t on the last thread")
    screen.focus(win, 60)
    stays("]t", 60, "]t after the last thread")
    screen.focus(win, 40)
    stays("[t", 40, "[t on the first thread")
    screen.focus(win, 10)
    stays("[t", 10, "[t before the first thread")
  end)

  it("FR-037: ]t and [t in a file with no thread or draft leave the cursor where it is, with no error or message", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    settle(300) -- the pane places its cursor after it shows the file: let that land before moving it
    vim.v.errmsg = ""
    screen.focus(win, 30)
    stays("]t", 30, "]t with no thread")
    stays("[t", 30, "[t with no thread")
  end)
end)

describe("peek, working tree, layout and browser", function()
  it("FR-037: K on a thread line shows the thread", function()
    start({ threads = true })
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    cw.wait_signs(win, { 40 })
    screen.focus(win, 40)
    press("K")
    wait_for("the thread shown", function()
      return shown_elsewhere("should this be httpOnly?") ~= nil
    end)
    eq(0, #world.hovers(), "not the LSP hover")
  end)

  it("FR-037: K on a line without a thread falls back to the LSP hover", function()
    start({ threads = true })
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    cw.wait_signs(win, { 40 }) -- the threads placed: line 10 has none because none is there
    screen.focus(win, 10)
    press("K")
    wait_for("the hover stand-in", function()
      return #world.hovers() > 0
    end)
    eq(1, #world.hovers(), "one hover")
    eq(nil, shown_elsewhere("should this be httpOnly?"), "no thread shown")
  end)

  it("FR-037: gF opens the working tree's file at the matching line", function()
    local w = start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 50)
    press("gF")
    wait_for("the working tree's src/auth.lua", function()
      return screen.buf_path(vim.api.nvim_get_current_buf()) == w:path("src/auth.lua")
    end)
    -- head lines 48-62 are base lines 46-60, and main (the working tree) is the base
    eq(48, vim.api.nvim_win_get_cursor(0)[1], "head line 50 is the working tree's line 48")
    eq("local v48 = 48", vim.api.nvim_get_current_line())
  end)

  it("FR-037: t toggles the side-by-side mode", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 32)
    press("t")
    wait_for("the side-by-side diff", function()
      return screen.split() ~= nil
    end)
    vim.api.nvim_set_current_win(assert(screen.split()).head)
    press("t")
    wait_for("the inline pane", function()
      return screen.split() == nil and screen.pane() ~= nil
    end)
  end)

  it("FR-037: gx in the panel opens the PR, a commit or a thread in the browser", function()
    local w = start({ threads = true })
    open_review("142")
    screen.focus(assert(screen.panel()), 1)
    press("gx")
    wait_eq("the PR URL", content.URL .. "/pull/142", opened_last)

    screen.focus_panel("should this be httpOnly%?")
    press("gx")
    wait_eq("the thread URL", content.THREADS[1].url, opened_last)

    screen.focus_panel("^▸ Commits")
    press("<CR>")
    wait_for("the commit list", function()
      return screen.find(screen.panel_lines(), "Harden session cookie", 1) ~= nil
    end)
    screen.focus_panel("Harden session cookie")
    press("gx")
    wait_eq("the commit URL", content.URL .. "/commit/" .. w:pr().commits[1], opened_last)
  end)

  it("FR-037: gx in a file opens the blob at the cursor line", function()
    local w = start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 40)
    press("gx")
    wait_eq("the blob URL", ("%s/blob/%s/src/auth.lua#L40"):format(content.URL, w:pr().head), opened_last)
  end)

  it("group.gx-line: gx in a checked-out file with local commits opens the blob at the PR head's line", function()
    local mine = vim.list_extend({ "-- mine 1", "-- mine 2", "-- mine 3" }, HEAD)
    local w = start({ checkout = { local_commits = { { files = { ["src/auth.lua"] = mine }, message = "local note" } } } })
    open_review("142")
    local win, buf = open_file("src/auth.lua")
    eq("", vim.bo[buf].buftype, "precondition: the pane shows the real file")
    screen.focus(win, 43)
    press("gx")
    wait_eq("the blob URL", ("%s/blob/%s/src/auth.lua#L40"):format(content.URL, w:pr().head), opened_last)
  end)
end)

describe("panel actions", function()
  local PR_KEYS = {
    "]c", "[c", "]f", "[f", "]u", "]t", "[t", "K", "gF", "t", "gx", "g?", "s", "R", "i", "=",
    "<Space>", "<CR>", "<BS>", "q", "c", "S", "C",
  }

  it("FR-037: g? lists every active key with its lhs", function()
    start()
    open_review("142")
    screen.focus(assert(screen.panel()), 1)
    press("g?")
    local lines = help_float()
    for _, lhs in ipairs(PR_KEYS) do
      truthy(lists(lines, lhs), ("g? lists %s:\n%s"):format(lhs, table.concat(lines, "\n")))
    end
    eq(false, lists(lines, "D"), "a PR review has no catch-up to mark done:\n" .. table.concat(lines, "\n"))
  end)

  -- g? is a panel key (AD-17: not mapped in file buffers, see "panel-only keys" below), so the help is
  -- checked per review kind from the panel: a catch-up's lists D.
  it("FR-037: g? in a catch-up's panel lists D, the key that marks it done", function()
    local w = start()
    review("since", w.initial)
    wait_for("the catch-up panel", function()
      return screen.panel() ~= nil and screen.section(screen.panel_lines(), "Files") ~= nil
    end)
    screen.focus(assert(screen.panel()), 1)
    press("g?")
    local lines = help_float()
    truthy(lists(lines, "D"), "g? lists D:\n" .. table.concat(lines, "\n"))
    truthy(lists(lines, "g?"), "and itself:\n" .. table.concat(lines, "\n"))
  end)

  it("FR-037: s opens the submit view", function()
    start()
    open_review("142")
    screen.focus(assert(screen.panel()), 1)
    press("s")
    wait_for("the submit view", function()
      local f = screen.float_with("Comment")
      return f ~= nil and f.safe
    end)
  end)

  it("FR-037: R re-queries the PR index and the PR once each, then redraws the panel", function()
    start()
    open_review("142")
    settle(300)
    local index, detail = gh.count(github.OPS.index), gh.count(github.OPS.detail)
    local events = screen.record_events()
    screen.focus(assert(screen.panel()), 1)
    press("R")
    wait_for("the refresh", function()
      local panel_drawn = vim.iter(events.changes):any(function(c)
        return c.what == "panel"
      end)
      return gh.count(github.OPS.detail) > detail and panel_drawn
    end)
    settle(300)
    eq(index + 1, gh.count(github.OPS.index), "one index query")
    eq(detail + 1, gh.count(github.OPS.detail), "one PR-detail query")
  end)

  it("FR-037: i shows only what changed since my last look", function()
    local w = start()
    open_review("142")
    screen.focus_file("src/auth.lua")
    press("<Space>") -- review work records the reviewed head
    wait_for("src/auth.lua viewed", function()
      local f = screen.file(screen.panel_lines(), "src/auth.lua")
      return f ~= nil and f.status == "viewed"
    end)
    screen.focus(assert(screen.panel()), 1)
    press("q")
    wait_for("the review tab closed", function()
      return #vim.api.nvim_list_tabpages() == 1
    end)
    local util = content.lines("head", "src/util.lua")
    util[3] = "local t3 = 33"
    w:push({ ["src/util.lua"] = util }, "Tune util")
    w:serve()
    open_review("142")
    wait_for("the since-your-last-look line", function()
      return screen.find(screen.panel_lines(), "^↻ 1 commits? since your last look %[i%]$") ~= nil
    end)
    screen.focus(assert(screen.panel()), 1)
    press("i")
    wait_eq("the interdiff's files", { "src/util.lua" }, function()
      return screen.paths(screen.panel_lines())
    end)
  end)

  it("FR-037: D marks the catch-up done and moves the last-look point", function()
    local w = start()
    local tip = w.repo:rev("main")
    review("since", w.initial)
    wait_for("the catch-up panel", function()
      return screen.panel() ~= nil and screen.section(screen.panel_lines(), "Files") ~= nil
    end)
    screen.focus(assert(screen.panel()), 1)
    press("D")
    wait_eq("refs/lookout/last-look/main", tip, function()
      return vim.trim(w.repo:query({ "rev-parse", "--verify", "-q", "refs/lookout/last-look/main" }, { allow_failure = true }))
    end)
  end)

  it("FR-037: = expands a file's diff in the panel and collapses it again", function()
    start()
    open_review("142")
    screen.focus_file("src/user.lua")
    press("=")
    wait_for("the diff of src/user.lua in the panel", function()
      return screen.find(screen.panel_lines(), 'local u5 = "five"', 1) ~= nil
    end)
    screen.focus_file("src/user.lua")
    press("=")
    wait_for("the diff collapsed", function()
      return screen.find(screen.panel_lines(), 'local u5 = "five"', 1) == nil
    end)
  end)

  it("FR-037: = on a file and <CR> on the generated line expand independently of each other", function()
    start()
    open_review("142")
    screen.focus_file("src/user.lua")
    press("=")
    wait_for("the diff of src/user.lua in the panel", function()
      return screen.find(screen.panel_lines(), 'local u5 = "five"', 1) ~= nil
    end)
    screen.focus_panel("2 generated")
    press("<CR>")
    wait_for("the generated files listed", function()
      return screen.file(screen.panel_lines(), "gen/schema.lua") ~= nil
    end)
    truthy(screen.find(screen.panel_lines(), 'local u5 = "five"', 1) ~= nil, "src/user.lua's diff stays expanded")
    screen.focus_panel("generated")
    press("<CR>")
    wait_for("the generated files hidden", function()
      return screen.file(screen.panel_lines(), "gen/schema.lua") == nil
    end)
    truthy(screen.find(screen.panel_lines(), 'local u5 = "five"', 1) ~= nil, "src/user.lua's diff still expanded")
  end)

  it("FR-037: i without a last-reviewed head behind the PR's head leaves the whole PR in view", function()
    start()
    open_review("142")
    local lines = screen.panel_lines()
    eq(nil, screen.find(lines, "^↻"), "no since-your-last-look line on a PR never reviewed here")
    local files = screen.paths(lines)
    screen.focus(assert(screen.panel()), 1)
    press("i")
    settle(300)
    eq(2, #vim.api.nvim_list_tabpages(), "my tab and the review tab")
    eq(files, screen.paths(screen.panel_lines()), "the whole PR's files")
  end)
end)

describe("key configuration and buffer kinds", function()
  it("FR-037: keys remaps an action and false disables one: ]h moves, ]c and g? are unmapped", function()
    start({ setup = { keys = { next_hunk = "]h", help = false } } })
    open_review("142")
    local win, buf = open_file("src/auth.lua", HEAD)
    local _, panel_buf = screen.panel()
    eq(nil, screen.lookout_map(buf, "]c"), "]c unmapped in the pane")
    eq(nil, screen.lookout_map(assert(panel_buf), "]c"), "]c unmapped in the panel")
    eq(nil, screen.lookout_map(panel_buf, "g?"), "g? unmapped")
    truthy(screen.lookout_map(buf, "]h") ~= nil, "]h mapped")
    screen.focus(win, 10)
    press("]h")
    eq(32, cursor_line(), "]h moves to the next hunk")
  end)

  it("FR-037: g? shows a remapped key under its new lhs", function()
    start({ setup = { keys = { next_hunk = "]h" } } })
    open_review("142")
    screen.focus(assert(screen.panel()), 1)
    press("g?")
    local lines = help_float()
    truthy(lists(lines, "]h"), "]h listed:\n" .. table.concat(lines, "\n"))
    eq(false, lists(lines, "]c"), "]c not listed:\n" .. table.concat(lines, "\n"))
  end)

  it("FR-037: panel-only keys are mapped in the panel and not in file buffers; tab-wide keys in both", function()
    start()
    open_review("142")
    local _, buf = open_file("src/auth.lua", HEAD)
    local _, panel_buf = screen.panel()
    for _, lhs in ipairs({ "<CR>", "<BS>", "=", "<Space>", "i", "s", "R", "g?", "q" }) do
      truthy(screen.lookout_map(assert(panel_buf), lhs) ~= nil, lhs .. " mapped in the panel")
      eq(nil, screen.lookout_map(buf, lhs), lhs .. " not mapped in the file")
    end
    for _, lhs in ipairs({ "]c", "[c", "]f", "[f", "]u", "]t", "[t", "K", "gF", "gx", "t", "c", "S", "C" }) do
      truthy(screen.lookout_map(panel_buf, lhs) ~= nil, lhs .. " mapped in the panel")
      truthy(screen.lookout_map(buf, lhs) ~= nil, lhs .. " mapped in the file")
    end
  end)

  it("FR-037: in a checked-out file <leader>rc, <leader>rS, <leader>rC and <leader>rt act while c, S, C and t keep Vim's meaning", function()
    start({ checkout = {} })
    open_review()
    local win, buf = open_file("src/auth.lua", HEAD)
    for _, lhs in ipairs({ "<leader>rc", "<leader>rS", "<leader>rC", "<leader>rt" }) do
      truthy(screen.lookout_map(buf, lhs) ~= nil, lhs .. " mapped")
    end
    for _, lhs in ipairs({ "c", "S", "C", "t" }) do
      eq(nil, screen.lookout_map(buf, lhs), lhs .. " left to Vim")
    end

    screen.focus(win, 32)
    press("cwfoo<Esc>")
    eq("foo secure = true", vim.api.nvim_buf_get_lines(buf, 31, 32, false)[1], "cw changes a word")
    press("u")

    screen.focus(win, 32)
    press("<leader>rt")
    wait_for("the side-by-side diff", function()
      return screen.split() ~= nil
    end)
    vim.api.nvim_set_current_win(assert(screen.split()).head)
    press("<leader>rt")
    wait_for("the inline pane", function()
      return screen.split() == nil and screen.pane() ~= nil
    end)

    screen.focus(assert(screen.pane()), 40)
    press("<leader>rc")
    wait_for("the composer", screen.in_float)
  end)

  it("FR-037: in a snapshot's object buffer the bare c and t act", function()
    start()
    open_review("142")
    local win = open_file("src/auth.lua", HEAD)
    screen.focus(win, 32)
    press("t")
    wait_for("the side-by-side diff", function()
      return screen.split() ~= nil
    end)
    vim.api.nvim_set_current_win(assert(screen.split()).head)
    press("t")
    wait_for("the inline pane", function()
      return screen.split() == nil and screen.pane() ~= nil
    end)
    screen.focus(assert(screen.pane()), 40)
    press("c")
    wait_for("the composer", screen.in_float)
  end)
end)
