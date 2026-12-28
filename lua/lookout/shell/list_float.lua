-- shell/list_float: a read-only list in a centered float, the shell of the review tab's help (shell/help_view) and
-- of `:Lookout log` (shell/log_view). The buffer comes from safe_buf (AD-8) and the float takes the cursor. Its keys
-- are `config.view_keys(cfg, view)`: `close` (default `q`) closes it; a key set to false is not mapped. One float at a
-- time for each list `new` makes: opening it again replaces the one already open.

local config = require("lookout.core.config")
local safe_buf = require("lookout.shell.safe_buf")

local M = {}

---@class lookout.ListFloatSpec
---@field view lookout.ViewName      whose keys it has
---@field title string
---@field what string                what its close key closes, e.g. "the help"
---@field cursor "first" | "last"    the line the cursor starts on

---Opens the float over `lines`, at least one.
---@alias lookout.ListFloat fun(lines: string[], cfg: lookout.Config): lookout.SafeBuf

---@param win integer?
local function close(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
end

---A centered float as wide as the longest line and as tall as the lines, within the editor.
---@param lines string[]
---@param title string
---@return vim.api.keyset.win_config
local function centered(lines, title)
  local width = math.max(1, math.min(vim.o.columns - 4, safe_buf.widest(lines)))
  local height = math.max(1, math.min(vim.o.lines - vim.o.cmdheight - 4, #lines))
  return {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = "rounded",
    title = (" %s "):format(title),
    title_pos = "center",
    style = "minimal",
  }
end

---@param spec lookout.ListFloatSpec
---@return lookout.ListFloat
function M.new(spec)
  local open ---@type integer?
  return function(lines, cfg)
    close(open)
    local view = safe_buf.create({ kind = "scratch", float = centered(lines, spec.title) })
    local win = view.win --[[@as integer]]
    open = win
    safe_buf.set_lines(view.bufnr, 0, -1, lines)
    vim.bo[view.bufnr].modifiable = false
    vim.api.nvim_win_set_cursor(win, { spec.cursor == "first" and 1 or #lines, 0 })
    local keys = config.view_keys(cfg, spec.view)
    if keys.close then
      vim.keymap.set("n", keys.close, function()
        close(win)
      end, { buffer = view.bufnr, nowait = true, desc = "lookout: close " .. spec.what })
    end
    return view
  end
end

return M
