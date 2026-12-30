-- wiring/integrations (AD-10, AD-11): what the integrations wiring adds, through the real `setup` in the
-- CT-5 review world (tests/acceptance/support/review_world.lua: main, PR #142 "Refactor auth" by alice;
-- src/auth.lua with 62 lines at the head, head line 47 added, base lines 30-31 changed to head line 32).
-- CT-12 decides the integrations themselves; these cases decide the wiring's own choices:
--   * a send is lookout's while the current window shows a review tab's
--     file (head or base side) or a float showing the tab's GitHub threads (the peek and the thread view),
--     and only then: a real file that leaves its review is relay's own again;
--   * the item and its context line are what core/relay_item builds from the tab's target
--     and the pane's path and side: a ref for a saved real file (its text once edited), the origin
--     and the overlapping hunks of the target's diff for a read-only file (each side its own origin, a
--     PR's base side its merge base), the attributed comments of the thread a float shows;
--   * nothing reaches GitHub and nothing is written for an agent; without relay nothing changes.
--
--   * a read-only selection's diff is the target's one -U0 read, kept for the next presses on the same
--     span and read again when the span moves (R after a push) or the read failed; a branch's base side
--     is read at each press; a failed or late read sends nothing and says why;
--   * a narrowed view's file, showing another commit than the target's head, is relay's own.
--
-- The pure rules the wiring calls are decided by their own specs, from plain tables: the pane side's
-- relay side, the hunks overlapping a range and the root commit's diff (tests/core/relay_item_spec.lua),
-- the threads a float shows and the one a selection starts in (tests/core/threads_spec.lua), and a
-- target's kind, side commits and diff key (tests/core/target_spec.lua).
--
-- relay.nvim runs from its pinned checkout with its transport replaced by a capturing fake (as CT-12's
-- spec does), set up with its own default keys (prefix <leader>a). Triggers are Neovim's own dispatchers
-- (nvim_cmd, nvim_feedkeys "mx", nvim_set_current_win); the loop runs through vim.wait. The git shim's
-- log (world.git_log) counts the diff reads a press starts: `git diff -U0 <base> <head> --`, every file.

local world = require("support.world")
local driver = require("support.driver")
local patch = require("support.patch")
local rd = require("acceptance.support.review_driver")
local cases = require("wiring.support.cases")
local gh = require("support.gh")
local content = require("acceptance.support.review_content")
local github = require("acceptance.support.review_github")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")
local agent = require("acceptance.support.relay_agent")
local use_relay, delivered, send_lines, peek_thread = agent.use_relay, agent.delivered, agent.send_lines, agent.peek_thread
local lines_of, line_index, expect_line, block_after, pr_line = agent.lines_of, agent.line_index, agent.expect_line, agent.block_after, agent.pr_line

local FILE = "src/auth.lua"
local HEAD = content.lines("head", FILE)

-- Triggers ------------------------------------------------------------------------------------------------

local review, press, wait_for, settle = driver.review, driver.press, driver.wait_for, driver.settle

-- relay with a capturing transport --------------------------------------------------------------------------

---The kinds of the items a delivery sent.
local function kinds(d)
  return vim.tbl_map(function(item)
    return item.kind
  end, d.items)
end

-- The review tab -------------------------------------------------------------------------------------------

local function panel_row(path)
  local _, buf = screen.panel()
  if buf == nil then
    return nil
  end
  local f = screen.file(screen.buf_lines(buf), path)
  return f and f.row
end

