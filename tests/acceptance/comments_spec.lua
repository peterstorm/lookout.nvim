-- CT-6 acceptance: GitHub threads, their peek and thread view, replies and resolve toggles with GitHub's
-- refusals, the composer and its drafts, and draft relocation after a push (AS-038 to AS-043, AS-045,
-- AS-046; FR-050 to FR-053, FR-105; NFR-001 for reply, resolve and composer save). Production path only
-- (AD-15): the real `setup`, `:Review`, `:w` and `:q!` through Neovim's command dispatcher, keys through
-- Neovim's input with mappings applied (never a lookout function), the real event loop and the stand-in
-- gh; observed on the panel, signs, floats, the thread view, the captured vim.notify, the LSP-hover
-- stand-in, the review file on disk and the stand-in gh's call log.
--
-- The surface these tests read is declared in lua/lookout/types/comments.lua ("On screen", "The
-- composer", "The thread view and peek", "The GitHub boundary"); support/comments_world.lua documents
-- the threads, support/review_world.lua the repository (src/auth.lua's head lines: 32 `local secure =
-- true`, 40 `local v39 = 39`, 45 `local v44 = 44`), support/peer.lua the second Neovim holding the review
-- file's lock.

local world = require("support.world")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")
local peer = require("acceptance.support.peer")

local WAIT = world.WAIT_MS
local AUTH = "src/auth.lua"
local HEAD = rw.lines("head", AUTH)

local THREAD_OPEN = "  ● src/auth.lua:40  alice: should this be httpOnly?"
local THREAD_OPEN_RESOLVED = "  ✓ src/auth.lua:40  alice: should this be httpOnly?"
local THREAD_RESOLVED = "  ✓ src/auth.lua:52  bob: use a constant here"
local OPEN_ENTRY = "should this be httpOnly%?$" -- a panel pattern for the open thread's entry
local OPEN_TEXT = "should this be httpOnly?"
local SIGN_HL = { open = "LookoutThreadOpen", resolved = "LookoutThreadResolved", pending = "LookoutThreadPending" }

-- The seams (AD-15) ----------------------------------------------------------------------------------------

---The real setup (lua/lookout/init.lua).
local function setup(w, extra)
  require("lookout").setup(w:setup_opts(extra))
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---`:w` in the current window (the composer's acwrite buffer).
local function write()
  vim.api.nvim_cmd({ cmd = "write" }, {})
end

---`:q!` in the current window.
local function force_quit()
  vim.api.nvim_cmd({ cmd = "quit", bang = true }, {})
end

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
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

-- The world ---------------------------------------------------------------------------------------------------

---@param opts { serve: comments_world.ServeOpts?, setup: table? }?
---@return review_world.World
local function start(opts)
  opts = opts or {}
  local w = cw.new()
  cw.serve(w, opts.serve)
  w:enter()
  setup(w, opts.setup)
  return w
end

---A Neovim restart: only disk state crosses. `between` runs while no lookout is loaded (a push).
---@param w review_world.World
---@param between fun()?
local function restart(w, between)
  world.restart()
  world.reset()
  if between then
    between()
  end
  cw.serve(w)
  w:enter()
  setup(w)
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
  review("142")
  wait_for("the review panel of #142", panel_ready)
  return vim.api.nvim_get_current_tabpage()
end

---<CR> on a file's panel line; waits until the pane shows it with `lines`.
local function open_file(path, lines)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path) and vim.deep_equal(lines, rw.buf_lines(buf))
  end)
  local win, buf = rw.pane()
  return assert(win), assert(buf)
end

---Scrolls a window so `line` is its top line (room below it for a composer).
local function to_top(win, line)
  rw.focus(win, line)
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! zt")
  end)
end

local function cursor_line()
  return vim.api.nvim_win_get_cursor(0)[1]
end

---True when a line of `lines` contains `needle` (plain).
local function contains(lines, needle)
  for _, l in ipairs(lines) do
    if l:find(needle, 1, true) then
      return true
    end
  end
  return false
end

-- The panel ----------------------------------------------------------------------------------------------------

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

local function threads_block(tab)
  return section_block(rw.panel_lines(tab), "Threads")
end

local function pending_block(tab)
  return section_block(rw.panel_lines(tab), "Pending")
end

local function outdated_block(tab)
  return section_block(rw.panel_lines(tab), "Outdated")
end

-- The composer and the thread view ---------------------------------------------------------------------------

---Waits for the composer float a key opened; answers its window and buffer.
local function composer()
  wait_for("the composer float", function()
    return rw.in_float() and cw.editing() ~= nil
  end)
  local win = vim.api.nvim_get_current_win()
  return win, vim.api.nvim_win_get_buf(win)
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

---c on a line of the file pane, the text typed, :w, the float closed.
local function draft_at(line, text)
  rw.focus(assert(rw.pane()), line)
  press("c")
  composer()
  type_text(text)
  write()
  close_composer()
end

---<CR> on a thread's panel entry; waits for the reply area (the current window) beside the
---conversation holding `needle`. Answers the reply area's buffer.
local function open_thread(pattern, needle)
  rw.focus_panel(pattern)
  press("<CR>")
  wait_for("the thread view", function()
    return cw.editing() ~= nil and cw.conversation(needle) ~= nil
  end)
  return assert(cw.editing())
end

---The pane's thread and draft sign lines by state; nil while there is no pane.
local function pane_signs()
  local _, buf = rw.pane()
  if buf == nil then
    return nil
  end
  return {
    open = cw.sign_lines(buf, SIGN_HL.open),
    resolved = cw.sign_lines(buf, SIGN_HL.resolved),
    pending = cw.sign_lines(buf, SIGN_HL.pending),
  }
end

---Messages shown since `before` messages had been shown.
local function messages_since(before)
  return vim.list_slice(world.notifications(), before + 1)
end

---The threadId variable of each logged call.
local function thread_ids(calls)
  return vim.tbl_map(function(c)
    return c.variables and c.variables.threadId
  end, calls)
end

-- A push that relocates drafts ----------------------------------------------------------------------------------

---Pushes #142's next head: src/auth.lua with line 45 rewritten in place, line 32 deleted and three lines
---added on top. So head line 40 (`local v39 = 39`) is now line 42; 32 is gone; 45 was rewritten.
---Answers the pushed lines; the caller serves the new head.
local function push_relocating(w)
  local pushed = vim.deepcopy(HEAD)
  pushed[45] = "local v44 = 4400"
  table.remove(pushed, 32)
  for i, l in ipairs({ "-- (c) lookout", "-- license: MIT", "" }) do
    table.insert(pushed, i, l)
  end
  w:push({ [AUTH] = pushed }, "Move session code down")
  return pushed
end

-- Threads on their lines -----------------------------------------------------------------------------------------

describe("threads on their lines", function()
  it("AS-038: open, resolved and pending (my draft) threads carry gutter signs that tell them apart", function()
    start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(45, "a draft at 45")
    wait_eq("the signs by state", { open = { 40 }, resolved = { 52 }, pending = { 45 } }, pane_signs)

    local _, buf = rw.pane()
    local text = {}
    for _, s in ipairs(cw.signs(assert(buf))) do
      text[s.hl] = s.text
    end
    local defs = {}
    for state, hl in pairs(SIGN_HL) do
      truthy((text[hl] or "") ~= "", hl .. " has a sign text")
      defs[state] = vim.api.nvim_get_hl(0, { name = hl, link = false })
      truthy(next(defs[state]) ~= nil, hl .. " is defined")
    end
    for _, pair in ipairs({ { "open", "resolved" }, { "open", "pending" }, { "resolved", "pending" } }) do
      local a, b = pair[1], pair[2]
      truthy(text[SIGN_HL[a]] ~= text[SIGN_HL[b]], ("%s and %s signs differ in text"):format(a, b))
      truthy(not vim.deep_equal(defs[a], defs[b]), ("%s and %s signs differ in highlight"):format(a, b))
    end
  end)

  it("AS-038: ]t and [t move between threads and drafts, resolved threads included", function()
    start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(45, "a draft at 45")
    -- every sign first: ]t only moves between threads already placed (they are read after the file shows)
    wait_eq("the signs by state", { open = { 40 }, resolved = { 52 }, pending = { 45 } }, pane_signs)
    rw.focus(assert(rw.pane()), 1)
    press("]t")
    eq(40, cursor_line(), "]t to the open thread")
    press("]t")
    eq(45, cursor_line(), "]t to the draft")
    press("]t")
    eq(52, cursor_line(), "]t to the resolved thread")
    press("[t")
    eq(45, cursor_line(), "[t back to the draft")
    press("[t")
    eq(40, cursor_line(), "[t back to the open thread")
  end)

  it("FR-050: the panel lists each thread with its state, place, author and first line", function()
    start()
    local tab = open_review()
    wait_eq("the Threads section", { "Threads  1 open · 1 resolved", THREAD_OPEN, THREAD_RESOLVED }, function()
      return threads_block(tab)
    end)
  end)

  it("AS-039: K on a thread's line shows the whole thread in a float", function()
    start()
    open_review()
    local win = open_file(AUTH, HEAD)
    cw.wait_signs(win, { 40, 52 })
    rw.focus(win, 40)
    press("K")
    wait_for("a lookout float showing the thread", function()
      local f = rw.float_with(OPEN_TEXT)
      local text = f and table.concat(f.lines, "\n") or ""
      return f ~= nil and f.safe and text:find("alice", 1, true) ~= nil and text:find("SameSite", 1, true) ~= nil
    end)
    eq(0, #world.hovers(), "the LSP hover is not called")
  end)

  it("AS-039: K on a line without a thread does what the LSP hover does", function()
    start()
    open_review()
    local win = open_file(AUTH, HEAD)
    cw.wait_signs(win, { 40, 52 }) -- the threads placed: line 10 has none because none is there
    rw.focus(win, 10)
    press("K")
    wait_for("the LSP hover stand-in", function()
      return #world.hovers() > 0
    end)
    settle(100)
    eq(1, #world.hovers(), "one hover")
    eq(nil, rw.float_with(OPEN_TEXT), "no thread shown")
  end)
end)

-- The thread view ------------------------------------------------------------------------------------------------

describe("the thread view", function()
  it("AS-040: <CR> on a thread in the panel opens its conversation as markdown and a reply area", function()
    start()
    open_review()
    local reply = open_thread(OPEN_ENTRY, OPEN_TEXT)
    local conv = assert(cw.conversation(OPEN_TEXT))
    local text = table.concat(conv.lines, "\n")
    truthy(text:find("alice", 1, true) and text:find("bob", 1, true), "both authors shown:\n" .. text)
    local first, second = text:find(OPEN_TEXT, 1, true), text:find("SameSite", 1, true)
    truthy(first and second and first < second, "the conversation, oldest first:\n" .. text)
    truthy(conv.buf ~= reply, "the reply area is its own buffer")
    eq({ "" }, rw.buf_lines(reply), "the reply area starts empty")
  end)

  it("AS-040: <C-s> in the reply area posts the reply to GitHub at once", function()
    local w = start()
    local tab = open_review()
    local reply = open_thread(OPEN_ENTRY, OPEN_TEXT)
    type_text("thanks, done")
    press("<C-s>")
    wait_for("the reply in the conversation", function()
      return cw.conversation("thanks, done") ~= nil
    end)
    local calls = cw.calls(cw.OPS.reply)
    eq(1, #calls, "one reply mutation")
    eq({ threadId = "PRRT_open", body = "thanks, done" }, { threadId = calls[1].variables.threadId, body = calls[1].variables.body })
    wait_eq("the reply area emptied", { "" }, function()
      return rw.buf_lines(reply)
    end)
    eq({ "Pending  0 drafts" }, pending_block(tab), "a reply is no draft")
    eq(0, #cw.drafts(w), "nothing stored as a draft")
  end)

  it("AS-040: <C-r> resolves an open thread and unresolves it again", function()
    start()
    local tab = open_review()
    open_thread(OPEN_ENTRY, OPEN_TEXT)
    press("<C-r>")
    wait_eq("the thread resolved", { "Threads  0 open · 2 resolved", THREAD_OPEN_RESOLVED, THREAD_RESOLVED }, function()
      return threads_block(tab)
    end)
    eq({ "PRRT_open" }, thread_ids(cw.calls(cw.OPS.resolve)), "one resolve")
    press("<C-r>")
    wait_eq("the thread open again", { "Threads  1 open · 1 resolved", THREAD_OPEN, THREAD_RESOLVED }, function()
      return threads_block(tab)
    end)
    eq({ "PRRT_open" }, thread_ids(cw.calls(cw.OPS.unresolve)), "one unresolve")
  end)
end)

-- GitHub refuses ---------------------------------------------------------------------------------------------------

describe("GitHub refuses a reply or a resolve", function()
  it("AS-041: a refused reply shows GitHub's reason once and keeps the text in the reply area and on disk", function()
    local w = start({ serve = { reply = "locked" } })
    open_review()
    local reply = open_thread(OPEN_ENTRY, OPEN_TEXT)
    type_text("please reconsider")
    local before = #world.notifications()
    press("<C-s>")
    wait_for("the refusal message", function()
      return #world.notifications() > before
    end)
    settle(300)
    local shown = messages_since(before)
    eq(1, #shown, "one message")
    truthy(shown[1].msg:find(cw.REASONS.locked, 1, true), "GitHub's reason in: " .. shown[1].msg)
    eq({ "please reconsider" }, rw.buf_lines(reply), "the text stays in the reply area")
    eq(nil, cw.conversation("please reconsider"), "nothing posted")
    wait_for("the refused reply stored", function()
      local r = cw.refused(w)
      return #r == 1 and r[1].text == "please reconsider" and r[1].id == "PRRT_open"
    end)
  end)

  it("AS-041: a refused reply is in the reply area again after a restart, and retrying posts it", function()
    local w = start({ serve = { reply = "forbidden" } })
    open_review()
    open_thread(OPEN_ENTRY, OPEN_TEXT)
    type_text("please reconsider")
    press("<C-s>")
    wait_for("the refused reply stored", function()
      return #cw.refused(w) == 1
    end)

    restart(w)
    open_review()
    local reply = open_thread(OPEN_ENTRY, OPEN_TEXT)
    wait_eq("the kept text", { "please reconsider" }, function()
      return rw.buf_lines(reply)
    end)
    press("<Esc><C-s>")
    wait_for("the retried reply posted", function()
      return cw.conversation("please reconsider") ~= nil
    end)
    local calls = cw.calls(cw.OPS.reply)
    eq(1, #calls, "one reply mutation")
    eq("please reconsider", calls[1].variables.body)
    wait_eq("the refused reply ended", 0, function()
      return #cw.refused(w)
    end)
  end)

  it("AS-041: after a refused resolve the thread shows the state GitHub has, and GitHub's reason once", function()
    local w = start({ serve = { resolve = "forbidden" } })
    local tab = open_review()
    open_thread(OPEN_ENTRY, OPEN_TEXT)
    eq({ "Threads  1 open · 1 resolved", THREAD_OPEN, THREAD_RESOLVED }, threads_block(tab))
    cw.thread(w, "PRRT_open").resolved = true -- someone else resolved it meanwhile
    cw.serve(w, { resolve = "forbidden" })
    local before = #world.notifications()
    press("<C-r>")
    wait_eq("the state GitHub has", { "Threads  0 open · 2 resolved", THREAD_OPEN_RESOLVED, THREAD_RESOLVED }, function()
      return threads_block(tab)
    end)
    settle(300)
    local shown = messages_since(before)
    eq(1, #shown, "one message")
    truthy(shown[1].msg:find(cw.REASONS.forbidden, 1, true), "GitHub's reason in: " .. shown[1].msg)
    eq({ "PRRT_open" }, thread_ids(cw.calls(cw.OPS.resolve)), "one resolve, refused")
    truthy(#cw.calls(cw.OPS.threads) >= 1, "the threads read again after the refusal")
  end)

  it("FR-051: a refused resolve leaves the thread open as GitHub has it", function()
    start({ serve = { resolve = "forbidden" } })
    local tab = open_review()
    open_thread(OPEN_ENTRY, OPEN_TEXT)
    local before = #world.notifications()
    press("<C-r>")
    wait_for("the refusal message", function()
      return #world.notifications() > before
    end)
    settle(300)
    local shown = messages_since(before)
    eq(1, #shown, "one message")
    truthy(shown[1].msg:find(cw.REASONS.forbidden, 1, true), "GitHub's reason in: " .. shown[1].msg)
    eq({ "Threads  1 open · 1 resolved", THREAD_OPEN, THREAD_RESOLVED }, threads_block(tab), "still open")
  end)

  it("FR-051: NFR-001 <C-s> in the reply area and <C-r> return within 50 ms while GitHub takes 1 s and the peer holds the review file's lock", function()
    local w = start({ serve = { delay_ms = 1000 } })
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(45, "seed the review file")
    wait_for("the review file", function()
      return cw.draft(w, "seed the review file") ~= nil
    end)
    local lock = cw.review_file(w) .. ".lock"
    local p = peer.start()

    open_thread(OPEN_ENTRY, OPEN_TEXT)
    type_text("on it")
    p:hold(lock, 1000)
    wait_for("the peer holding the lock", function()
      return p:holding()
    end)
    local monitor = tick_monitor()
    local ms = timed(function()
      press("<C-s>")
    end)
    local shown = vim.wait(WAIT + 1500, function()
      return cw.conversation("on it") ~= nil
    end, 5)
    local gap = monitor.stop()
    truthy(ms <= 50, ("<C-s> returned after %.1f ms"):format(ms))
    truthy(shown, "the reply shows once GitHub answers")
    truthy(gap <= 100, ("the longest gap between 10 ms timer ticks was %.1f ms"):format(gap))

    p:hold(lock, 1000)
    wait_for("the peer holding the lock again", function()
      return p:holding()
    end)
    monitor = tick_monitor()
    ms = timed(function()
      press("<C-r>")
    end)
    shown = vim.wait(WAIT + 1500, function()
      return vim.deep_equal({ "Threads  0 open · 2 resolved", THREAD_OPEN_RESOLVED, THREAD_RESOLVED }, threads_block(tab))
    end, 5)
    gap = monitor.stop()
    truthy(ms <= 50, ("<C-r> returned after %.1f ms"):format(ms))
    truthy(shown, "the resolved state shows once GitHub answers")
    truthy(gap <= 100, ("the longest gap between 10 ms timer ticks was %.1f ms"):format(gap))
  end)
end)

-- The composer --------------------------------------------------------------------------------------------------------

describe("the composer", function()
  it("AS-042: c opens a composer below the line, titled path:line (side), showing the line's code", function()
    start()
    open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 40)
    local line_row = vim.fn.screenpos(win, 40, 1).row
    press("c")
    local cwin, cbuf = composer()
    eq("src/auth.lua:40 (RIGHT)", cw.title(cwin))
    local top_row = vim.api.nvim_win_get_position(cwin)[1] + 1
    truthy(top_row > line_row, ("the composer (screen row %d) opens below line 40 (screen row %d)"):format(top_row, line_row))
    truthy(contains(cw.composer_code(cwin), HEAD[40]), "the line's code is shown")
    eq({ "" }, rw.buf_lines(cbuf), "the composer's text is only what I write")
  end)

  it("AS-042: c on a visual range is titled path:first-last (side) and shows at most 5 lines of its code", function()
    start()
    open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 33)
    vim.api.nvim_win_call(win, function()
      vim.cmd("normal! zR") -- the unchanged runs' folds (FR-033) open, so each j moves one line
    end)
    press("Vjjjjjjc")
    local cwin = composer()
    eq("src/auth.lua:33-39 (RIGHT)", cw.title(cwin))
    local code = cw.composer_code(cwin)
    local shown = 0
    for line = 33, 39 do
      if contains(code, HEAD[line]) then
        shown = shown + 1
      end
    end
    eq(5, shown, "5 of the range's 7 lines are shown")
  end)

  it("AS-042: S on a visual range opens the composer prefilled as a suggestion with the selected lines", function()
    local w = start()
    open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 40)
    vim.api.nvim_win_call(win, function()
      vim.cmd("normal! zR") -- the unchanged runs' folds (FR-033) open, so each j moves one line
    end)
    press("VjS")
    local cwin, cbuf = composer()
    eq("src/auth.lua:40-41 (RIGHT)", cw.title(cwin))
    local lines = rw.buf_lines(cbuf)
    local fence = rw.find(lines, "^```suggestion$")
    truthy(fence, "a suggestion block in:\n" .. table.concat(lines, "\n"))
    eq({ "```suggestion", HEAD[40], HEAD[41], "```" }, vim.list_slice(lines, fence, fence + 3), "prefilled with the selected lines")

    vim.api.nvim_win_set_cursor(cwin, { fence + 1, 0 })
    press("<Esc>cclocal v39 = 390<Esc>")
    write()
    wait_for("the suggestion stored", function()
      for _, d in ipairs(cw.drafts(w)) do
        if d.kind == "suggestion" then
          return d.path == AUTH
            and vim.deep_equal({ first = 40, last = 41 }, d.range)
            and vim.deep_equal({ HEAD[40], HEAD[41] }, d.snapshot)
            and vim.deep_equal({ "local v39 = 390", HEAD[41] }, d.replacement)
        end
      end
      return false
    end)
  end)

  it("AS-042: C opens a file-level composer, and saving stores a file-level draft", function()
    local w = start()
    local tab = open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 40)
    press("C")
    local cwin = composer()
    eq("src/auth.lua (file)", cw.title(cwin))
    type_text("this file needs a header")
    write()
    wait_for("the file-level draft stored", function()
      local d = cw.draft(w, "this file needs a header")
      return d ~= nil and d.kind == "file" and d.path == AUTH and d.commit == w:pr().head
    end)
    close_composer()
    wait_eq("listed as pending", { "Pending  1 draft", "  src/auth.lua  this file needs a header" }, function()
      return pending_block(tab)
    end)
  end)

  it("AS-043: <C-s> stores the draft, and commenting again on the same line resumes it", function()
    local w = start()
    local tab = open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 40)
    press("c")
    composer()
    type_text("nit: rename")
    press("<C-s>")
    wait_for("the draft stored", function()
      local d = cw.draft(w, "nit: rename")
      return d ~= nil and d.kind == "line" and d.path == AUTH and d.side == "RIGHT" and d.line == 40 and d.commit == w:pr().head
    end)
    wait_eq("listed as pending", { "Pending  1 draft", "  src/auth.lua:40  nit: rename" }, function()
      return pending_block(tab)
    end)
    close_composer()

    rw.focus(assert(rw.pane()), 40)
    press("c")
    local _, cbuf = composer()
    eq({ "nit: rename" }, rw.buf_lines(cbuf), "the draft resumed")
    eq(1, #cw.drafts(w), "still one draft")
  end)

  it("AS-043: :w stores the draft, q closes keeping it, and :q! discards it", function()
    local w = start()
    local tab = open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 45)
    press("c")
    composer()
    type_text("first words")
    write()
    wait_for("the draft stored by :w", function()
      return cw.draft(w, "first words") ~= nil
    end)

    type_text("second words")
    press("q")
    wait_for("the composer closed by q", function()
      return not rw.in_float()
    end)
    wait_for("q kept the text", function()
      return cw.draft(w, "second words") ~= nil
    end)
    eq(1, #cw.drafts(w), "one draft")

    rw.focus(assert(rw.pane()), 45)
    press("c")
    local _, cbuf = composer()
    eq({ "second words" }, rw.buf_lines(cbuf), "the draft resumed")
    force_quit()
    wait_for("the draft discarded", function()
      return #cw.drafts(w) == 0
    end)
    wait_eq("no pending draft", { "Pending  0 drafts" }, function()
      return pending_block(tab)
    end)
    eq(false, rw.in_float(), "the composer closed")
  end)

  it("FR-052: a range draft is stored with its range and resumed only when the same range is selected", function()
    local w = start()
    open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 33)
    press("Vjjc")
    composer()
    type_text("these three")
    write()
    close_composer()
    wait_for("the range draft stored", function()
      local d = cw.draft(w, "these three")
      return d ~= nil and d.kind == "range" and vim.deep_equal({ first = 33, last = 35 }, d.range)
    end)

    rw.focus(assert(rw.pane()), 33)
    press("Vjjc")
    local _, cbuf = composer()
    eq({ "these three" }, rw.buf_lines(cbuf), "the same range resumes its draft")
    close_composer()

    rw.focus(assert(rw.pane()), 34)
    press("c")
    _, cbuf = composer()
    eq({ "" }, rw.buf_lines(cbuf), "a line inside the range starts a new draft")
  end)

  it("FR-105: a draft is stored with the code it was written against", function()
    local w = start()
    open_review()
    local win = open_file(AUTH, HEAD)
    to_top(win, 32)
    press("Vjc")
    composer()
    type_text("secure by default?")
    write()
    wait_for("the draft and its code stored", function()
      local d = cw.draft(w, "secure by default?")
      return d ~= nil and d.commit == w:pr().head and vim.deep_equal({ HEAD[32], HEAD[33] }, d.snapshot)
    end)
  end)

  it("FR-052: NFR-001 the composer's <C-s> and :w return within 50 ms while the peer holds the review file's lock", function()
    local w = start()
    open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "first")
    wait_for("the review file", function()
      return cw.draft(w, "first") ~= nil
    end)
    local lock = cw.review_file(w) .. ".lock"
    local p = peer.start()

    for _, case in ipairs({
      { line = 45, text = "second", save = function()
        press("<C-s>")
      end, key = "<C-s>" },
      { line = 50, text = "third", save = write, key = ":w" },
    }) do
      rw.focus(assert(rw.pane()), case.line)
      press("c")
      composer()
      type_text(case.text)
      p:hold(lock, 1000)
      wait_for("the peer holding the lock", function()
        return p:holding()
      end)
      local monitor = tick_monitor()
      local ms = timed(case.save)
      local stored = vim.wait(WAIT + 1500, function()
        return cw.draft(w, case.text) ~= nil
      end, 5)
      local gap = monitor.stop()
      truthy(ms <= 50, ("%s returned after %.1f ms"):format(case.key, ms))
      truthy(stored, case.key .. ": the draft is stored once the lock is free")
      truthy(gap <= 100, ("%s: the longest gap between 10 ms timer ticks was %.1f ms"):format(case.key, gap))
      close_composer()
    end
  end)
