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
-- Triggers are Neovim's own dispatchers (nvim_cmd, nvim_feedkeys "mx"), through support.driver; the loop
-- runs through vim.wait. vim.notify and vim.lsp.buf.hover are support.world's stand-ins. Each case ends
-- by closing every review tab it left open while lookout is still loaded (wiring.support.cases).

local world = require("support.world")
local driver = require("support.driver")
local patch = require("support.patch")
local rd = require("acceptance.support.review_driver")
local content = require("acceptance.support.review_content")
local screen = require("acceptance.support.review_screen")
local cw = require("acceptance.support.comments_world")
local case = require("wiring.support.cases").case

local WAIT = world.WAIT_MS
local AUTH = "src/auth.lua"

local review, press, wait_for, settle, messages = driver.review, driver.press, driver.wait_for, driver.settle, driver.messages

local function has(s, needle)
  return s:find(needle, 1, true) ~= nil
end

-- The world ----------------------------------------------------------------------------------------------------

---@return review_world.World
local function start()
  return rd.start({ comments = true })
end

---The review of a fresh empty commit on main: a tab whose pane shows no file, as it has none to show.
---@param w review_world.World
local function open_fileless(w)
  w.repo:git({ "commit", "--allow-empty", "-m", "Nothing changed here" })
  review(w.repo:rev("HEAD"))
  wait_for("the empty commit's panel", function()
    return screen.panel() ~= nil and screen.find(screen.panel_lines(), "^Files  0/0 viewed$") ~= nil
  end, WAIT * 2)
  return vim.api.nvim_get_current_tabpage()
end

---The composer float a key opened: its window, once it holds the cursor.
---@return integer
local function composer()
  return (rd.composer())
end

---Types `text` into the current composer, stores it with :write and closes it.
---@param text string
local function write_draft(text)
  rd.type_text(text)
  rd.save()
end

