-- The peek float (AS-012, AS-013, FR-011) and the blame answer (FR-060, AS-053, AS-054). Every buffer
-- comes from safe_buf (AD-8). What a float says and how large it is are core/peek_card's.
--
-- show(path, source) opens a float under the cursor on source(1), a lookout.Peek (the Overlay's
-- `peek(bufnr, line, i)` bound to a buffer and line): titled by the model's title, its diff as the
-- lines. A line no PR touches (source(1) is nil) opens nothing. blame(answer, repo) shows a BlameAnswer
-- in the same float: a PR as "#<n> <title>", a commit as "<short> <subject>", an uncommitted line as
-- such. Both floats take the cursor; at most one is open, and showing another replaces it. Keys are
-- config.view_keys(cfg, "peek"); a key set to false is not mapped:
--   next (<Tab>), prev (<S-Tab>)   peek only: asks the source for the next or previous PR on the line,
--                                  wrapping, and redraws in place; with one PR it leaves the float as it
--                                  is; a PR the source no longer answers closes the float
--   yank (y)                       the PR's (or commit's) GitHub URL into the "+" and unnamed registers
--   open (o)                       closes the float and opens the review: a peek's PR at the file and the
--                                  model's line, a blame answer's PR or commit
--   close (q), close_alt (<Esc>)   closes the float
-- Closing returns the cursor to the window the float was opened from. An uncommitted line maps neither
-- yank nor open: it has no review and no URL.

local config = require("lookout.core.config")
local peek_card = require("lookout.core.peek_card")
local safe_buf = require("lookout.shell.safe_buf")

local M = {}

local GROUP = "lookout_peek"

---@class lookout.peek.Deps
---@field config lookout.Config
---@field open_review fun(request: lookout.TargetRequest, at: { path: lookout.RepoPath, line: integer }?)   review:open, injected

---@class lookout.PeekView
---@field show fun(path: lookout.RepoPath, source: fun(i: integer): lookout.Peek?)
---@field blame fun(answer: lookout.BlameAnswer, repo: lookout.GitHubRepo)

---The float on screen: its window and buffer, the window it came from, and the card it shows (cycling
---replaces the card).
---@class lookout.peek.Shown
---@field win integer
---@field buf integer
---@field from integer
---@field card lookout.PeekCard

---@param win integer?
---@return boolean
local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---The editor's room for a float now.
---@return lookout.peek_card.Room
local function room()
  return { width = vim.o.columns - 4, height = vim.o.lines - vim.o.cmdheight - 4 }
end

---@param url string
local function copy(url)
  vim.fn.setreg("+", url)
  vim.fn.setreg('"', url)
end

---@param deps lookout.peek.Deps
---@return lookout.PeekView
function M.new(deps)
  local keys = config.view_keys(deps.config, "peek")
  local shown ---@type lookout.peek.Shown?

  ---Sizes, titles and footers the float for its card, measured in the float's own buffer: a tab takes
  ---that buffer's 'tabstop', not the one of the buffer the float was opened from.
  ---@param s lookout.peek.Shown
  local function fit(s)
    vim.api.nvim_win_set_config(s.win, vim.api.nvim_buf_call(s.buf, function()
      return peek_card.frame(s.card, keys, room(), safe_buf.width)
    end))
  end

  ---Closes the float on screen, the cursor back in the window it came from.
  local function close()
    local s = shown
    shown = nil
    if s == nil then
      return
    end
    if vim.api.nvim_get_current_win() == s.win and valid(s.from) then
      vim.api.nvim_set_current_win(s.from)
    end
    if valid(s.win) then
      vim.api.nvim_win_close(s.win, true)
    end
  end

  ---Binds the float's keys and forgets it once its window closes, however that happens.
  ---@param s lookout.peek.Shown
  ---@param cycle (fun(s: lookout.peek.Shown, by: integer))?   peek floats only
  local function bind(s, cycle)
    local function map(lhs, fn, desc)
      if lhs then
        vim.keymap.set("n", lhs, fn, { buffer = s.buf, nowait = true, desc = "lookout: " .. desc })
      end
    end
    map(keys.close, close, "close the float")
    map(keys.close_alt, close, "close the float")
    if cycle then
      map(keys.next, function()
        cycle(s, 1)
      end, "the next PR on the line")
      map(keys.prev, function()
        cycle(s, -1)
      end, "the previous PR on the line")
    end
    if s.card.link.kind == "review" then
      map(keys.yank, function()
        copy(s.card.link.url)
      end, "copy the URL")
      map(keys.open, function()
        local link = s.card.link
        close()
        deps.open_review(link.request, link.at)
      end, "open the review")
    end
    vim.api.nvim_create_autocmd("WinClosed", {
      group = vim.api.nvim_create_augroup(GROUP, { clear = false }),
      pattern = tostring(s.win),
      once = true,
      callback = function()
        if shown == s then
          shown = nil
        end
      end,
    })
  end

  ---Opens `card` in a float under the cursor of the current window, replacing any float on screen.
  ---@param card lookout.PeekCard
  ---@param cycle (fun(s: lookout.peek.Shown, by: integer))?   peek floats only
  local function open(card, cycle)
    close()
    local from = vim.api.nvim_get_current_win()
    local float = {
      relative = "win",
      win = from,
      bufpos = { vim.api.nvim_win_get_cursor(from)[1] - 1, 0 },
      row = 1,
      col = 0,
      width = 1, -- `fit` sizes it once its buffer exists
      height = 1,
      border = "rounded",
      style = "minimal",
    }
    local made = safe_buf.create({ kind = "scratch", filetype = card.filetype, float = float, enter = true })
    local s = { win = made.win --[[@as integer]], buf = made.bufnr, from = from, card = card }
    safe_buf.set_lines(s.buf, 0, -1, card.lines)
    vim.bo[s.buf].modifiable = false
    fit(s)
    shown = s
    bind(s, cycle)
  end

  ---@param path lookout.RepoPath
  ---@param source fun(i: integer): lookout.Peek?
  local function show(path, source)
    local first = source(1)
    if first == nil then
      return
    end
    open(peek_card.of_peek(first, path), function(s, by)
      local i = peek_card.step(s.card, by)
      if i == nil then
        return
      end
      local p = source(i)
      if p == nil then
        close()
        return
      end
      s.card = peek_card.of_peek(p, path)
      safe_buf.set_lines(s.buf, 0, -1, s.card.lines)
      fit(s)
    end)
  end

  ---@param answer lookout.BlameAnswer
  ---@param repo lookout.GitHubRepo
  local function blame(answer, repo)
    open(peek_card.of_blame(answer, repo))
  end

  return { show = show, blame = blame }
end

return M
