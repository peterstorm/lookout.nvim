-- The thread view and the thread peek (AS-039 to AS-041; types/comments.lua "The thread view and peek").
-- Every buffer comes from safe_buf (AD-8).
--
-- The view is two floats in its tab: the conversation (ThreadViewModel.markdown, a read-only markdown
-- buffer titled by the thread's place and state) and below it a reply area, composer.text_area's
-- acwrite buffer, which holds the cursor. Its keys are config.view_keys(cfg, "thread"), named in the
-- reply area's title; a key set to false is not mapped:
--   send (<C-s>), :w           send(text): the reply area's lines joined by "\n", as typed. While it holds
--                              only blanks nothing is sent: "reply is empty" is notified. The reply area
--                              stays modified then, and when send answers that it did not take the text
--   toggle_resolved (<C-r>)    toggle_resolved(), from either float
--   close (q)                  closes the view, from either float
--   :q! in the reply area      discard(), and the view closes
-- Closing either float any other way closes the view and reports nothing. One view per tab: showing the
-- thread it holds redraws it in place, another thread replaces it. update, for an answer that arrives late,
-- redraws the view only while it still shows that thread, and opens and replaces nothing.
--
-- The reply area is the user's: no redraw overwrites text typed there. A posted reply is cleared from it only
-- while it still holds that reply, and an unsent one is put in it only while it is blank.
--
-- peek (K) shows the threads on a line in a float under it, at most PEEK_ROWS_MAX rows tall, without
-- taking the cursor. It is titled by the first thread's place and state, followed by " · N threads" when
-- there are several. It closes when the cursor moves or Insert mode starts in the source buffer, or that
-- buffer is hidden; a second peek replaces it. With no thread on the line, K is the LSP hover.

local composer = require("lookout.shell.composer")
local config = require("lookout.core.config")
local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")

local M = {}

local GROUP = "lookout_thread_view"
local REPLY_ROWS = 5
local PEEK_ROWS_MAX = 20

-- Pure: what the floats say ---------------------------------------------------------------------------

---@param range lookout.LineRange
---@return string
local function lines_of(range)
  if range.first == range.last then
    return tostring(range.first)
  end
  return ("%d-%d"):format(range.first, range.last)
end

---Where the thread sits and its state, e.g. "src/auth.lua:40 ● open", "src/auth.lua (file) ✓ resolved".
---@param t lookout.Thread
---@return string
local function heading(t)
  local a = t.anchor
  local place = t.path
  if a.kind == "lines" then
    place = place .. ":" .. lines_of(a.range)
  elseif a.kind == "outdated" then
    place = ("%s:%d (outdated)"):format(place, a.original.first)
  else
    place = place .. " (file)"
  end
  return text.single_line(text.sanitize(place .. (t.resolved and " ✓ resolved" or " ● open")))
end

---The reply area's title: its keys as configured, e.g. "reply  <C-s> send · <C-r> resolve · q close".
---@param keys table<string, string>
---@param resolved boolean
---@return string
local function reply_title(keys, resolved)
  local parts = {}
  if keys.send then
    parts[#parts + 1] = keys.send .. " send"
  end
  if keys.toggle_resolved then
    parts[#parts + 1] = keys.toggle_resolved .. (resolved and " unresolve" or " resolve")
  end
  if keys.close then
    parts[#parts + 1] = keys.close .. " close"
  end
  if #parts == 0 then
    return "reply"
  end
  return "reply  " .. table.concat(parts, " · ")
end

---The two floats, centered in the editor: the conversation as tall as it fits, the reply area below.
---@param rows integer        the conversation's lines
---@param title string
---@param reply string        the reply area's title
---@return vim.api.keyset.win_config conversation
---@return vim.api.keyset.win_config reply
local function layout(rows, title, reply)
  local screen = vim.o.lines - vim.o.cmdheight
  local width = math.max(20, math.min(vim.o.columns - 4, 100))
  local height = math.max(1, math.min(rows, screen - REPLY_ROWS - 6))
  local row = math.max(0, math.floor((screen - height - REPLY_ROWS - 4) / 2))
  local col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1)
  local function float(at, h, t)
    return { relative = "editor", row = at, col = col, width = width, height = h, border = "rounded", style = "minimal", title = t, title_pos = "left" }
  end
  return float(row, height, title), float(row + height + 2, REPLY_ROWS, text.sanitize(reply))
end

-- Shell -----------------------------------------------------------------------------------------------

---The LSP hover, looked up at call time: K's fallback, and the production CommentsPorts.hover.
function M.hover()
  vim.lsp.buf.hover()
end

---@param win integer?
---@return boolean
local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---@param win integer?
local function close(win)
  if valid(win) then
    vim.api.nvim_win_close(win --[[@as integer]], true)
  end
end

---Runs `fn` in `tab`: directly when it is the current tab, else from one of its windows, which leaves
---the cursor where it is.
---@param tab integer
---@param fn fun()
local function in_tab(tab, fn)
  if tab == vim.api.nvim_get_current_tabpage() then
    fn()
  else
    vim.api.nvim_win_call(vim.api.nvim_tabpage_get_win(tab), fn)
  end
end

---The reply area's text, as it would be sent.
---@param lines string[]
---@return string
local function reply_text(lines)
  return table.concat(lines, "\n")
end

---@param s string
---@return boolean
local function blank(s)
  return not s:find("%S")
end

---Does to the reply area `buf` what `area` says, leaving any other text the user typed there.
---@param buf integer
---@param area lookout.ReplyArea
local function apply_reply(buf, area)
  local held = reply_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local lines ---@type string[]?
  if area.kind == "posted" and held == area.text then
    lines = { "" }
  elseif area.kind == "restore" and blank(held) then
    lines = vim.split(area.text, "\n", { plain = true })
  end
  if lines then
    safe_buf.set_lines(buf, 0, -1, lines)
    vim.bo[buf].modified = false
  end
end

---@class lookout.thread_view.Open
---@field thread_id string
---@field conversation lookout.SafeBuf
---@field reply lookout.TextArea
---@field on lookout.ThreadViewEvents   the latest show's events: every key reads them when pressed

---@class lookout.thread_view.Deps
---@field config lookout.Config
---@field markdown fun(t: lookout.Thread): string[]   threads.markdown, for peek
---@field notify lookout.NotifyFn                     says a blank reply was not sent

---@param deps lookout.thread_view.Deps
---@return lookout.ThreadView
function M.new(deps)
  local keys = config.view_keys(deps.config, "thread")
  local open = {} ---@type table<integer, lookout.thread_view.Open>  by tab
  local peek_win ---@type integer?

  ---Closes the tab's view; a float closed another way closes the other through its WinClosed.
  ---@param tab integer
  local function close_view(tab)
    local view = open[tab]
    if view == nil then
      return
    end
    open[tab] = nil
    close(view.conversation.win)
    close(view.reply.win)
  end

  ---@param view lookout.thread_view.Open
  ---@param tab integer
  local function bind(view, tab)
    local function map(buf, modes, lhs, fn, desc)
      if lhs then
        vim.keymap.set(modes, lhs, fn, { buffer = buf, nowait = true, desc = "lookout: " .. desc })
      end
    end
    local function toggle()
      view.on.toggle_resolved()
    end
    local function quit()
      close_view(tab)
    end
    map(view.reply.bufnr, { "n", "i" }, keys.send, view.reply.write, "send the reply")
    for _, buf in ipairs({ view.conversation.bufnr, view.reply.bufnr }) do
      map(buf, "n", keys.toggle_resolved, toggle, "resolve or unresolve the thread")
      map(buf, "n", keys.close, quit, "close the thread")
    end
    -- Closing the other float inside WinClosed would abort the close in progress (a :q! would then
    -- neither close nor unload the reply area), so it waits a tick.
    local group = vim.api.nvim_create_augroup(GROUP, { clear = false })
    for _, win in ipairs({ view.conversation.win, view.reply.win }) do
      vim.api.nvim_create_autocmd("WinClosed", {
        group = group,
        pattern = tostring(win),
        once = true,
        callback = function()
          vim.schedule(function()
            if open[tab] == view then
              close_view(tab)
            end
          end)
        end,
      })
    end
  end

  ---Opens the two floats in `tab` and records them as its view. The reply area's handlers read the
  ---view's `on` when they run, so a later show's events replace these.
  ---@param tab integer
  ---@param thread_id string
  ---@param on lookout.ThreadViewEvents
  ---@param conversation_float vim.api.keyset.win_config
  ---@param reply_float vim.api.keyset.win_config
  ---@return lookout.thread_view.Open
  local function create(tab, thread_id, on, conversation_float, reply_float)
    local view ---@type lookout.thread_view.Open
    local conversation, reply ---@type lookout.SafeBuf, lookout.TextArea
    local enter = tab == vim.api.nvim_get_current_tabpage()
    in_tab(tab, function()
      conversation = safe_buf.create({ kind = "scratch", filetype = "markdown", float = conversation_float, enter = false })
      vim.bo[conversation.bufnr].modifiable = false
      reply = composer.text_area({
        name = "reply",
        float = reply_float,
        enter = enter,
        lines = { "" },
        write = function(lines)
          local typed = reply_text(lines)
          if blank(typed) then
            deps.notify("reply is empty", vim.log.levels.WARN)
            return false
          end
          return view.on.send(typed)
        end,
        discard = function()
          view.on.discard()
        end,
      })
    end)
    view = { thread_id = thread_id, conversation = conversation, reply = reply, on = on }
    open[tab] = view
    bind(view, tab)
    return view
  end

  ---The tab's view while it shows the thread `id`, both its floats open; a float closed this tick leaves the
  ---view in `open` until its WinClosed runs.
  ---@param tab integer
  ---@param id string
  ---@return lookout.thread_view.Open?
  local function showing(tab, id)
    local view = open[tab]
    return view and view.thread_id == id and valid(view.conversation.win) and valid(view.reply.win) and view or nil
  end

  ---Draws `model` in `view`, which shows its thread.
  ---@param view lookout.thread_view.Open
  ---@param model lookout.ThreadViewModel
  ---@param conversation vim.api.keyset.win_config
  ---@param reply vim.api.keyset.win_config
  local function draw(view, model, conversation, reply)
    vim.api.nvim_win_set_config(view.conversation.win --[[@as integer]], conversation)
    vim.api.nvim_win_set_config(view.reply.win --[[@as integer]], reply)
    safe_buf.set_lines(view.conversation.bufnr, 0, -1, model.markdown)
    apply_reply(view.reply.bufnr, model.reply)
  end

  ---The floats of `model`.
  ---@param model lookout.ThreadViewModel
  ---@return vim.api.keyset.win_config conversation
  ---@return vim.api.keyset.win_config reply
  local function floats_of(model)
    return layout(#model.markdown, heading(model.thread), reply_title(keys, model.thread.resolved))
  end

  ---@param tab integer
  ---@param model lookout.ThreadViewModel
  ---@param on lookout.ThreadViewEvents
  local function show(tab, model, on)
    if not vim.api.nvim_tabpage_is_valid(tab) then
      return
    end
    local conversation, reply = floats_of(model)
    local view = showing(tab, model.thread.id)
    if view then
      view.on = on
    else
      close_view(tab)
      view = create(tab, model.thread.id, on, conversation, reply)
    end
    draw(view, model, conversation, reply)
  end

  ---@param tab integer
  ---@param model lookout.ThreadViewModel
  local function update(tab, model)
    local view = showing(tab, model.thread.id)
    if view then
      draw(view, model, floats_of(model))
    end
  end

  ---@param threads lookout.Thread[]
  ---@param at lookout.ComposerAnchor
  local function peek(threads, at)
    if #threads == 0 then
      M.hover()
      return
    end
    close(peek_win)
    local lines, longest = {}, 0
    for i, t in ipairs(threads) do
      if i > 1 then
        vim.list_extend(lines, { "", "---", "" })
      end
      vim.list_extend(lines, deps.markdown(t))
    end
    for _, l in ipairs(lines) do
      -- measured as safe_buf shows it: a raw NUL would make strdisplaywidth raise E976
      longest = math.max(longest, vim.fn.strdisplaywidth(text.sanitize(l)))
    end
    local float = safe_buf.create({
      kind = "scratch",
      filetype = "markdown",
      enter = false,
      float = {
        relative = "win",
        win = at.win,
        bufpos = { at.line - 1, 0 },
        row = 1,
        col = 0,
        width = math.max(20, math.min(longest, vim.api.nvim_win_get_width(at.win) - 2, 100)),
        height = math.min(#lines, PEEK_ROWS_MAX),
        border = "rounded",
        style = "minimal",
        title = #threads == 1 and heading(threads[1]) or ("%s · %d threads"):format(heading(threads[1]), #threads),
        title_pos = "left",
      },
    })
    safe_buf.set_lines(float.bufnr, 0, -1, lines)
    vim.bo[float.bufnr].modifiable = false
    local win = float.win --[[@as integer]]
    peek_win = win
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter", "BufHidden" }, {
      group = vim.api.nvim_create_augroup(GROUP, { clear = false }),
      buffer = vim.api.nvim_win_get_buf(at.win),
      once = true,
      callback = function()
        close(win)
      end,
    })
    -- Leaving the window the peek is about, or the peek itself, closes it; going into the peek does not.
    for _, buf in ipairs({ vim.api.nvim_win_get_buf(at.win), float.bufnr }) do
      vim.api.nvim_create_autocmd("WinLeave", {
        group = vim.api.nvim_create_augroup(GROUP, { clear = false }),
        buffer = buf,
        once = true,
        callback = vim.schedule_wrap(function()
          if vim.api.nvim_get_current_win() ~= win then
            close(win)
          end
        end),
      })
    end
  end

  return { show = show, update = update, peek = peek }
end

return M