end)

-- Relocation after a push ------------------------------------------------------------------------------------------------

describe("drafts after a push", function()
  it("AS-045: at R a draft whose lines a push moved follows them with a ↷ mark and no message", function()
    local w = start()
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "follow me")
    wait_eq("the draft", { "Pending  1 draft", "  src/auth.lua:40  follow me" }, function()
      return pending_block(tab)
    end)

    local pushed = push_relocating(w)
    cw.serve(w)
    eq(HEAD[40], pushed[42], "the pushed head moved line 40 to 42")
    local before = #world.notifications()
    rw.focus_panel("^#142")
    press("R")
    wait_eq("the draft on its moved line", { "Pending  1 draft", "  src/auth.lua:42 ↷  follow me" }, function()
      return pending_block(tab)
    end)
    open_file(AUTH, pushed)
    wait_eq("its sign on the moved line", { 42 }, function()
      local s = pane_signs()
      return s and s.pending
    end)
    settle(200)
    eq({}, messages_since(before), "no message")
  end)

  it("AS-046: at R a draft whose lines a push deleted moves to Outdated with its original code quoted", function()
    local w = start()
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(32, "check secure")
    wait_eq("the draft", { "Pending  1 draft", "  src/auth.lua:32  check secure" }, function()
      return pending_block(tab)
    end)

    push_relocating(w)
    cw.serve(w)
    rw.focus_panel("^#142")
    press("R")
    wait_eq("the draft outdated", { "Outdated  1", "  src/auth.lua:32  check secure", "    > local secure = true" }, function()
      return outdated_block(tab)
    end)
    eq({ "Pending  0 drafts" }, pending_block(tab), "no longer pending")
  end)

  it("FR-053: after a restart :Review relocates every draft; moved lines follow, deleted and rewritten lines go outdated", function()
    local w = start()
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(40, "follow me")
    draft_at(32, "check secure")
    draft_at(45, "v44 changes")
    wait_for("three drafts stored", function()
      return #cw.drafts(w) == 3
    end)

    local pushed
    restart(w, function()
      pushed = push_relocating(w)
    end)
    tab = open_review()
    wait_for("the drafts relocated", function()
      local pending, outdated = pending_block(tab), outdated_block(tab)
      return vim.deep_equal({ "Pending  1 draft", "  src/auth.lua:42 ↷  follow me" }, pending)
        and outdated[1] == "Outdated  2"
        and contains(outdated, "  src/auth.lua:32  check secure")
        and contains(outdated, "    > local secure = true")
        and contains(outdated, "  src/auth.lua:45  v44 changes")
        and contains(outdated, "    > local v44 = 44")
    end)
    open_file(AUTH, pushed)
    wait_eq("only the moved draft is drawn, never the rewritten line's", { 42 }, function()
      local s = pane_signs()
      return s and s.pending
    end)
  end)

  it("AS-046: an outdated draft can be edited, posted as a file-level comment, or deleted", function()
    local w = start()
    local tab = open_review()
    open_file(AUTH, HEAD)
    draft_at(32, "check secure")
    draft_at(45, "v44 changes")
    wait_for("two drafts stored", function()
      return #cw.drafts(w) == 2
    end)
    push_relocating(w)
    cw.serve(w)
    rw.focus_panel("^#142")
    press("R")
    wait_for("both drafts outdated", function()
      return outdated_block(tab)[1] == "Outdated  2"
    end)

    rw.focus_panel("check secure$")
    press("<CR>")
    local _, cbuf = composer()
    eq({ "check secure" }, rw.buf_lines(cbuf), "the outdated draft in the composer")
    type_text("check secure, edited")
    write()
    close_composer()
    wait_for("the edit stored, the draft still outdated", function()
      local outdated = outdated_block(tab)
      return cw.draft(w, "check secure, edited") ~= nil
        and outdated[1] == "Outdated  2"
        and contains(outdated, "  src/auth.lua:32  check secure, edited")
    end)

    rw.focus_panel("v44 changes$")
    press("C")
    local fwin, fbuf = composer()
    eq("src/auth.lua (file)", cw.title(fwin))
    local prefilled = table.concat(rw.buf_lines(fbuf), "\n")
    truthy(prefilled:find("v44 changes", 1, true) and prefilled:find("local v44 = 44", 1, true), "prefilled with the body and its code:\n" .. prefilled)
    write()
    close_composer()
    wait_for("the outdated draft now a file-level draft", function()
      local files = vim.tbl_filter(function(d)
        return d.kind == "file"
      end, cw.drafts(w))
      return outdated_block(tab)[1] == "Outdated  1"
        and #files == 1
        and files[1].path == AUTH
        and files[1].body:find("v44 changes", 1, true) ~= nil
        and files[1].body:find("local v44 = 44", 1, true) ~= nil
        and contains(pending_block(tab), "  src/auth.lua  v44 changes")
    end)

    rw.focus_panel("check secure, edited$")
    press("<CR>")
    composer()
    force_quit()
    wait_for("the outdated draft deleted", function()
      return outdated_block(tab)[1] == "Outdated  0" and cw.draft(w, "check secure, edited") == nil
    end)
  end)
end)