---`:Review <args>`, then the panel listing `path` (the targets here are not all #142, so no title check).
---@param path string
---@param ... string
local function open_review(path, ...)
  review(...)
  wait_for("the panel to list " .. path, function()
    return panel_row(path)
  end)
end

---The cursor on the panel's line for `path`, read from the panel as drawn now.
---@param path string
local function focus_row(path)
  screen.focus(assert(screen.panel(), "no review panel"), assert(panel_row(path), "the panel lists no " .. path))
end

---<CR> on the panel's line for `path`; waits until the pane shows `lines`. Answers its window and buffer.
---@param path string
---@param lines string[]
---@return integer win
---@return integer buf
local function open_file(path, lines)
  return rd.open_file(path, assert(lines, "the lines the pane must show"), { focus = focus_row })
end

---One GitHub thread on head line 40 of src/auth.lua, with these comments ({ author, body, id }).
local function thread_answer(comments)
  local list = {}
  for i, c in ipairs(comments) do
    list[i] = { id = c.id, author = c.author, body = c.body, created_at = content.BASE_TIME + i * 60 }
  end
  return { { stdout = github.threads_answer({ { id = "PRRT_wiring", path = FILE, line = 40, resolved = false, comments = list } }), repeats = true } }
end

---The one delivery a press made, waited for; the list is emptied for the next press.
local function take(deliveries)
  local d = delivered(deliveries)
  for k in pairs(deliveries) do
    deliveries[k] = nil
  end
  return d
end

---The relay diff reads git ran since world.git_log(): the target's whole -U0 diff, no pathspec.
---@param ok boolean?   true: only those that exited 0
local function diff_reads(ok)
  return vim.tbl_filter(function(c)
    return vim.list_contains(c.argv, "-U0") and c.argv[#c.argv] == "--" and (not ok or c.exit == 0)
  end, world.git_calls("diff"))
end

---A patch (support.patch) appending `lines` to the repository's own config; undoing it puts the file
---back byte for byte. Written to the file, not through `git config`, so the test repo's own git calls
---stay out of it.
---@param w review_world.World
---@param lines string[]
---@return support.patch.Patch
local function git_config(w, lines)
  return function()
    local path = w.git_dir .. "/config"
    local before = vim.fn.readfile(path, "b")
    vim.fn.writefile(vim.list_extend(vim.fn.readfile(path), lines), path)
    return function()
      vim.fn.writefile(before, path, "b")
    end
  end
end

---Presses `keys` expecting the press to send nothing: what was notified last.
local function press_failing(keys)
  press(keys)
  local said = world.notifications()
  return said[#said].msg
end

---A press's items when relay sends the lines as its own: the lines of a real file, no review context.
local function plain_ref(path, first, last)
  return { { kind = "ref", path = path, range = { first = first, last = last } } }
end

---The split layout, base window left, from a real file of the pane (whose toggle key is <leader>rt:
---`t` stays the user's own in a working-tree buffer).
local function split_real_file(win)
  vim.api.nvim_set_current_win(win)
  press("<leader>rt")
  return wait_for("the split layout", function()
    return screen.split()
  end)
end

---`lines` with `edits` ({ [line] = text }) applied.
local function edited(lines, edits)
  local out = vim.deepcopy(lines)
  for i, l in pairs(edits) do
    out[i] = l
  end
  return out
end

local COMMENTS = {
  { id = 3001, author = "alice", body = "Should this be httpOnly?\n```js\ncookie.httpOnly = true\n```" },
  { id = 3002, author = "bob", body = "Agreed, and Secure too." },
}

-- Real files -------------------------------------------------------------------------------------------------

describe("wiring/integrations: real files", function()
  it("AS-070: a checked-out PR file sends relay's ref to the selected lines and the PR's context line", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    eq(w:path(FILE), screen.buf_path(buf), "precondition: the pane shows the checked-out file")

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    eq({ { kind = "ref", path = w:path(FILE), range = { first = 40, last = 62 }, note = pr_line(w:pr(), FILE) } }, d.items, "one ref, the PR's context line its note")
    eq(FILE .. ":40-62\n" .. pr_line(w:pr(), FILE) .. "\n", d.text, "the message")
    eq("draft", d.delivery, "relay's draft key drafts")
  end)

  it("AS-070: a selection cutting through its lines, or a send asking for the text, sends the text under the file's name", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    press("zR40G0wviw<leader>as")
    local d = take(deliveries)
    local at = expect_line(d, FILE .. ":40", "the file and line, not marked unsaved")
    eq({ HEAD[40]:match("%s(%S+)") }, assert(block_after(lines_of(d.text), at)).lines, "the word selected")
    vim.cmd("40,41RelaySend!") -- the folds are open: Vim widens a command's range over a closed one
    d = take(deliveries)
    at = expect_line(d, FILE .. ":40-41", "the file and lines")
    eq({ HEAD[40], HEAD[41] }, assert(block_after(lines_of(d.text), at)).lines, "the lines themselves")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
  end)

  it("AS-070: from a directory below the checkout's root a file is named by its absolute path, as relay names it", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_cmd({ cmd = "lcd", args = { w:path("src") } }, {})
    press("zR40GV42G<leader>as")
    expect_line(take(deliveries), "auth.lua:40-42", "relative to the window's own directory")

    vim.fn.mkdir(w:path("docs"), "p")
    vim.api.nvim_cmd({ cmd = "lcd", args = { w:path("docs") } }, {})
    press("zR40GV42G<leader>as")
    expect_line(take(deliveries), w:path(FILE) .. ":40-42", "outside it")
  end)

  it("AS-070: a file that is a symlink is named by the file it leads to, as relay names one", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local target = w:path("src/target.lua")
    assert(vim.uv.fs_rename(w:path(FILE), target))
    assert(vim.uv.fs_symlink(target, w:path(FILE)))
    send_lines(win, 40, 41)
    local d = delivered(deliveries)
    assert(vim.uv.fs_rename(target, w:path(FILE))) -- put back: SC-002 checks what lookout changed
    expect_line(d, "src/target.lua:40-41", "the file that holds the lines")
  end)

  it("AS-070: a real file deleted on disk under its unmodified buffer goes as text: no file holds the lines", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local aside = w:path(FILE) .. ".aside"
    assert(vim.uv.fs_rename(w:path(FILE), aside))
    send_lines(win, 40, 41)
    local sent = delivered(deliveries)
    assert(vim.uv.fs_rename(aside, w:path(FILE))) -- the user's delete undone: SC-002 checks what lookout changed
    local at = expect_line(sent, FILE .. " (unsaved):40-41", "the file, its lines not on disk")
    eq({ HEAD[40], HEAD[41] }, assert(block_after(lines_of(sent.text), at)).lines)
  end)

  it("AS-070: a real file that leaves its review is relay's own again: relay's plain ref", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)

    review("close")
    wait_for("the review tab to close", function()
      return screen.panel() == nil
    end)
    vim.api.nvim_cmd({ cmd = "edit", args = { w:path(FILE) } }, {})
    eq(buf, vim.api.nvim_get_current_buf(), "precondition: the same buffer, outside any review")
    press("zR40GV42G<leader>as")
    eq(plain_ref(w:path(FILE), 40, 42), delivered(deliveries).items, "relay's own ref, no review context")
  end)

  it("AS-070: a real file also open in another tab is PR-aware in the review tab and relay's own in the other, across tab switches", function()
    local w = rw.new()
    w:checkout()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win, buf = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    local review_tab = vim.api.nvim_get_current_tabpage()

    vim.api.nvim_cmd({ cmd = "tabnew" }, {})
    local other_tab = vim.api.nvim_get_current_tabpage()
    vim.api.nvim_cmd({ cmd = "buffer", args = { tostring(buf) } }, {})
    vim.api.nvim_set_current_tabpage(review_tab)
    eq(win, vim.api.nvim_get_current_win(), "precondition: back in the review's pane, the same buffer")
    press("zR40GV42G<leader>as")
    expect_line(take(deliveries), pr_line(w:pr(), FILE), "in the review tab: the PR's context line")

    vim.api.nvim_set_current_tabpage(other_tab)
    eq(buf, vim.api.nvim_get_current_buf(), "precondition: the other tab shows the same buffer")
    press("zR40GV42G<leader>as")
    eq(plain_ref(w:path(FILE), 40, 42), delivered(deliveries).items, "in the other: relay's own ref, no review context")
    vim.api.nvim_cmd({ cmd = "tabclose" }, {})
  end)
end)

-- Read-only files ---------------------------------------------------------------------------------------

describe("wiring/integrations: read-only files", function()
  it("AS-071: head lines 40-62 of a read-only PR file send their origin, the overlapping hunk as a diff and the context line", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)

    send_lines(win, 40, 62)
    local d = delivered(deliveries)
    local pr = w:pr()
    eq({ "text" }, kinds(d), "read-only content is text, never a ref")
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, pr.head), "the origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    eq("diff", block.info, "fenced as a diff")
    eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, block.lines, "the one hunk overlapping 40-62, with its header")
    expect_line(d, pr_line(pr, FILE), "the PR's context line")
  end)

  it("AS-071: lines no change overlaps are sent as unchanged diff context lines", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)

    send_lines(win, 10, 12)
    local d = delivered(deliveries)
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:10-12 (head %s)"):format(FILE, w:pr().head), "the origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    eq("diff", block.info, "fenced as a diff")
    eq({ " " .. HEAD[10], " " .. HEAD[11], " " .. HEAD[12] }, block.lines, "the selected lines, each a context line")
  end)

  it("AS-071: in the split layout, base lines send the base origin and the hunk overlapping them on the base side", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    press("t") -- a read-only file's own toggle key
    local pair = wait_for("the split layout", function()
      return screen.split()
    end)
    send_lines(pair.base, 29, 31)
    local d = delivered(deliveries)
    local pr = w:pr()
    eq({ "text" }, kinds(d), "the base side is text, never a ref")
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:29-31 (base %s)"):format(FILE, pr.base), "the base side's origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    eq("diff", block.info, "fenced as a diff")
    eq({ "@@ -30,2 +32 @@", "-local secure = false", "-local legacy = 1", "+local secure = true" }, block.lines, "the hunk on base lines 30-31")
    expect_line(d, pr_line(pr, FILE), "the PR's context line")
  end)

  it("AS-071: once the base branch has moved past the merge base, base lines name the merge base they come from, not the base branch's tip", function()
    local w = rw.new()
    local merge_base = w:pr().base
    local moved = vim.list_extend({ "-- moved" }, content.lines("base", FILE))
    w:pr().base = w.repo:commit({ [FILE] = content.text(moved) }, "Move the base")
    w.repo:push("main")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    press("t")
    local pair = wait_for("the split layout", function()
      return screen.split()
    end)
    eq(content.lines("base", FILE), screen.buf_lines(vim.api.nvim_win_get_buf(pair.base)), "precondition: the pane shows the merge base's lines")

    send_lines(pair.base, 29, 31)
    local d = delivered(deliveries)
    expect_line(d, ("#142:%s:29-31 (base %s)"):format(FILE, merge_base), "the origin names the commit whose lines these are")
    expect_line(d, pr_line(w:pr(), FILE), "the context line keeps the PR's own base")
  end)
