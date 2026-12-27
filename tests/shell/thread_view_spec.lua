-- shell/thread_view: the thread view and the thread peek (AS-039 to AS-041) over real windows. The view
-- shows a thread's conversation (ThreadViewModel.markdown) in a read-only markdown buffer and a reply area
-- (an acwrite buffer) holding the cursor, both through safe_buf; its keys are keys.views.thread: send
-- (<C-s>), toggle_resolved (<C-r>), close (q). `peek` shows threads in a float under a line, or falls back
-- to the LSP hover (vim.lsp.buf.hover, looked up at call time) when there are none. The peek's close on a
-- cursor move and on insert mode is driven in a child Neovim (`with_child_peek`), whose main loop takes
-- real input as a user's keys arrive; its close on a hidden buffer is a real buffer switch here. world's
-- after-each cleanup unloads lookout and closes every window, so each testcase requires the module afresh.

local world = require("support.world")

local view = require("support.view")
local display = require("support.display")
local driver = require("support.driver")
local close_floats, case, config = view.close_floats, view.case, view.config
local title_of, press = display.win_title, driver.press

---The floats of tab `tab` (default the current one): { win, buf, lines }.
---@param tab integer?
---@return support.view.Float[]
local function floats(tab)
  return view.floats({ tab = tab })
end

---A stand-in for threads.markdown: the authors and bodies, one line each.
---@param t lookout.Thread
---@return string[]
local function markdown(t)
  return vim.tbl_map(function(c)
    return "**" .. c.author.login .. "**: " .. c.body
  end, t.comments)
end

---A NotifyFn that records every message in `log`, in order, as { msg, level }.
---@return lookout.NotifyFn notify
---@return table[] log
local function notifier()
  local log = {}
  return function(msg, level)
    log[#log + 1] = { msg, level }
  end, log
end

---@param opts table?
---@param notify lookout.NotifyFn?   default: records into a log nobody reads
---@return lookout.ThreadView
local function thread_view(opts, notify)
  return require("lookout.shell.thread_view").new({ config = config(opts), markdown = markdown, notify = notify or notifier() })
end

---An open thread on src/auth.lua:40; `over` replaces fields.
---@param over table?
---@return lookout.Thread
local function thread(over)
  local t = {
    id = "PRRT_open",
    path = "src/auth.lua",
    anchor = { kind = "lines", side = "RIGHT", range = { first = 40, last = 40 } },
    resolved = false,
    comments = {
      { id = "c1", database_id = 1, author = { kind = "user", login = "alice" }, body = "should this be httpOnly?", created_at = 1, url = "u1" },
      { id = "c2", database_id = 2, author = { kind = "user", login = "bob" }, body = "yes, and SameSite", created_at = 2, url = "u2" },
    },
  }
  for k, v in pairs(over or {}) do
    t[k] = v
  end
  return t
end

---@param t lookout.Thread?
---@param reply lookout.ReplyArea?
---@return lookout.ThreadViewModel
local function model(t, reply)
  t = t or thread()
  return { thread = t, markdown = markdown(t), reply = reply or { kind = "leave" } }
end

---Events that record every call in `log`, in order, tagged with `tag`.
---@param tag string?
---@return lookout.ThreadViewEvents events
---@return table[] log
local function recorder(tag)
  local log = {}
  return {
    send = function(text)
      log[#log + 1] = { "send", text, tag }
      return true
    end,
    toggle_resolved = function()
      log[#log + 1] = { "toggle", tag }
    end,
    discard = function()
      log[#log + 1] = { "discard", tag }
    end,
  }, log
end

---The thread view's conversation float of the current tab (a lookout markdown buffer that is no
---acwrite), or nil.
---@param tab integer?
---@return { win: integer, buf: integer }?
local function conversation(tab)
  for _, f in ipairs(floats(tab)) do
    if vim.b[f.buf].lookout_safe and vim.bo[f.buf].filetype == "markdown" and vim.bo[f.buf].buftype ~= "acwrite" then
      return f
    end
  end
  return nil
end

---@param buf integer
---@return string[]
local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---The buffer-local lookout map for `lhs` in `mode`, or nil.
local lookout_map = require("support.keymap").lookout_map

---Runs `body` against a child Neovim (embedded, over RPC) with this checkout's lookout on its path, whose
---source window holds lines a..d and shows a peek of thread() at line 1. Input sent to the child goes
---through Neovim's own main loop, so a cursor move or insert mode there fires what a user's would: a
---script in this Neovim cannot make CursorMoved happen. The child is stopped however `body` ends.
---@param body fun(input: fun(keys: string), floats: fun(): integer, eval: fun(code: string): any)
local function with_child_peek(body)
  local chan = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "--clean", "-n" }, { rpc = true })
  truthy(chan > 0, "the child Neovim started")
  local function eval(code)
    return vim.rpcrequest(chan, "nvim_exec_lua", code, {})
  end
  local ok, e = xpcall(function()
    vim.rpcrequest(chan, "nvim_exec_lua", [[
      local root = ...
      vim.opt.rtp:prepend(root)
      package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b", "c", "d" })
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
    ]], { world.ROOT })
    -- between requests the child's main loop takes note of where the cursor is (and fires its own
    -- CursorMoved for the setup), so the peek below opens on a cursor that has not moved since
    eval("return true")
    vim.rpcrequest(chan, "nvim_exec_lua", [[
      local t = ...
      local view = require("lookout.shell.thread_view").new({
        config = require("lookout.core.config").parse(nil).value,
        markdown = function(th)
          return vim.tbl_map(function(c)
            return c.author.login .. ": " .. c.body
          end, th.comments)
        end,
        notify = function() end,
      })
      view.peek({ t }, { win = vim.api.nvim_get_current_win(), line = 1 })
    ]], { thread() })
    body(function(keys)
      vim.rpcrequest(chan, "nvim_input", keys)
    end, function()
      return eval([[return #vim.tbl_filter(function(w)
        return vim.api.nvim_win_get_config(w).relative ~= ""
      end, vim.api.nvim_list_wins())]])
    end, eval)
  end, debug.traceback)
  vim.fn.jobstop(chan)
  if not ok then
    error(e, 0)
  end
