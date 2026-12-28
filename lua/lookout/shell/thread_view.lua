-- The thread view and the thread peek (AS-039 to AS-041; types/comments.lua "The thread view and peek").
-- Every buffer comes from safe_buf (AD-8); the words of the floats are core/threads'.
--
-- The view is a float pair in its tab (shell/float_pair): the conversation (ThreadViewModel.markdown, a read-only
-- markdown buffer titled by the thread's place and state) and below it a reply area, which holds the cursor. Its keys
-- are config.view_keys(cfg, "thread"), named in the reply area's title; a key set to false is not mapped:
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

local config = require("lookout.core.config")
local float_pair = require("lookout.shell.float_pair")
local safe_buf = require("lookout.shell.safe_buf")
local threads_core = require("lookout.core.threads")

local M = {}

local GROUP = "lookout_thread_view"
local REPLY_ROWS = 5
local PEEK_ROWS_MAX = 20

---The LSP hover, looked up at call time: K's fallback, and the production CommentsPorts.hover.
function M.hover()
  vim.lsp.buf.hover()
end

---@param win integer?
local function close(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
end

---The reply area's text, as it would be sent.
---@param lines string[]
---@return string
local function reply_text(lines)
  return table.concat(lines, "\n")
end

---Does to the reply area `buf` what `area` says (threads.reply_area).
---@param buf integer
---@param area lookout.ReplyArea
local function apply_reply(buf, area)
  local now = threads_core.reply_area(reply_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)), area)
  if now then
    safe_buf.set_lines(buf, 0, -1, vim.split(now, "\n", { plain = true }))
    vim.bo[buf].modified = false
  end
end

---What the tab's float pair holds: the conversation above, the reply area below.
---@class lookout.thread_view.Held
---@field thread_id string
---@field on lookout.ThreadViewEvents   the latest show's events: every key reads them when pressed

---@class lookout.thread_view.Deps
---@field config lookout.Config
---@field markdown fun(t: lookout.Thread): string[]   threads.markdown, for peek
---@field notify lookout.NotifyFn                     says a blank reply was not sent

---@param deps lookout.thread_view.Deps
---@return lookout.ThreadView
function M.new(deps)
  local keys = config.view_keys(deps.config, "thread")
  local views = float_pair.new({ group = GROUP, lower_rows = REPLY_ROWS })
  local peek_win ---@type integer?

  ---Opens the two floats in `tab`. The reply area's handlers and the keys read the pair's `on` when they run, so a
  ---later show's events replace these.
  ---@param tab integer
  ---@param held lookout.thread_view.Held
  ---@param layout lookout.FloatPairLayout
  ---@return lookout.FloatPair
  local function open(tab, held, layout)
    local function quit()
      views.close(tab)
    end
    local view = views.open(tab, {
      layout = layout,
      filetype = "markdown",
      held = held,
      gone = quit,
      area = {
        name = "reply",
        lines = { "" },
        write = function(lines)
          local typed = reply_text(lines)
          if not typed:find("%S") then
            deps.notify("reply is empty", vim.log.levels.WARN)
            return false
          end
          return held.on.send(typed)
        end,
        discard = function()
          held.on.discard()
        end,
      },
    })
    if keys.send then
      vim.keymap.set({ "n", "i" }, keys.send, view.lower.write, { buffer = view.lower.bufnr, nowait = true, desc = "lookout: send the reply" })
    end
    float_pair.map(view, keys.toggle_resolved, function()
      held.on.toggle_resolved()
    end, "resolve or unresolve the thread")
    float_pair.map(view, keys.close, quit, "close the thread")
    return view
  end

  ---The tab's view while it shows the thread `id`, both its floats open.
  ---@param tab integer
  ---@param id string
  ---@return lookout.FloatPair?
  local function showing(tab, id)
    local view = views.of(tab)
    return view and view.held.thread_id == id and float_pair.whole(view) and view or nil
  end

  ---Draws `model` in `view`, which shows its thread.
  ---@param view lookout.FloatPair
  ---@param model lookout.ThreadViewModel
  ---@param layout lookout.FloatPairLayout
  local function draw(view, model, layout)
    float_pair.place(view, layout)
    safe_buf.set_lines(view.upper.bufnr, 0, -1, model.markdown)
    apply_reply(view.lower.bufnr, model.reply)
  end

  ---@param model lookout.ThreadViewModel
  ---@return lookout.FloatPairLayout
  local function layout_of(model)
    return views.layout(#model.markdown, threads_core.heading(model.thread), threads_core.reply_title(keys, model.thread.resolved))
  end

  ---@param tab integer
  ---@param model lookout.ThreadViewModel
  ---@param on lookout.ThreadViewEvents
  local function show(tab, model, on)
    if not vim.api.nvim_tabpage_is_valid(tab) then
      return
    end
    local layout, view = layout_of(model), showing(tab, model.thread.id)
    if view then
      view.held.on = on
    else
      views.close(tab)
      view = open(tab, { thread_id = model.thread.id, on = on }, layout)
    end
    draw(view, model, layout)
  end

  ---@param tab integer
  ---@param model lookout.ThreadViewModel
  local function update(tab, model)
    local view = showing(tab, model.thread.id)
    if view then
      draw(view, model, layout_of(model))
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
    local title, lines = threads_core.peek(threads, deps.markdown)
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
        width = math.max(20, math.min(safe_buf.widest(lines), vim.api.nvim_win_get_width(at.win) - 2, 100)),
        height = math.min(#lines, PEEK_ROWS_MAX),
        border = "rounded",
        style = "minimal",
        title = title,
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