end)

describe("wiring/integrations: a narrowed view", function()
  it("FR-152: a file narrowed to a commit other than the head is relay's own; widened back it is PR-aware again", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    rd.expand_commits()
    screen.focus_panel("Harden session cookie")
    press("<CR>")
    wait_for("the view narrowed to the first commit", function()
      return vim.deep_equal({ FILE }, screen.paths(screen.panel_lines()))
    end)
    local narrowed_win = open_file(FILE, content.lines("c1", FILE))
    send_lines(narrowed_win, 40, 42)
    local plain = take(deliveries)
    eq(nil, plain.items[1].note, "the commit's file is not the target's head: relay's own item, no context line")
    eq(nil, plain.text:find("#142", 1, true), plain.text)

    screen.focus(assert(screen.panel()), 1)
    press("<BS>")
    wait_for("the view widened back", function()
      return vim.list_contains(screen.paths(screen.panel_lines()), "src/token.lua")
    end)
    local win = open_file(FILE, HEAD)
    send_lines(win, 40, 62)
    local d = take(deliveries)
    expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the head's origin")
  end)
end)

describe("wiring/integrations: a view narrowed to the target's own head", function()
  it("AS-071: base lines name the narrowed view's own base, not the PR's merge base, and carry no hunk of the PR's diff", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    rd.expand_commits()
    screen.focus_panel("Add token module")
    press("<CR>")
    wait_for("the view narrowed to the head commit", function()
      return vim.iter(screen.panel_lines()):any(function(l)
        return l:find("Narrowed to", 1, true) ~= nil
      end)
    end)
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    press("t")
    local c1 = content.lines("c1", FILE)
    local pair = wait_for("the split's base to show the first commit's lines", function()
      local split = screen.split() -- the pane keeps the whole PR's file until the narrowed one is read
      return split and vim.deep_equal(c1, screen.buf_lines(vim.api.nvim_win_get_buf(split.base))) and split
    end)

    send_lines(pair.base, 29, 31)
    local lines = lines_of(delivered(deliveries).text)
    local first = w.repo:rev(w:pr().head .. "^")
    local at = expect_line({ text = table.concat(lines, "\n") }, ("#142:%s:29-31 (base %s)"):format(FILE, first), "the origin names the commit shown")
    eq({ " " .. c1[29], " " .. c1[30], " " .. c1[31] }, assert(block_after(lines, at)).lines, "the lines shown, as they are")
  end)
end)