end

---Runs the event loop until no float is left in the current tab: a float closed another way closes
---its sibling on the next tick.
---@param what string
local function await_closed(what)
  await(function()
    return #floats() == 0
  end, nil, what)
end

---Opens the view on `m` in the current tab; answers the reply area's buffer and window.
---@param view lookout.ThreadView
---@param m lookout.ThreadViewModel
---@param on lookout.ThreadViewEvents
---@return integer reply_buf
---@return integer reply_win
local function show(view, m, on)
  view.show(vim.api.nvim_get_current_tabpage(), m, on)
  return vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
end

describe("thread_view.show", function()
  case("opens the conversation as read-only markdown and an empty reply area holding the cursor", function()
    local view = thread_view()
    local reply, rwin = show(view, model(), recorder())
    local conv = assert(conversation(), "a conversation float")
    eq({ "**alice**: should this be httpOnly?", "**bob**: yes, and SameSite" }, lines(conv.buf))
    eq(false, vim.bo[conv.buf].modifiable, "the conversation is read-only")
    eq("nofile", vim.bo[conv.buf].buftype)
    eq(true, vim.b[conv.buf].lookout_safe)
    eq(false, vim.bo[conv.buf].modeline)
    truthy(reply ~= conv.buf, "the reply area is its own buffer")
    eq("acwrite", vim.bo[reply].buftype, "the cursor is in the reply area")
    eq(true, vim.b[reply].lookout_safe)
    eq(false, vim.bo[reply].modeline)
    eq({ "" }, lines(reply), "the reply area starts empty")
    eq("src/auth.lua:40 ● open", title_of(conv.win))
    truthy(vim.fn.win_screenpos(rwin)[1] > vim.fn.win_screenpos(conv.win)[1], "the reply area is below the conversation")
  end)

  case("titles a range, a file-level, an outdated and a resolved thread by their place and state", function()
    local cases = {
      { thread({ anchor = { kind = "lines", side = "LEFT", range = { first = 3, last = 7 } } }), "src/auth.lua:3-7 ● open" },
      { thread({ anchor = { kind = "file" } }), "src/auth.lua (file) ● open" },
      { thread({ anchor = { kind = "outdated", original = { first = 12, last = 12 } } }), "src/auth.lua:12 (outdated) ● open" },
      { thread({ resolved = true }), "src/auth.lua:40 ✓ resolved" },
    }
    for _, c in ipairs(cases) do
      local view = thread_view()
      show(view, model(c[1]), recorder())
      eq(c[2], title_of(assert(conversation()).win))
      close_floats()
    end
  end)

  case("restores a kept refused reply's text into the reply area when it opens", function()
    local reply = show(thread_view(), model(nil, { kind = "restore", text = "please\nreconsider" }), recorder())
    eq({ "please", "reconsider" }, lines(reply))
  end)

  case("strips control characters from the conversation and the title", function()
    local t = thread({ path = "src/a\27[2J.lua" })
    t.comments[1].body = "evil \27]8;;x\27\\link\r\0"
    show(thread_view(), model(t), recorder())
    local conv = assert(conversation())
    eq("**alice**: evil ]8;;x\\link", lines(conv.buf)[1])
    eq("src/a[2J.lua:40 ● open", title_of(conv.win))
  end)
end)

