-- wiring/comments (AD-1): what the comments wiring adds over orchestrator/comments, through the real
-- `setup` in the CT-6 threads world (tests/acceptance/support/comments_world.lua: #142 with an open
-- thread on src/auth.lua line 40 and a resolved one on line 52). CT-6 and CT-7 decide the threads,
-- drafts and submission themselves; these cases decide the wiring's own choices: where each comment key
-- acts (the pane's line, the visual range, the pane's file when pressed in the panel, C on a draft's panel
-- entry turning that draft file-level), S refused on the
-- base's side, a comment key doing nothing in a tab whose pane shows no file (an empty commit's review),
-- K falling back to the LSP hover looked up at the press (also in that tab), ]t / [t over the pane's signs, s
-- reaching the tab's Comments, y copying a commit review's notes, and one Comments per Session reaching
-- every tab of it.
--
-- Triggers are Neovim's own dispatchers (nvim_cmd, nvim_feedkeys "mx"); the loop runs through vim.wait.
-- vim.notify is support.world's stand-in. Each case ends by closing every review tab it left open while
-- lookout is still loaded.

local world = require("support.world")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")

local WAIT = world.WAIT_MS
local AUTH = "src/auth.lua"

-- Triggers ------------------------------------------------------------------------------------------------

local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function wait_for(what, pred, ms, detail)
  local got
  local ok = vim.wait(ms or WAIT, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 10)
  if not ok then
    error(("timed out waiting for %s%s"):format(what, detail and ("; now: " .. vim.inspect(detail())) or ""), 2)
  end
  return got
end

local function settle(ms)
  vim.wait(ms or 200, function()
    return false
  end, 10)
end

local function messages()
  return vim.tbl_map(function(n)
    return tostring(n.msg)
  end, world.notifications())
end

local function has(s, needle)
  return s:find(needle, 1, true) ~= nil
end

-- The world ----------------------------------------------------------------------------------------------------

---@return review_world.World
local function start()
  local w = cw.new()
  cw.serve(w)
  w:enter()
  require("lookout").setup(w:setup_opts())
  return w
end

local function panel_ready()
  if rw.panel() == nil then
    return false
  end
  local lines = rw.panel_lines()
  return lines[1] == "#142 Refactor auth" and rw.section(lines, "Files") ~= nil
end

local function open_review()
  review("142")
  wait_for("the review panel of #142", panel_ready, WAIT * 2)
  return vim.api.nvim_get_current_tabpage()
end

---The review of a fresh empty commit on main: a tab whose pane shows no file, as it has none to show.
---@param w review_world.World
local function open_fileless(w)
  w.repo:git({ "commit", "--allow-empty", "-m", "Nothing changed here" })
  review(w.repo:rev("HEAD"))
  wait_for("the empty commit's panel", function()
    return rw.panel() ~= nil and rw.find(rw.panel_lines(), "^Files  0/0 viewed$") ~= nil
  end, WAIT * 2)
  return vim.api.nvim_get_current_tabpage()
end

---<CR> on a file's panel line; waits until the pane shows it. Answers the pane's window and buffer.
local function open_file(path)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
  end)
  local win, buf = rw.pane()
  return assert(win), assert(buf)
end

---The composer float a key opened: its window, once it holds the cursor.
local function composer()
  wait_for("the composer float", function()
    return rw.in_float() and cw.editing() ~= nil
  end)
  return vim.api.nvim_get_current_win()
end

---Types `text` into the current composer, stores it with :write and closes it.
local function write_draft(text)
  press("<Esc>ggcG" .. text .. "<Esc>")
  vim.api.nvim_cmd({ cmd = "write" }, {})
  if rw.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

