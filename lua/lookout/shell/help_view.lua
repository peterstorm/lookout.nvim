-- The review tab's g? help (AD-17, FR-037): the lines core/review_keys.help_lines gives, in a float
-- lookout made through safe_buf (AD-8) with the cursor on its first line. Its keys are
-- `config.view_keys(cfg, "help")`: `close` (default `q`) closes it; a key set to false is not mapped.
-- One help float at a time: opening it again replaces the one already open.

local config = require("lookout.core.config")
local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")

local M = {}

local EMPTY = "no review keys are active"

local help_win ---@type integer?  the open help's float

---@param win integer?
local function close(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
end

---A centered float as wide as the longest line and as tall as the lines, within the editor.
---@param lines string[]
---@return vim.api.keyset.win_config
local function centered(lines)
  local longest = 0
  for _, l in ipairs(lines) do
    longest = math.max(longest, vim.fn.strdisplaywidth(text.sanitize(l)))
  end
  local width = math.max(1, math.min(vim.o.columns - 4, longest))
  local height = math.max(1, math.min(vim.o.lines - vim.o.cmdheight - 4, #lines))
  return {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = "rounded",
    title = " lookout keys ",
    title_pos = "center",
    style = "minimal",
  }
end

---Opens the help over `lines` (one active key each), replacing a help already open; the cursor moves
---into it. No lines: it says no key is active.
---@param lines string[]
---@param cfg lookout.Config
---@return lookout.SafeBuf
function M.open(lines, cfg)
  close(help_win)
  local shown = #lines > 0 and lines or { EMPTY }
  local view = safe_buf.create({ kind = "scratch", float = centered(shown) })
  local win = view.win --[[@as integer]]
  help_win = win
  safe_buf.set_lines(view.bufnr, 0, -1, shown)
  vim.bo[view.bufnr].modifiable = false
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  local keys = config.view_keys(cfg, "help")
  if keys.close then
    vim.keymap.set("n", keys.close, function()
      close(win)
    end, { buffer = view.bufnr, nowait = true, desc = "lookout: close the help" })
  end
  return view
end

return M