describe("thread view keys", function()
  case("<C-s> sends the reply area's text as typed, in normal and insert mode", function()
    local on, log = recorder()
    local reply = show(thread_view(), model(), on)
    truthy(lookout_map(reply, "n", "<C-s>"), "<C-s> mapped in normal mode")
    truthy(lookout_map(reply, "i", "<C-s>"), "<C-s> mapped in insert mode")
    press("ccthanks, done<CR>  indented<Esc>")
    press("<C-s>")
    eq({ { "send", "thanks, done\n  indented" } }, log)
    press("A!<C-s><Esc>")
    eq({ "send", "thanks, done\n  indented!" }, log[2])
  end)

  case(":w in the reply area sends its text like <C-s>", function()
    local on, log = recorder()
    local reply = show(thread_view(), model(), on)
    press("ccvia write<Esc>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    eq({ { "send", "via write" } }, log)
    eq(false, vim.bo[reply].modified)
  end)

  case("sends nothing while the reply area holds only blanks", function()
    local on, log = recorder()
    show(thread_view(), model(), on)
    press("cc   <CR><Esc>")
    press("<C-s>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    eq({}, log)
  end)

  case("a blank reply by <C-s> or :w says the reply is empty and leaves the reply area modified", function()
    local on, log = recorder()
    local notify, notices = notifier()
    local reply = show(thread_view(nil, notify), model(), on)
    press("cc   <CR><Esc>")
    eq(true, vim.bo[reply].modified, "typed blanks")
    press("<C-s>")
    eq(true, vim.bo[reply].modified, "<C-s> leaves it modified")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    eq(true, vim.bo[reply].modified, ":w leaves it modified")
    eq({}, log, "nothing sent")
    local empty = { "reply is empty", vim.log.levels.WARN }
    eq({ empty, empty }, notices, "one message per attempt")
    press("ggdGireal text<Esc>")
    press("<C-s>")
    eq({ { "send", "real text" } }, log)
    eq(false, vim.bo[reply].modified, "a sent reply is unmodified")
    eq(2, #notices, "a sent reply says nothing")
  end)

  case("<C-r> toggles resolved from the reply area and from the conversation", function()
    local on, log = recorder()
    local reply = show(thread_view(), model(), on)
    truthy(lookout_map(reply, "n", "<C-r>"), "<C-r> in the reply area")
    press("<C-r>")
    local conv = assert(conversation())
    truthy(lookout_map(conv.buf, "n", "<C-r>"), "<C-r> in the conversation")
    vim.api.nvim_set_current_win(conv.win)
    press("<C-r>")
    eq({ { "toggle" }, { "toggle" } }, log)
  end)

  case("q closes the conversation and the reply area, reporting nothing", function()
    local from = vim.api.nvim_get_current_win()
    local on, log = recorder()
    local reply = show(thread_view(), model(), on)
    press("ccdraft text<Esc>")
    press("q")
    eq({}, floats(), "both floats closed")
    eq(from, vim.api.nvim_get_current_win())
    await(function()
      return not vim.api.nvim_buf_is_valid(reply)
    end, nil, "the reply area wiped")
    eq({}, log)
  end)

  case("q in the conversation closes the view too", function()
    show(thread_view(), model(), recorder())
    vim.api.nvim_set_current_win(assert(conversation()).win)
    press("q")
    eq({}, floats())
  end)

  case(":q! in the reply area discards a kept refused reply and closes the view", function()
    local on, log = recorder()
    show(thread_view(), model(nil, { kind = "restore", text = "refused text" }), on)
    vim.api.nvim_cmd({ cmd = "quit", bang = true }, {})
    eq({ { "discard" } }, log)
    await_closed("the conversation closed with the reply area")
  end)

  case("closing either window another way closes the whole view and reports nothing", function()
    local on, log = recorder()
    local view = thread_view()
    show(view, model(), on)
    vim.api.nvim_cmd({ cmd = "close" }, {})
    await_closed("the conversation closed with the reply area")
    show(view, model(), on)
    eq(2, #floats(), "a closed view opens again")
    vim.api.nvim_win_close(assert(conversation()).win, true)
    await_closed("the reply area closed with the conversation")
    eq({}, log)
  end)

  case("binds keys.views.thread as remapped, and leaves a false key unmapped", function()
    local on, log = recorder()
    local reply = show(thread_view({ keys = { views = { thread = { send = "<leader>ts", toggle_resolved = false, close = "Q" } } } }), model(), on)
    eq(nil, lookout_map(reply, "n", "<C-s>"))
    eq(nil, lookout_map(reply, "n", "<C-r>"))
    eq(nil, lookout_map(reply, "n", "q"))
    press("cchello<Esc>")
    press("<leader>ts")
    eq({ { "send", "hello" } }, log)
    press("Q")
    eq({}, floats())
  end)

  case("names its keys in the reply area's title, as configured", function()
    local _, rwin = show(thread_view(), model(), recorder())
    eq("reply  <C-s> send · <C-r> resolve · q close", title_of(rwin))
    close_floats()
    _, rwin = show(thread_view({ keys = { views = { thread = { toggle_resolved = false } } } }), model(thread({ resolved = true })), recorder())
    eq("reply  <C-s> send · q close", title_of(rwin))
    close_floats()
    _, rwin = show(thread_view(), model(thread({ resolved = true })), recorder())
    eq("reply  <C-s> send · <C-r> unresolve · q close", title_of(rwin))
  end)
end)

describe("thread_view.update", function()
  case("redraws the open view of its thread, its events kept", function()
    local view = thread_view()
    local on, log = recorder()
    local reply = show(view, model(), on)
    press("ccsent<Esc>")
    view.update(vim.api.nvim_get_current_tabpage(), model(thread({ resolved = true }), { kind = "posted", text = "sent" }))
    eq({ "src/auth.lua:40 ✓ resolved", { "" }, 2 }, { title_of(assert(conversation()).win), lines(reply), #floats() })
    press("<C-r>")
    eq({ { "toggle" } }, log)
  end)

  case("opens nothing: no view open, one just closed, or a closed tab", function()
    local view = thread_view()
    local tab = vim.api.nvim_get_current_tabpage()
    view.update(tab, model())
    eq({}, floats())
    show(view, model(), recorder())
    vim.api.nvim_win_close(assert(conversation()).win, true)
    view.update(tab, model())
    await_closed("the closed view stays closed")
    vim.cmd("tabnew")
    local gone = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabclose")
    view.update(gone, model())
    eq({}, floats())
  end)

  case("leaves the view of another thread, and what is typed in it, alone", function()
    local view = thread_view()
    show(view, model(), recorder())
    local reply = show(view, model(thread({ id = "PRRT_other", path = "src/db.lua" })), recorder())
    press("cctyped<Esc>")
    view.update(vim.api.nvim_get_current_tabpage(), model(nil, { kind = "restore", text = "refused" }))
    eq({ "src/db.lua:40 ● open", { "typed" } }, { title_of(assert(conversation()).win), lines(reply) })
  end)
end)

describe("thread_view.show on an open view", function()
  case("updates the same thread in place: conversation, title, and the reply area as the model says", function()
    local view = thread_view()
    local first_on, first_log = recorder("first")
    local reply, rwin = show(view, model(), first_on)
    press("cctyped<Esc>")

    local t = thread({ resolved = true })
    t.comments[3] = { id = "c3", database_id = 3, author = { kind = "user", login = "carol" }, body = "done", created_at = 3, url = "u3" }
    local second_on, second_log = recorder("second")
    view.show(vim.api.nvim_get_current_tabpage(), model(t, { kind = "leave" }), second_on)
    local conv = assert(conversation())
    eq(3, #lines(conv.buf), "the new comment shows")
    eq("src/auth.lua:40 ✓ resolved", title_of(conv.win))
    eq({ "typed" }, lines(reply), "leave keeps what was typed")
    eq(rwin, vim.api.nvim_get_current_win(), "the same reply area")
    eq(2, #floats(), "no second view")

    press("<C-r>")
    eq({}, first_log, "the old handlers are dropped")
    eq({ { "toggle", "second" } }, second_log)

    view.show(vim.api.nvim_get_current_tabpage(), model(t, { kind = "posted", text = "typed" }), second_on)
    eq({ "" }, lines(reply), "posted clears it")
    eq(false, vim.bo[reply].modified)
    view.show(vim.api.nvim_get_current_tabpage(), model(t, { kind = "restore", text = "kept" }), second_on)
    eq({ "kept" }, lines(reply), "restore sets the kept text")
  end)

  case("neither posted nor restore touches other text typed in the reply area", function()
    local view = thread_view()
    local reply = show(view, model(), recorder())
    press("ccsent, and more<Esc>")
    for _, area in ipairs({ { kind = "posted", text = "sent" }, { kind = "restore", text = "sent" } }) do
      view.show(vim.api.nvim_get_current_tabpage(), model(nil, area), recorder())
      eq({ { "sent, and more" }, true }, { lines(reply), vim.bo[reply].modified }, area.kind)
    end
  end)

  case("a send that was not taken leaves the reply area modified, its text kept", function()
    local on = recorder()
    on.send = function()
      return false
    end
    local reply = show(thread_view(), model(), on)
    press("ccone more<Esc>")
    press("<C-s>")
    eq({ { "one more" }, true }, { lines(reply), vim.bo[reply].modified })
  end)

  case("replaces the view when another thread is shown: its reply area starts empty", function()
    local view = thread_view()
    show(view, model(), recorder())
    press("cctyped for the first<Esc>")
    local other = thread({ id = "PRRT_other", path = "src/db.lua" })
    local reply = show(view, model(other), recorder())
    eq({ "" }, lines(reply))
    eq(2, #floats(), "one view")
    eq("src/db.lua:40 ● open", title_of(assert(conversation()).win))
  end)

  case("opens the view again when shown in the same tick one of its floats was closed", function()
    local view = thread_view()
    show(view, model(), recorder())
    vim.api.nvim_win_close(assert(conversation()).win, true)
    local reply = show(view, model(nil, { kind = "restore", text = "again" }), recorder())
    eq(2, #floats(), "a whole view")
    eq({ "again" }, lines(reply))
    truthy(conversation(), "with its conversation")
  end)

  case("does nothing when its tab is closed", function()
    local view = thread_view()
    vim.cmd("tabnew")
    local gone = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabclose")
    local wins = vim.api.nvim_list_wins()
    local on, log = recorder()
    view.show(gone, model(), on)
    eq(wins, vim.api.nvim_list_wins(), "no window opened in any tab")
    eq({}, log)
  end)

  case("opens in its tab without taking the cursor when that tab is not current", function()
    local view = thread_view()
    local tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local here = vim.api.nvim_get_current_win()
    view.show(tab, model(), recorder())
    eq(here, vim.api.nvim_get_current_win(), "the cursor stays")
    eq({}, floats(), "nothing in the current tab")
    truthy(conversation(tab), "the conversation opened in its tab")
    eq(2, #floats(tab))
  end)
end)

describe("thread_view.peek", function()
  case("shows every thread on the line in a float under it, without taking the cursor", function()
    local src = vim.api.nvim_get_current_win()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b", "c", "d" })
    vim.api.nvim_win_set_cursor(src, { 2, 0 })
    local other = thread({ id = "PRRT_2", comments = { { id = "c9", database_id = 9, author = { kind = "user", login = "dave" }, body = "another", created_at = 9, url = "u9" } } })
    thread_view().peek({ thread(), other }, { win = src, line = 2 })
    eq(src, vim.api.nvim_get_current_win(), "the cursor stays")
    local fs = floats()
    eq(1, #fs, "one float")
    local f = fs[1]
    local text = table.concat(lines(f.buf), "\n")
    truthy(text:find("should this be httpOnly?", 1, true) and text:find("SameSite", 1, true) and text:find("another", 1, true), text)
    eq(true, vim.b[f.buf].lookout_safe)
    eq("markdown", vim.bo[f.buf].filetype)
    eq(false, vim.bo[f.buf].modifiable)
    local cfg = vim.api.nvim_win_get_config(f.win)
    eq(src, cfg.win)
    require("support.float_pos").expect_below(f.win, src, 2, "the peek")
    eq(0, #world.hovers(), "no LSP hover")
  end)

  case("closes when the cursor moves, and a second peek replaces the first", function()
    local src = vim.api.nvim_get_current_win()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b", "c", "d" })
    local view = thread_view()
    view.peek({ thread() }, { win = src, line = 1 })
    view.peek({ thread() }, { win = src, line = 1 })
    eq(1, #floats(), "one peek at a time")
  end)

  case("closes when the user moves the cursor in the source window", function()
    with_child_peek(function(input, floats_in_child, eval)
      eq(1, floats_in_child(), "open")
      input("2j")
      await(function()
        return eval("return vim.api.nvim_win_get_cursor(0)[1]") == 3
      end, nil, "the cursor to move")
      await(function()
        return floats_in_child() == 0
      end, nil, "the peek to close on the move")
    end)
  end)

  case("stays open while the cursor has not moved", function()
    with_child_peek(function(input, floats_in_child, eval)
      input("<C-l>") -- a key that moves nothing goes through the same loop
      await(function()
        return eval("return vim.api.nvim_get_mode().blocking") == false
      end, nil, "the child to take the key")
      eq(1, floats_in_child(), "still open")
    end)
  end)

  case("titles one thread by its place and state, several by the first and their count", function()
    local src = vim.api.nvim_get_current_win()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b" })
    local view = thread_view()
    view.peek({ thread() }, { win = src, line = 1 })
    eq("src/auth.lua:40 ● open", title_of(floats()[1].win))
    view.peek({ thread(), thread({ id = "PRRT_2", resolved = true }), thread({ id = "PRRT_3" }) }, { win = src, line = 1 })
    eq("src/auth.lua:40 ● open · 3 threads", title_of(floats()[1].win))
  end)

  case("is at most 20 rows tall, holding every line", function()
    local src = vim.api.nvim_get_current_win()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b" })
    local comments = {}
    for i = 1, 30 do
      comments[i] = { id = "c" .. i, database_id = i, author = { kind = "user", login = "u" .. i }, body = "comment " .. i, created_at = i, url = "u" }
    end
    thread_view().peek({ thread({ comments = comments }) }, { win = src, line = 1 })
    local f = floats()[1]
    eq(30, #lines(f.buf), "every line")
    eq(20, vim.api.nvim_win_get_config(f.win).height, "capped at 20 rows")
    close_floats()
    thread_view().peek({ thread() }, { win = src, line = 1 })
    eq(2, vim.api.nvim_win_get_config(floats()[1].win).height, "as tall as a short thread")
  end)

  case("closes when the user starts insert mode in the source buffer", function()
    with_child_peek(function(input, floats_in_child, eval)
      eq(1, floats_in_child(), "open")
      input("i")
      await(function()
        return eval("return vim.api.nvim_get_mode().mode") == "i"
      end, nil, "insert mode")
      await(function()
        return floats_in_child() == 0
      end, nil, "the peek to close on insert mode")
    end)
  end)

  case("closes when the user leaves the window it is about, or the peek itself; going into the peek keeps it", function()
    vim.cmd("vsplit")
    local other = vim.api.nvim_get_current_win()
    vim.cmd("wincmd p")
    local src = vim.api.nvim_get_current_win()
    vim.cmd("enew")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b" })
    local function closed()
      await(function()
        return #floats() == 0
      end, nil, "the peek to close")
    end
    local view = thread_view()
    view.peek({ thread() }, { win = src, line = 1 })
    vim.api.nvim_set_current_win(other)
    closed()

    vim.api.nvim_set_current_win(src)
    view.peek({ thread() }, { win = src, line = 1 })
    vim.api.nvim_set_current_win(floats()[1].win)
    vim.wait(50)
    eq(1, #floats(), "read from inside")
    vim.api.nvim_set_current_win(src)
    closed()
  end)

  case("closes when the source buffer is hidden: the window shows another buffer", function()
    local src = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b" })
    thread_view().peek({ thread() }, { win = src, line = 1 })
    eq(1, #floats(), "open")
    vim.bo[buf].bufhidden = "hide"
    vim.cmd("enew") -- the source window moves on; the source buffer stays loaded but hidden
    eq(true, vim.api.nvim_buf_is_loaded(buf), "hidden, not unloaded")
    eq({}, vim.fn.win_findbuf(buf), "shown in no window")
    eq({}, floats(), "closed when its buffer was hidden")
  end)

  case("measures the lines it shows: a comment holding NUL and other controls still opens, sized by its clean text", function()
    local src = vim.api.nvim_get_current_win()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b" })
    local body = "nul\0here " .. ("x"):rep(30) .. "\27[31m"
    thread_view().peek({ thread({ comments = { { id = "c1", database_id = 1, author = { kind = "user", login = "eve" }, body = body, created_at = 1, url = "u1" } } }) }, { win = src, line = 1 })
    local fs = floats()
    eq(1, #fs, "the peek opened")
    local shown = lines(fs[1].buf)
    eq({ "**eve**: nulhere " .. ("x"):rep(30) .. "[31m" }, shown, "the clean text")
    eq(vim.fn.strdisplaywidth(shown[1]), vim.api.nvim_win_get_config(fs[1].win).width, "as wide as the clean line")
    eq(0, #world.hovers(), "no LSP hover")
  end)

  case("falls back to the LSP hover, looked up at call time, on a line without threads", function()
    local src = vim.api.nvim_get_current_win()
    thread_view().peek({}, { win = src, line = 1 })
    eq(1, #world.hovers(), "the hover stand-in was called")
    eq({}, floats(), "no float of lookout's")
  end)

  case("hover calls vim.lsp.buf.hover as it is when called", function()
    local tv = require("lookout.shell.thread_view")
    local calls = 0
    local saved = vim.lsp.buf.hover
    vim.lsp.buf.hover = function()
      calls = calls + 1
    end
    tv.hover()
    vim.lsp.buf.hover = saved
    eq(1, calls)
  end)
end)
