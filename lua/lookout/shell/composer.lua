-- The composer float (AS-042, AS-043; types/comments.lua "The composer") and the editable text area it
-- shares with the thread view's reply area. Every buffer comes from safe_buf (AD-8): an acwrite buffer
-- holding only what the user writes. The composer opens below the commented line, titled
-- ComposerModel.title, with the code as virtual lines above the text, scrolled into view.
--   keys.views.composer.save (<C-s>), :w   save(lines); the float stays open
--   q                                      keep(lines), then close
--   :q!                                    discard(), then close
--   any other close                        nothing: the draft stays as last stored
--
-- Telling :q! from every other close. The area's buffer is bufhidden=hide, not safe_buf's wipe: with
-- hide, Neovim unloads the buffer only on a forced :quit (QuitPre, then BufUnload), while :q, :close,
-- :x, :wq and window commands leave it hidden (BufHidden). Either way the area wipes the buffer on the
-- next tick, so it lives no longer than its window, as a wiped one would.

local config = require("lookout.core.config")
local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")

local M = {}

local NS = vim.api.nvim_create_namespace("lookout.composer")
local GROUP = "lookout_text_area"

---Rows the composer keeps for text however short it is.
local TEXT_ROWS_MIN = 3

---Buffer names are unique: a closed area's buffer is wiped a tick after its window closes.
local serial = 0

---@class lookout.TextAreaOpts
---@field name string                       the buffer's kind in its name, lookout://<name>/<n>
---@field float vim.api.keyset.win_config
---@field enter boolean                     whether the float takes the cursor
---@field lines string[]                    the starting text
---@field write fun(lines: string[]): boolean   :w, and whatever key the view binds to TextArea.write;
---                                             true when the text was taken, false to leave it modified
---@field discard fun()                     :q!

---@class lookout.TextArea : lookout.SafeBuf
---@field write fun()   what :w does: write(lines); the buffer is unmodified when the text was taken

---The buffer's text.
---@param bufnr integer
---@return string[]
local function text_of(bufnr)
  return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
end

---@param win integer?
local function close(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
end

---@param bufnr integer
local function wipe_later(bufnr)
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
  end)
end

---An editable acwrite float (the composer, the thread view's reply area) whose :w reports `write` and
---whose :q! reports `discard`; any other close reports nothing. Its buffer is wiped when it closes.
---@param opts lookout.TextAreaOpts
---@return lookout.TextArea
function M.text_area(opts)
  serial = serial + 1
  local area = safe_buf.create({
    kind = "acwrite",
    name = ("lookout://%s/%d"):format(opts.name, serial),
    filetype = "markdown",
    float = opts.float,
    enter = opts.enter,
  }) --[[@as lookout.TextArea]]
  local buf = area.bufnr
  vim.bo[buf].bufhidden = "hide"
  safe_buf.set_lines(buf, 0, -1, opts.lines)
  vim.bo[buf].modified = false

  function area.write()
    if opts.write(text_of(buf)) then
      vim.bo[buf].modified = false
    end
  end

  local group = vim.api.nvim_create_augroup(GROUP, { clear = false })
  local quitting = false
  local function on(events, callback)
    vim.api.nvim_create_autocmd(events, { group = group, buffer = buf, callback = callback })
  end
  on("BufWriteCmd", area.write)
  on("QuitPre", function()
    quitting = true
    vim.schedule(function()
      quitting = false
    end)
  end)
  on("BufUnload", function()
    if quitting then
      quitting = false
      opts.discard()
    end
  end)
  on({ "BufHidden", "BufUnload" }, function()
    wipe_later(buf)
  end)
  return area
end

---Whether a text area in `tab` holds text its view was not given: typed since it opened or was last taken.
---Closing the tab would lose it.
---@param tab integer
---@return boolean
function M.unsaved_in(tab)
  return vim.iter(vim.api.nvim_tabpage_list_wins(tab)):any(function(win)
    local buf = vim.api.nvim_win_get_buf(win)
    return vim.b[buf].lookout_safe ~= nil and vim.bo[buf].buftype == "acwrite" and vim.bo[buf].modified
  end)
end

---The composer's float: below `at.line` of `at.win`, as tall as the code and the text.
---@param model lookout.ComposerModel
---@param at lookout.ComposerAnchor
---@return vim.api.keyset.win_config
local function below(model, at)
  local rows = #model.code + math.max(#model.lines, TEXT_ROWS_MIN)
  return {
    relative = "win",
    win = at.win,
    bufpos = { at.line - 1, 0 },
    row = 1,
    col = 0,
    width = math.max(20, math.min(vim.api.nvim_win_get_width(at.win) - 2, 100)),
    height = math.max(1, math.min(rows, vim.o.lines - vim.o.cmdheight - 4)),
    border = "rounded",
    title = text.single_line(text.sanitize(model.title)),
    title_pos = "left",
    style = "minimal",
  }
end

---The code as virtual lines above the first line of text, scrolled into view.
---@param area lookout.TextArea
---@param code string[]
local function show_code(area, code)
  if #code == 0 then
    return
  end
  vim.api.nvim_buf_set_extmark(area.bufnr, NS, 0, 0, {
    virt_lines = safe_buf.virt_lines(code, "Comment"),
    virt_lines_above = true,
  })
  vim.api.nvim_win_call(area.win --[[@as integer]], function()
    vim.fn.winrestview({ topfill = #code })
  end)
end

---The composer view: one composer at a time; opening one closes the one open, which reports nothing.
---@param cfg lookout.Config
---@return lookout.ComposerView
function M.new(cfg)
  local keys = config.view_keys(cfg, "composer")
  local open_win ---@type integer?

  ---@param model lookout.ComposerModel
  ---@param at lookout.ComposerAnchor
  ---@param events lookout.ComposerEvents
  ---@return lookout.TextArea
  local function open(model, at, events)
    close(open_win)
    local area = M.text_area({
      name = "composer",
      float = below(model, at),
      enter = true,
      lines = model.lines,
      write = function(lines)
        events.save(lines)
        return true
      end,
      discard = events.discard,
    })
    local win = area.win --[[@as integer]]
    open_win = win
    show_code(area, model.code)
    if keys.save then
      vim.keymap.set({ "n", "i" }, keys.save, area.write, { buffer = area.bufnr, nowait = true, desc = "lookout: save the draft" })
    end
    vim.keymap.set("n", "q", function()
      events.keep(text_of(area.bufnr))
      close(win)
    end, { buffer = area.bufnr, nowait = true, desc = "lookout: keep the draft and close" })
    return area
  end

  return { open = open }
end

return M
