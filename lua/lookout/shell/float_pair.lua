-- shell/float_pair: two floats of one review tab, a read-only one above a text area that holds the cursor: the shell
-- of the thread view (shell/thread_view) and the submit view (shell/submit_view). The upper buffer comes from safe_buf
-- and the lower from composer.text_area (AD-8).
--
-- `new` makes one view's pairs, at most one to a tab. A pair opens in its own tab without taking the cursor from
-- another. When one of its floats is closed any other way than `close`, the pair's `gone` runs on the next tick, if it
-- is still the tab's pair, and closes it: until then `of` answers it with `whole` false.

local composer = require("lookout.shell.composer")
local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")

local M = {}

---@class lookout.FloatPair
---@field upper lookout.SafeBuf
---@field lower lookout.TextArea
---@field held any   what its view keeps with it

---@class lookout.FloatPairLayout
---@field upper vim.api.keyset.win_config
---@field lower vim.api.keyset.win_config

---@class lookout.FloatPairSpec
---@field layout lookout.FloatPairLayout
---@field filetype string?   the upper buffer's
---@field area { name: string, lines: string[], write: (fun(lines: string[]): boolean), discard: fun() }   the text area's (lookout.TextAreaOpts)
---@field held any
---@field gone fun(pair: lookout.FloatPair)   a float was closed another way: it must close the pair

---@class lookout.FloatPairs
---@field layout fun(rows: integer, title: string, lower_title: string): lookout.FloatPairLayout
---@field open fun(tab: integer, spec: lookout.FloatPairSpec): lookout.FloatPair   `tab` is valid and has no pair
---@field of fun(tab: integer): lookout.FloatPair?
---@field close fun(tab: integer)   reports nothing; nothing without a pair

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

---Whether both floats of `pair` are open.
---@param pair lookout.FloatPair
---@return boolean
function M.whole(pair)
  return valid(pair.upper.win) and valid(pair.lower.win)
end

---Puts the floats of a whole pair where `layout` says, under its titles.
---@param pair lookout.FloatPair
---@param layout lookout.FloatPairLayout
function M.place(pair, layout)
  vim.api.nvim_win_set_config(pair.upper.win --[[@as integer]], layout.upper)
  vim.api.nvim_win_set_config(pair.lower.win --[[@as integer]], layout.lower)
end

---Maps `lhs` in both floats in Normal mode; a key that is off maps nothing.
---@param pair lookout.FloatPair
---@param lhs string?
---@param fn fun()
---@param desc string
function M.map(pair, lhs, fn, desc)
  if lhs then
    for _, buf in ipairs({ pair.upper.bufnr, pair.lower.bufnr }) do
      vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "lookout: " .. desc })
    end
  end
end

---@param view { group: string, lower_rows: integer }   its autocmd group, and how many rows its text area has
---@return lookout.FloatPairs
function M.new(view)
  local open = {} ---@type table<integer, lookout.FloatPair>  by tab
  local pairs_of = {}

  ---The two floats, centered in the editor: the upper as tall as its `rows` where they fit, the text area below.
  function pairs_of.layout(rows, title, lower_title)
    local screen = vim.o.lines - vim.o.cmdheight
    local width = math.max(20, math.min(vim.o.columns - 4, 100))
    local height = math.max(1, math.min(rows, screen - view.lower_rows - 6))
    local row = math.max(0, math.floor((screen - height - view.lower_rows - 4) / 2))
    local col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1)
    local function float(at, h, t)
      return {
        relative = "editor", row = at, col = col, width = width, height = h,
        border = "rounded", style = "minimal", title = text.sanitize(t), title_pos = "left",
      }
    end
    return { upper = float(row, height, title), lower = float(row + height + 2, view.lower_rows, lower_title) }
  end

  function pairs_of.of(tab)
    return open[tab]
  end

  function pairs_of.close(tab)
    local pair = open[tab]
    if pair then
      open[tab] = nil
      close(pair.upper.win)
      close(pair.lower.win)
    end
  end

  function pairs_of.open(tab, spec)
    local upper, lower ---@type lookout.SafeBuf, lookout.TextArea
    local enter = tab == vim.api.nvim_get_current_tabpage()
    in_tab(tab, function()
      upper = safe_buf.create({ kind = "scratch", filetype = spec.filetype, float = spec.layout.upper, enter = false })
      vim.bo[upper.bufnr].modifiable = false
      lower = composer.text_area(vim.tbl_extend("error", spec.area, { float = spec.layout.lower, enter = enter }))
    end)
    local pair = { upper = upper, lower = lower, held = spec.held }
    open[tab] = pair
    -- Closing the other float inside WinClosed would abort the close in progress (a :q! would then neither
    -- close nor unload the text area), so it waits a tick.
    for _, win in ipairs({ upper.win, lower.win }) do
      vim.api.nvim_create_autocmd("WinClosed", {
        group = vim.api.nvim_create_augroup(view.group, { clear = false }),
        pattern = tostring(win),
        once = true,
        callback = function()
          vim.schedule(function()
            if open[tab] == pair then
              spec.gone(pair)
            end
          end)
        end,
      })
    end
    return pair
  end

  return pairs_of
end

return M