---Runs `body` with vim.lsp.buf.hover counting its calls (looked up at the press: it is swapped in after
---setup, so a hover captured earlier would miss it); answers how many calls it counted. The stand-in
---support.world installed is not called.
---@param body fun(count: fun(): integer)
---@return integer
local function counting_hover(body)
  local n = 0
  patch.with_patched(patch.field(vim.lsp.buf, "hover", function()
    n = n + 1
  end), function()
    body(function()
      return n
    end)
  end)
  eq(0, #world.hovers(), "the hover in place at setup is not the one called")
  return n
end

-- Where the comment keys act --------------------------------------------------------------------------------------

describe("comments wiring: the comment keys", function()
  case("AS-047: c in the file pane opens the composer on the cursor line; :write stores the draft and the panel counts it", function()
    local w = start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    screen.focus(win, 44)
    press("c")
    eq(AUTH .. ":44 (RIGHT)", cw.title(composer()))
    write_draft("first draft")
    wait_for("the draft stored", function()
      return cw.draft(w, "first draft")
    end)
    wait_for("Pending  1 draft", function()
      return screen.find(screen.panel_lines(), "^Pending  1 draft$")
    end)
  end)

  case("AS-047: c in the panel acts on the pane's file at the pane's cursor line", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    vim.api.nvim_win_set_cursor(win, { 33, 0 })
    screen.focus(assert(screen.panel()), 1)
    press("c")
    eq(AUTH .. ":33 (RIGHT)", cw.title(composer()))
  end)

  case("AS-049: V…c in the file pane opens the composer on the visual range", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    screen.focus(win, 33)
    press("Vjjc")
    eq(AUTH .. ":33-35 (RIGHT)", cw.title(composer()))
    eq("n", vim.api.nvim_get_mode().mode:sub(1, 1), "Visual mode left")
  end)

  case("AS-047: C in the file pane opens the file-level composer", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    screen.focus(win, 10)
    press("C")
    eq(AUTH .. " (file)", cw.title(composer()))
  end)

  case("AS-046: C on the panel entry of a draft that stands on its lines opens nothing and says so (an outdated one: tests/acceptance/comments_spec.lua)", function()
    local w = start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    screen.focus(win, 44)
    press("c")
    composer()
    write_draft("make it file-level")
    wait_for("the draft stored", function()
      return cw.draft(w, "make it file-level")
    end)
    screen.focus_panel("make it file%-level$")
    press("C")
    wait_for("the line saying why", function()
      return has(table.concat(messages(), "\n"), "this draft still stands on its lines")
    end)
    eq(false, screen.in_float(), "no composer")
  end)

  case("AS-047: c, S and C in a tab whose pane shows no file say so: no composer, no draft", function()
    local w = start()
    open_fileless(w)
    local _, pane_buf = screen.pane()
    eq("", pane_buf and screen.buf_path(pane_buf), "the pane shows no file")
    local panel_win, panel_buf = screen.panel()
    for _, key in ipairs({ "c", "S", "C" }) do
      truthy(screen.lookout_map(assert(panel_buf), key), key .. " is lookout's in the panel")
      screen.focus(assert(panel_win), 1)
      press(key)
      settle(150)
      eq(false, screen.in_float(), key .. " opened no composer")
    end
    local why = "lookout: the review shows no file to comment on: open one from the panel first"
    eq({ why, why, why }, messages())
    eq({}, cw.drafts(w), "no draft stored")
  end)

  case("AS-047: S on the base's side of the split says a suggestion changes the head and opens no composer", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    screen.focus(win, 32)
    press("t")
    local split = wait_for("the side-by-side diff", screen.split)
    screen.focus(split.base, 3)
    press("S")
    wait_for("a message", function()
      return #messages() > 0
    end)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(has(messages()[1], "suggestion"), messages()[1])
    eq(false, screen.in_float(), "no composer")
  end)
end)

-- Threads ---------------------------------------------------------------------------------------------------------

describe("comments wiring: thread keys", function()
  case("AS-047: ]t and [t move the pane's cursor between the thread signs", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    wait_for("the thread signs", function()
      local _, buf = screen.pane()
      return buf and #cw.signs(buf) >= 2
    end)
    screen.focus(win, 1)
    press("]t")
    eq(40, vim.api.nvim_win_get_cursor(win)[1])
    press("]t")
    eq(52, vim.api.nvim_win_get_cursor(win)[1])
    press("[t")
    eq(40, vim.api.nvim_win_get_cursor(win)[1])
  end)

  case("AS-047: K on a line without a thread calls the LSP hover looked up at the press", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    cw.wait_signs(win, { 40, 52 }) -- the threads placed: line 3 has none because none is there
    local hovered = counting_hover(function(count)
      screen.focus(win, 3)
      press("K")
      wait_for("the hover", function()
        return count() >= 1
      end)
      settle(150)
    end)
    eq(1, hovered, "one hover per press")
    eq(false, screen.in_float(), "no thread peek")
  end)

  case("AS-047: K in a tab whose pane shows no file falls back to the LSP hover", function()
    open_fileless(start())
    local _, panel_buf = screen.panel()
    truthy(screen.lookout_map(assert(panel_buf), "K"), "K is lookout's in the panel")
    local hovered = counting_hover(function(count)
      screen.focus(assert(screen.panel()), 1)
      press("K")
      wait_for("the hover", function()
        return count() >= 1
      end)
      settle(150)
    end)
    eq(1, hovered, "one hover per press")
    eq(false, screen.in_float(), "no thread peek")
    eq({}, messages())
  end)

  case("AS-047: K on a thread's line peeks it", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    wait_for("the thread signs", function()
      local _, buf = screen.pane()
      return buf and #cw.signs(buf) >= 2
    end)
    screen.focus(win, 40)
    press("K")
    wait_for("the thread peek", function()
      return screen.float_with("should this be httpOnly?")
    end)
  end)
end)

-- Submission and notes ------------------------------------------------------------------------------------------

describe("comments wiring: s and y", function()
  case("AS-047: s in the panel opens the submit view listing the tab's draft", function()
    start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    screen.focus(win, 44)
    press("c")
    composer()
    write_draft("to submit")
    wait_for("Pending  1 draft", function()
      return screen.find(screen.panel_lines(), "^Pending  1 draft$")
    end)
    screen.focus(assert(screen.panel()), 1)
    press("s")
    wait_for("the submit view", function()
      return screen.float_with("Event: [Comment]") and screen.float_with("to submit")
    end)
  end)

  case("AS-058: y in a commit review's panel copies its local note as markdown with path:line and the quoted code", function()
    local w = start()
    local sha = w.repo:rev("main")
    review(sha)
    wait_for("the commit review's panel", function()
      return screen.panel() ~= nil and screen.section(screen.panel_lines(), "Files") ~= nil
    end, WAIT * 2)
    local win = rd.open_file("src/user.lua")
    screen.focus(win, 3)
    press("c")
    composer()
    write_draft("a local note")
    local text = wait_for("the copied notes", function()
      vim.fn.setreg('"', "")
      screen.focus(assert(screen.panel()), 1)
      press("y")
      settle(100)
      local reg = vim.fn.getreg('"')
      return has(reg, "a local note") and reg
    end)
    local code = content.lines("head", "src/user.lua")[3]
    local fence = require("lookout.core.text").fence_for(code)
    truthy(has(text, table.concat({ "src/user.lua:3", fence, code, fence, "a local note" }, "\n")), "the fenced code line under its place: " .. text)
    eq({}, cw.calls(cw.OPS.reply), "nothing reaches GitHub")
  end)
end)

-- One Comments per Session -------------------------------------------------------------------------------------

describe("comments wiring: per Session", function()
  case("AS-052: a draft written in one tab of #142 shows in a second tab of the same review", function()
    local w = start()
    rd.open_review("142")
    local win = rd.open_file(AUTH)
    screen.focus(win, 44)
    press("c")
    composer()
    write_draft("shared draft")
    wait_for("the draft stored", function()
      return cw.draft(w, "shared draft")
    end)
    vim.api.nvim_cmd({ cmd = "tabfirst" }, {})
    rd.open_review("142")
    wait_for("Pending  1 draft in the second tab", function()
      return screen.find(screen.panel_lines(), "^Pending  1 draft$")
    end)
  end)
end)