local function close_reviews()
  local failed = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if vim.t[tab].lookout_panel ~= nil then
      vim.api.nvim_set_current_tabpage(tab)
      local closed, e = pcall(review, "close")
      if not closed then
        failed[#failed + 1] = tostring(e)
      end
    end
  end
  settle(100)
  if #failed > 0 then
    error(":Review close failed: " .. table.concat(failed, "; "), 0)
  end
end

---it(), then close_reviews whatever the case did; a failed close fails the case, after its own error.
local function case(name, fn)
  it(name, function()
    local ok, err = xpcall(fn, debug.traceback)
    local closed, close_err = pcall(close_reviews)
    if not ok then
      error(closed and err or (err .. "\n" .. close_err), 0)
    elseif not closed then
      error(close_err, 0)
    end
  end)
end

-- Where the comment keys act --------------------------------------------------------------------------------------

describe("comments wiring: the comment keys", function()
  case("AS-047: c in the file pane opens the composer on the cursor line; :write stores the draft and the panel counts it", function()
    local w = start()
    open_review()
    local win = open_file(AUTH)
    rw.focus(win, 44)
    press("c")
    eq(AUTH .. ":44 (RIGHT)", cw.title(composer()))
    write_draft("first draft")
    wait_for("the draft stored", function()
      return cw.draft(w, "first draft")
    end)
    wait_for("Pending  1 draft", function()
      return rw.find(rw.panel_lines(), "^Pending  1 draft$")
    end)
  end)

  case("AS-047: c in the panel acts on the pane's file at the pane's cursor line", function()
    start()
    open_review()
    local win = open_file(AUTH)
    vim.api.nvim_win_set_cursor(win, { 33, 0 })
    rw.focus(assert(rw.panel()), 1)
    press("c")
    eq(AUTH .. ":33 (RIGHT)", cw.title(composer()))
  end)

  case("AS-049: V…c in the file pane opens the composer on the visual range", function()
    start()
    open_review()
    local win = open_file(AUTH)
    rw.focus(win, 33)
    press("Vjjc")
    eq(AUTH .. ":33-35 (RIGHT)", cw.title(composer()))
    eq("n", vim.api.nvim_get_mode().mode:sub(1, 1), "Visual mode left")
  end)

  case("AS-047: C in the file pane opens the file-level composer", function()
    start()
    open_review()
    local win = open_file(AUTH)
    rw.focus(win, 10)
    press("C")
    eq(AUTH .. " (file)", cw.title(composer()))
  end)

  case("AS-046: C on a draft's panel entry opens it as a file-level composer prefilled with its body", function()
    local w = start()
    open_review()
    local win = open_file(AUTH)
    rw.focus(win, 44)
    press("c")
    composer()
    write_draft("make it file-level")
    wait_for("the draft stored", function()
      return cw.draft(w, "make it file-level")
    end)
    rw.focus_panel("make it file%-level$")
    press("C")
    local cwin = composer()
    eq(AUTH .. " (file)", cw.title(cwin))
    local text = table.concat(rw.buf_lines(vim.api.nvim_win_get_buf(cwin)), "\n")
    truthy(has(text, "make it file-level"), text)
  end)

  case("AS-047: c, S and C in a tab whose pane shows no file do nothing: no composer, no message, no draft", function()
    local w = start()
    open_fileless(w)
    local _, pane_buf = rw.pane()
    eq("", pane_buf and rw.buf_path(pane_buf), "the pane shows no file")
    local panel_win, panel_buf = rw.panel()
    for _, key in ipairs({ "c", "S", "C" }) do
      truthy(rw.lookout_map(assert(panel_buf), key), key .. " is lookout's in the panel")
      rw.focus(assert(panel_win), 1)
      press(key)
      settle(150)
      eq(false, rw.in_float(), key .. " opened no composer")
    end
    eq({}, messages())
    eq({}, cw.drafts(w), "no draft stored")
  end)

  case("AS-047: S on the base's side of the split says a suggestion changes the head and opens no composer", function()
    start()
    open_review()
    local win = open_file(AUTH)
    rw.focus(win, 32)
    press("t")
    local split = wait_for("the side-by-side diff", rw.split)
    rw.focus(split.base, 3)
    press("S")
    wait_for("a message", function()
      return #messages() > 0
    end)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(has(messages()[1], "suggestion"), messages()[1])
    eq(false, rw.in_float(), "no composer")
  end)
end)

-- Threads ---------------------------------------------------------------------------------------------------------

describe("comments wiring: thread keys", function()
  case("AS-047: ]t and [t move the pane's cursor between the thread signs", function()
    start()
    open_review()
    local win = open_file(AUTH)
    wait_for("the thread signs", function()
      local _, buf = rw.pane()
      return buf and #cw.signs(buf) >= 2
    end)
    rw.focus(win, 1)
    press("]t")
    eq(40, vim.api.nvim_win_get_cursor(win)[1])
    press("]t")
    eq(52, vim.api.nvim_win_get_cursor(win)[1])
    press("[t")
    eq(40, vim.api.nvim_win_get_cursor(win)[1])
  end)

  case("AS-047: K on a line without a thread calls the LSP hover looked up at the press", function()
    start()
    open_review()
    local win = open_file(AUTH)
    local hovered = 0
    local hover = vim.lsp.buf.hover
    vim.lsp.buf.hover = function()
      hovered = hovered + 1
    end
    cw.wait_signs(win, { 40, 52 }) -- the threads placed: line 3 has none because none is there
    local ok, e = pcall(function()
      rw.focus(win, 3)
      press("K")
      wait_for("the hover", function()
        return hovered == 1
      end)
    end)
    vim.lsp.buf.hover = hover
    assert(ok, e)
    eq(false, rw.in_float(), "no thread peek")
  end)

  case("AS-047: K in a tab whose pane shows no file falls back to the LSP hover", function()
    open_fileless(start())
    local _, panel_buf = rw.panel()
    truthy(rw.lookout_map(assert(panel_buf), "K"), "K is lookout's in the panel")
    local hovered = 0
    local hover = vim.lsp.buf.hover
    vim.lsp.buf.hover = function()
      hovered = hovered + 1
    end
    local ok, e = pcall(function()
      rw.focus(assert(rw.panel()), 1)
      press("K")
      wait_for("the hover", function()
        return hovered == 1
      end)
    end)
    vim.lsp.buf.hover = hover
    assert(ok, e)
    eq(false, rw.in_float(), "no thread peek")
    eq({}, messages())
  end)

  case("AS-047: K on a thread's line peeks it", function()
    start()
    open_review()
    local win = open_file(AUTH)
    wait_for("the thread signs", function()
      local _, buf = rw.pane()
      return buf and #cw.signs(buf) >= 2
    end)
    rw.focus(win, 40)
    press("K")
    wait_for("the thread peek", function()
      return rw.float_with("should this be httpOnly?")
    end)
  end)
end)

-- Submission and notes ------------------------------------------------------------------------------------------

describe("comments wiring: s and y", function()
  case("AS-047: s in the panel opens the submit view listing the tab's draft", function()
    start()
    open_review()
    local win = open_file(AUTH)
    rw.focus(win, 44)
    press("c")
    composer()
    write_draft("to submit")
    wait_for("Pending  1 draft", function()
      return rw.find(rw.panel_lines(), "^Pending  1 draft$")
    end)
    rw.focus(assert(rw.panel()), 1)
    press("s")
    wait_for("the submit view", function()
      return rw.float_with("Event: [Comment]") and rw.float_with("to submit")
    end)
  end)

  case("AS-058: y in a commit review's panel copies its local note as markdown with path:line and the quoted code", function()
    local w = start()
    local sha = w.repo:rev("main")
    review(sha)
    wait_for("the commit review's panel", function()
      return rw.panel() ~= nil and rw.section(rw.panel_lines(), "Files") ~= nil
    end, WAIT * 2)
    local win = open_file("src/user.lua")
    rw.focus(win, 3)
    press("c")
    composer()
    write_draft("a local note")
    local text = wait_for("the copied notes", function()
      vim.fn.setreg('"', "")
      rw.focus(assert(rw.panel()), 1)
      press("y")
      settle(100)
      local reg = vim.fn.getreg('"')
      return has(reg, "a local note") and reg
    end)
    local code = rw.lines("head", "src/user.lua")[3]
    local fence = require("lookout.core.text").fence_for(code)
    truthy(has(text, table.concat({ "src/user.lua:3", fence, code, fence, "a local note" }, "\n")), "the fenced code line under its place: " .. text)
    eq({}, cw.calls(cw.OPS.reply), "nothing reaches GitHub")
  end)
end)

-- One Comments per Session -------------------------------------------------------------------------------------

describe("comments wiring: per Session", function()
  case("AS-052: a draft written in one tab of #142 shows in a second tab of the same review", function()
    local w = start()
    open_review()
    local win = open_file(AUTH)
    rw.focus(win, 44)
    press("c")
    composer()
    write_draft("shared draft")
    wait_for("the draft stored", function()
      return cw.draft(w, "shared draft")
    end)
    vim.api.nvim_cmd({ cmd = "tabfirst" }, {})
    open_review()
    wait_for("Pending  1 draft in the second tab", function()
      return rw.find(rw.panel_lines(), "^Pending  1 draft$")
    end)
  end)
end)