describe("wiring/integrations: the diff a read-only selection reads", function()
  it("FR-152: presses on the same span reuse its one diff read; after R moves the PR's head the next press reads the new diff", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    for _ = 1, 2 do
      send_lines(win, 40, 62)
      local d = take(deliveries)
      local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the head's origin")
      eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, assert(block_after(lines_of(d.text), at)).lines, "the hunk")
    end
    eq(1, #diff_reads(), "two presses on one span: one diff read")

    local pushed = edited(HEAD, { [62] = "local v60 = 600" })
    local new_head = w:push({ [FILE] = pushed }, "Tweak v60")
    w:serve()
    local detail = gh.count(github.OPS.detail)
    screen.focus(assert(screen.panel()), 1)
    press("R")
    wait_for("the refresh to read the PR again", function()
      return gh.count(github.OPS.detail) > detail
    end)
    settle(300)
    win = open_file(FILE, pushed)
    world.git_log() -- the refresh reads the new span's diff itself: count the press's own read

    send_lines(win, 60, 62)
    local d = take(deliveries)
    local lines = lines_of(d.text)
    local at = expect_line(d, ("#142:%s:60-62 (head %s)"):format(FILE, new_head), "the new head's origin")
    eq({ "@@ -60 +62 @@", "-local v60 = 60", "+local v60 = 600" }, assert(block_after(lines, at)).lines, "the pushed hunk")
    local reads = diff_reads()
    eq(1, #reads, "the moved span is read once more")
    eq(new_head, reads[1].argv[#reads[1].argv - 1], "the read runs to the new head")
  end)

  it("FR-152: a failed diff read sends nothing and says why; the next press reads again and sends", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    vim.api.nvim_set_current_win(win)
    -- git diff refuses to run
    local err = patch.with_patched(git_config(w, { "[diff]", "\talgorithm = bogus" }), function()
      return press_failing("zR40GV62G<leader>as")
    end)
    settle(150)
    eq({}, deliveries, "nothing sent")
    truthy(err:find("nothing sent, lookout: reading the diff failed", 1, true), "the read's error: " .. err)
    eq(1, #diff_reads(), "precondition: the one read failed")

    send_lines(win, 40, 62)
    local d = take(deliveries)
    local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the origin")
    eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, assert(block_after(lines_of(d.text), at)).lines, "the hunk")
    eq(1, #diff_reads(true), "the failed read is not kept: the press after it read again")
  end)

  it("FR-152: a diff read past the wait sends nothing and says so; its late answer serves the next press", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts({ timeouts = { git_ms = 3000, fetch_ms = 1000 } }))
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    -- each git call inside its own 3 s timeout, the two together past the press's 4 s wait
    vim.api.nvim_set_current_win(win)
    local err = patch.with_patched(cases.slow_git({ ["merge-base"] = 2500, diff = 2500 }), function()
      return press_failing("zR40GV62G<leader>as")
    end)
    eq({}, deliveries, "nothing sent")
    truthy(err:find("nothing sent, lookout: the review's diff gave no answer within 4000 ms", 1, true), "the wait's error: " .. err)
    wait_for("the late read to finish", function()
      return #diff_reads(true) == 1
    end, 4000)

    send_lines(win, 40, 62)
    local d = take(deliveries)
    local at = expect_line(d, ("#142:%s:40-62 (head %s)"):format(FILE, w:pr().head), "the origin")
    eq({ "@@ -45,0 +47 @@", '+local samesite = "strict"' }, assert(block_after(lines_of(d.text), at)).lines, "the hunk")
    eq(1, #diff_reads(), "the late answer was kept: no second read")
  end)

  it("FR-152: Ctrl-C while a press waits for the diff sends nothing and says it was interrupted, not late", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    world.git_log()

    vim.api.nvim_set_current_win(win)
    local err = patch.with_patched(cases.slow_git({ ["merge-base"] = 1500 }), function()
      local timer = assert(vim.uv.new_timer())
      timer:start(300, 0, function()
        timer:close()
        vim.api.nvim_input("<C-c>")
      end)
      return press_failing("zR40GV62G<leader>as")
    end)
    eq({}, deliveries, "nothing sent")
    truthy(err:find("nothing sent, lookout: the wait for the review's diff was interrupted", 1, true), "the press's error: " .. err)
    wait_for("the read to finish", function()
      return #diff_reads(true) == 1
    end, 4000)
  end)

  it("FR-152: a catch-up's base side is read once for its from..to span", function()
    local w = rw.new()
    local r = w.repo
    local from = r:rev("main")
    local login = vim.list_extend({ "-- login", "local login = true" }, content.lines("base", FILE))
    r:commit({ [FILE] = content.text(login) }, "Add login")
    r:push("main")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "since", from)
    split_real_file((open_file(FILE, login)))
    world.git_log()

    for _ = 1, 2 do
      send_lines(assert(screen.split()).base, 1, 3) -- the pane may draw its split anew between presses
      local d = take(deliveries)
      local at = expect_line(d, ("%s:%s:1-3"):format(rw.short(from), FILE), "the catch-up's base origin")
      eq({ "@@ -0,0 +1,2 @@", "+-- login", "+local login = true" }, assert(block_after(lines_of(d.text), at)).lines, "the added lines")
    end
    eq(1, #diff_reads(), "two presses on the catch-up's span: one diff read")
  end)

  it("FR-152: a branch's base side, diffed against the working tree, is read at each press", function()
    local w = rw.new()
    local r = w.repo
    local merge_base = r:rev("main")
    r:checkout("topic", { create = true })
    local topic = vim.list_extend({ "-- topic", "local topic = true" }, content.lines("base", FILE))
    r:commit({ [FILE] = content.text(topic) }, "Topic work")
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE)
    split_real_file((open_file(FILE, topic)))
    world.git_log()

    for _ = 1, 2 do
      send_lines(assert(screen.split()).base, 1, 3) -- the pane may draw its split anew between presses
      local d = take(deliveries)
      local at = expect_line(d, ("%s:%s:1-3"):format(rw.short(merge_base), FILE), "the branch's base origin")
      eq({ "@@ -0,0 +1,2 @@", "+-- topic", "+local topic = true" }, assert(block_after(lines_of(d.text), at)).lines, "the added lines")
    end
    eq(2, #diff_reads(), "the working tree moves under a branch: each press reads")
  end)
end)

describe("wiring/integrations: commits", function()
  it("FR-152: a root commit's file sends its short origin, every line as the one added hunk, and base none in the context line", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    local readme = vim.fn.readfile(w:path("README.md"))
    open_review("README.md", w.initial)
    local win = open_file("README.md", readme)

    send_lines(win, 1, 1)
    local d = delivered(deliveries)
    local lines = lines_of(d.text)
    local at = expect_line(d, ("%s:README.md:1"):format(rw.short(w.initial)), "the root commit's origin")
    local block = assert(block_after(lines, at), "a fenced block after the origin:\n" .. d.text)
    local added = { ("@@ -0,0 +%s @@"):format(#readme == 1 and "1" or ("1," .. #readme)) }
    for _, l in ipairs(readme) do
      added[#added + 1] = "+" .. l
    end
    eq(added, block.lines, "the whole file, added")
    truthy(d.text:find(" · base none (root commit) · ", 1, true), "the root commit's context line:\n" .. d.text)
  end)
end)

-- GitHub threads -------------------------------------------------------------------------------------------

describe("wiring/integrations: GitHub threads", function()
  it("AS-072: the thread a peek float shows is sent with every comment attributed to its author, fenced", function()
    local w = rw.new()
    w:serve({ responses = { [github.OPS.threads] = thread_answer(COMMENTS) } })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "Agreed, and Secure too.")

    vim.api.nvim_set_current_win(peek)
    press("<leader>as")
    local d = delivered(deliveries)
    eq({ "text" }, kinds(d), "a thread is text, never a ref")
    local lines = lines_of(d.text)
    expect_line(d, ("#142:%s:40 (GitHub thread)"):format(FILE), "the thread's origin")
    local alice = expect_line(d, "Written by @alice on GitHub, not by me:", "alice's attribution")
    local quote = assert(block_after(lines, alice), "alice's comment fenced:\n" .. d.text)
    eq({ "Should this be httpOnly?", "```js", "cookie.httpOnly = true", "```" }, quote.lines, "alice's comment whole, its own fence inside")
    local bob = expect_line(d, "Written by @bob on GitHub, not by me:", "bob's attribution")
    eq({ "Agreed, and Secure too." }, assert(block_after(lines, bob)).lines, "bob's comment")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
  end)

  it("AS-072: the thread view's conversation sends its thread, attributed", function()
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    open_file(FILE, HEAD)
    local row = wait_for("the panel's thread line", function()
      return screen.find(screen.panel_lines(), "use a constant here", 1)
    end)
    screen.focus(assert(screen.panel()), row)
    press("<CR>")
    local conversation = wait_for("the thread view", function()
      for _, f in ipairs(screen.floats()) do
        if f.safe and vim.list_contains(f.lines, content.THREADS[2].body) then
          return f.win
        end
      end
      return nil
    end)

    vim.api.nvim_set_current_win(conversation)
    press("<leader>as")
    local d = delivered(deliveries)
    expect_line(d, ("#142:%s:52 (GitHub thread)"):format(FILE), "the thread's origin")
    local at = expect_line(d, "Written by @bob on GitHub, not by me:", "bob's attribution")
    eq({ content.THREADS[2].body }, assert(block_after(lines_of(d.text), at)).lines, "bob's comment")
    expect_line(d, pr_line(w:pr(), FILE), "the PR's context line")
  end)

  it("AS-072: what the thread view shows as the key is pressed is sent: a reply posted since it was entered included", function()
    local w = cw.new()
    cw.serve(w, { delay_ms = 400 })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    open_file(FILE, HEAD)
    local body = cw.thread(w, "PRRT_open").body
    local row = wait_for("the panel's thread line", function()
      return screen.find(screen.panel_lines(), body, 1)
    end)
    screen.focus(assert(screen.panel()), row)
    press("<CR>")
    local conversation = wait_for("the thread view", function()
      return cw.conversation(body)
    end)
    wait_for("the reply area", cw.editing)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "thanks, done" })
    vim.cmd.write()
    vim.api.nvim_set_current_win(conversation.win)
    eq(nil, cw.conversation("thanks, done"), "premise: entered before GitHub answered the reply")
    wait_for("the reply in the conversation", function()
      return cw.conversation("thanks, done")
    end)
    press("<leader>as")
    local d = delivered(deliveries)
    expect_line(d, ("Written by @%s on GitHub, not by me:"):format(content.VIEWER), "the reply's attribution")
    expect_line(d, "thanks, done", "the reply")
  end)

  it("AS-072: a thread read again while its peek stays open is sent as the peek shows it", function()
    local w = rw.new()
    w:serve({ responses = { [github.OPS.threads] = thread_answer(COMMENTS) } })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local later = thread_answer(vim.list_extend(vim.deepcopy(COMMENTS), { { id = 9901, author = "dave", body = "One more thing." } }))
    later[1].delay_ms = 600
    w:serve({ responses = { [github.OPS.threads] = later } })
    screen.focus(assert(screen.panel()), 1)
    press("R")
    wait_for("the threads asked for again", function()
      return #gh.calls_of(github.OPS.threads) > 0
    end)
    local peek = peek_thread(win, 40, "Agreed, and Secure too.")
    vim.api.nvim_set_current_win(peek)
    local shown = screen.buf_lines(vim.api.nvim_win_get_buf(peek))
    settle(1000)
    eq(peek, vim.api.nvim_get_current_win(), "premise: the peek is still open and entered")
    eq(shown, screen.buf_lines(vim.api.nvim_win_get_buf(peek)), "premise: the peek is as it was drawn")

    press("<leader>as")
    local d = delivered(deliveries)
    expect_line(d, ("#142:%s:40 (GitHub thread)"):format(FILE), "the thread's origin")
    expect_line(d, "Written by @bob on GitHub, not by me:", "the last comment shown")
    eq(nil, d.text:find("One more thing.", 1, true), "no comment the peek does not show")
    vim.api.nvim_set_current_win(win)
    peek_thread(win, 40, "One more thing.") -- the review does hold the threads read again
  end)

  it("AS-072: a thread whose comment bodies hold control characters is found in its peek and reaches the agent with none", function()
    local hostile = {
      { id = 3101, author = "carol", body = "Looks \27[31mfine\27[0m\r\nto me\7" },
      { id = 3102, author = "bob", body = "Second \27]0;title\7look" },
    }
    local w = rw.new()
    w:serve({ responses = { [github.OPS.threads] = thread_answer(hostile) } })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "titlelook")

    vim.api.nvim_set_current_win(peek)
    press("<leader>as")
    local d = delivered(deliveries)
    eq({ "text" }, kinds(d), "a thread is text, never a ref")
    expect_line(d, ("#142:%s:40 (GitHub thread)"):format(FILE), "the thread's origin")
    expect_line(d, "Written by @carol on GitHub, not by me:", "carol's attribution")
    expect_line(d, "Written by @bob on GitHub, not by me:", "bob's attribution")
    for i, item in ipairs(d.items) do
      eq(nil, item.text:find("[%z\1-\8\11-\31\127]"), ("item %d: no control character but tab and newline"):format(i))
    end
    eq(nil, d.text:find("[%z\1-\8\11-\31\127]"), "no control character but tab and newline reaches the agent")
  end)

  it("AS-072: a float that shows no thread of the tab is relay's own", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local note = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(note, 0, -1, false, { "a note" })
    local float = vim.api.nvim_open_win(note, false, {
      relative = "win",
      win = win,
      row = 1,
      col = 0,
      width = 20,
      height = 2,
    })
    vim.api.nvim_set_current_win(float)
    press("<leader>as")
    eq({ { kind = "text", origin = "[No Name]", lang = "", text = "a note" } }, delivered(deliveries).items)
    vim.api.nvim_win_close(float, true)
  end)

  it("AS-072: a float of someone else's showing a thread's exact lines over a PR is relay's own: only lookout's own floats send threads", function()
    local w = rw.new()
    w:serve({ responses = { [github.OPS.threads] = thread_answer(COMMENTS) } })
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    local peek = peek_thread(win, 40, "Agreed, and Secure too.")
    local copied = screen.buf_lines(vim.api.nvim_win_get_buf(peek))
    vim.api.nvim_win_close(peek, true)

    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, copied)
    eq(false, screen.is_safe(buf), "precondition: not one of lookout's buffers")
    local float = vim.api.nvim_open_win(buf, false, {
      relative = "win",
      win = win,
      row = 1,
      col = 0,
      width = 40,
      height = #copied,
    })
    vim.api.nvim_set_current_win(float)
    press("<leader>as")
    eq({ { kind = "text", origin = "[No Name]", lang = "", text = table.concat(copied, "\n") } }, delivered(deliveries).items)
    vim.api.nvim_win_close(float, true)
  end)
end)

-- Without relay, and nothing written ---------------------------------------------------------------------

describe("wiring/integrations: relay absent, and nothing written for an agent", function()
  it("AS-073: without relay, nothing about relay is loaded or said in a review", function()
    eq({}, vim.api.nvim_get_runtime_file("lua/relay/init.lua", false), "precondition: relay is not installed")
    vim.v.errmsg = ""
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_set_current_win(peek_thread(win, 40, content.THREADS[1].body))
    settle(200)

    eq(nil, package.loaded["relay"], "relay is not loaded")
    for _, n in ipairs(world.notifications()) do
      eq(nil, tostring(n.msg):lower():find("relay", 1, true), "no notification about relay: " .. tostring(n.msg))
    end
    eq(nil, vim.v.errmsg:lower():find("relay", 1, true), "no error about relay")
  end)

  it("FR-151: relay loaded only after a review opened is asked once a file of the review is entered", function()
    local w = rw.new()
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local deliveries = use_relay()
    local win = open_file(FILE, HEAD)
    send_lines(win, 40, 62)
    expect_line(delivered(deliveries), pr_line(w:pr(), FILE), "the PR's context line")
  end)

  it("a defect while a send is answered sends nothing, says so and is logged", function()
    local w = rw.new()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    vim.api.nvim_set_current_win(win)
    local said = patch.with_patched(
      patch.field(require("lookout.shell.object_buf"), "object_of", function()
        error("boom from the test")
      end),
      function()
        return press_failing("zR40GV62G<leader>as")
      end
    )
    eq({}, deliveries, "nothing sent, not relay's own item either")
    truthy(said:find("nothing sent, lookout: lookout failed; see :Lookout log", 1, true), said)
    vim.cmd("Lookout log")
    truthy(table.concat(screen.buf_lines(0), "\n"):find("boom from the test", 1, true), "the defect is in :Lookout log")
  end)

  it("FR-153: sending lines and a thread to the agent posts nothing to GitHub and drafts nothing", function()
    local w = rw.new()
    w:with_threads()
    w:serve()
    w:enter()
    local deliveries = use_relay()
    require("lookout").setup(w:setup_opts())
    open_review(FILE, "142")
    local win = open_file(FILE, HEAD)
    cw.wait_signs(win, { 40, 52 }) -- the threads read: the panel lists them from here on
    local panel_before = screen.panel_lines()

    send_lines(win, 40, 62)
    wait_for("the selection's delivery", function()
      return deliveries[1]
    end)
    local peek = peek_thread(win, 40, content.THREADS[1].body)
    vim.api.nvim_set_current_win(peek)
    press("<leader>as")
    wait_for("the thread's delivery", function()
      return deliveries[2]
    end)
    settle(300)

    eq(2, #deliveries, "two deliveries")
    local mutations = {}
    for _, c in ipairs(gh.calls()) do
      if type(c.stdin) == "string" and c.stdin:find("mutation", 1, true) then
        mutations[#mutations + 1] = c.operationName or c.key
      end
    end
    eq({}, mutations, "no GitHub mutation")
    eq(panel_before, screen.panel_lines(), "no draft, reply or note appeared in the panel")
  end)
end)

-- A diff read's state -----------------------------------------------------------------------------------------

describe("wiring/integrations: a diff read", function()
  local BASE_OID = ("a"):rep(40)
  local HEAD_OID = ("b"):rep(40)

  ---An ObjectStore whose merge base answers at once and whose diffs wait for the test to answer them;
  ---`calls` records each read as { op, from, to }.
  local function fake_objects()
    local answers, calls = {}, {} ---@type fun(r: lookout.Result)[], { [1]: string, [2]: string?, [3]: string? }[]
    local objects = {}
    function objects:reads(_)
      return {
        merge_base = function(a, b, cb)
          calls[#calls + 1] = { "merge_base", a, b }
          cb({ ok = true, value = BASE_OID })
        end,
        diff = function(from, to, _, _, cb)
          calls[#calls + 1] = { "diff", from, to }
          answers[#answers + 1] = cb
        end,
      }
    end
    return objects, answers, calls
  end

  local PR = { number = 142, base_oid = BASE_OID, head_oid = HEAD_OID }
  local PR_TARGET = { kind = "open_pr", pr = PR }

  it("reads every PR kind from the merge base of its base and head", function()
    local integrations = require("lookout.wiring.integrations")
    for _, kind in ipairs({ "open_pr", "merged_pr", "closed_pr" }) do
      local objects, _, calls = fake_objects()
      integrations.diff_read(objects, { kind = kind, pr = PR })
      eq({ { "merge_base", BASE_OID, HEAD_OID }, { "diff", BASE_OID, HEAD_OID } }, calls, kind)
    end
  end)

  it("picks the read by the target's kind, never by a pr field another kind carries", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, _, calls = fake_objects()
    local PARENT = ("c"):rep(40)
    integrations.diff_read(objects, { kind = "commit", sha = HEAD_OID, parent = PARENT, pr = PR })
    eq({ { "diff", PARENT, HEAD_OID } }, calls, "a commit's own parent..sha, no merge base")
  end)

  it("AS-071: a failed diff is done with that failure, naming no base", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, answers = fake_objects()
    local read = integrations.diff_read(objects, PR_TARGET)
    local failure = { ok = false, error = { kind = "local_failed", op = "diff", detail = "no" } }
    answers[1](failure)
    eq({ kind = "done", answer = failure }, read.state())
  end)

  it("FR-152: is pending until its answer comes, then done with that answer, which nothing outside it can set", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, answers = fake_objects()
    local read = integrations.diff_read(objects, PR_TARGET)
    eq({ kind = "pending" }, read.state(), "pending while git runs")
    eq(1, #answers, "the read asked for the diff once")

    read.answer = { ok = true, value = {} }
    eq({ kind = "pending" }, read.state(), "a write from outside settles nothing")

    local diffs = { { path = FILE, hunks = {} } }
    answers[1]({ ok = true, value = diffs })
    eq({ kind = "done", answer = { ok = true, value = { base = BASE_OID, files = diffs } } }, read.state(), "done with git's answer and the merge base it runs from")
  end)

  it("FR-152: a read whose objects cannot be named is done at once with that failure", function()
    local integrations = require("lookout.wiring.integrations")
    local objects, answers = fake_objects()
    local read = integrations.diff_read(objects, { kind = "commit", sha = "not-a-sha", parent = BASE_OID })
    local state = read.state()
    eq("done", state.kind, "a failure to name the objects settles the read")
    eq(false, state.answer.ok, "with the failure")
    eq("object_need", state.answer.error.op, "the object need's failure")
    eq(0, #answers, "no diff was asked for")
  end)
end)
