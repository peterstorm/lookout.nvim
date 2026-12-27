-- The review tab's frame (CT-5, FR-030, FR-038): a new last tab with the panel on the left and the pane
-- on the right, opened and closed without touching the user's other tabs, windows or buffers; the
-- panel buffer drawn through shell/safe_buf (AD-8), its span highlights in the `lookout_panel`
-- namespace; the review summary as the tab's label (t:lookout_label, for a user's tabline) and the
-- panel's status line. What the pane shows is file_pane's and object_buf's; this module draws only.
-- A review tab is one whose t:lookout_panel names its panel buffer; every function answers nothing or
-- does nothing for a tab that is gone or not a review tab, so a late draw after a close is harmless.

local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")
local windows = require("lookout.shell.windows")

local M = {}

local PANEL_WIDTH = 40
local PANEL_FILETYPE = "lookoutpanel"
local NS = vim.api.nvim_create_namespace("lookout_panel")

---The panel window's own options, set window-locally so neither the global values nor the windows
---the user opens elsewhere change.
local PANEL_OPTIONS = {
  number = false,
  relativenumber = false,
  signcolumn = "no",
  foldcolumn = "0",
  wrap = false,
  list = false,
  spell = false,
  cursorline = true,
  winfixwidth = true,
}

---Whether tabpage `page` is open: one of nvim_list_tabpages(). Not nvim_tabpage_is_valid, which on
---Neovim 0.10 still answers true for a tabpage inside its own TabClosed (0.11+ answers false there), so
---a TabClosed handler would keep what the closed tab held.
---@param page integer
---@return boolean
function M.is_open(page)
  return vim.list_contains(vim.api.nvim_list_tabpages(), page)
end

---@param page integer
---@return boolean
local function is_review(page)
  return M.is_open(page) and vim.t[page].lookout_panel ~= nil
end

---The tab's non-floating windows, left to right (then top to bottom).
---@param page integer
---@return integer[]
local function windows_of(page)
  local wins = vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative == ""
  end, vim.api.nvim_tabpage_list_wins(page))
  table.sort(wins, function(a, b)
    local pa, pb = vim.api.nvim_win_get_position(a), vim.api.nvim_win_get_position(b)
    if pa[2] ~= pb[2] then
      return pa[2] < pb[2]
    end
    return pa[1] < pb[1]
  end)
  return wins
end

---A read-only, empty panel buffer.
---@return integer
local function new_panel()
  local bufnr = safe_buf.create({ kind = "scratch", filetype = PANEL_FILETYPE }).bufnr
  vim.bo[bufnr].modifiable = false
  return bufnr
end

---Shows the tab's label, if it has one, literally (`%` escaped) as the panel window's status line.
---@param page integer
---@param win integer
local function show_label(page, win)
  local label = vim.t[page].lookout_label
  if label then
    vim.api.nvim_set_option_value("statusline", (label:gsub("%%", "%%%%")), { scope = "local", win = win })
  end
end

---Gives `win` the panel's options, width and the tab's label.
---@param page integer
---@param win integer
local function frame_panel(page, win)
  for name, value in pairs(PANEL_OPTIONS) do
    vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
  show_label(page, win)
  vim.api.nvim_win_set_width(win, PANEL_WIDTH)
end

---The panel's window and buffer, when the panel is on screen in its tab.
---@param page integer
---@return integer? win
---@return integer? bufnr
local function find_panel(page)
  local bufnr = vim.t[page].lookout_panel
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(page)) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      return win, bufnr
    end
  end
  return nil
end

---Answers what `change` answers for its arguments; when it raises, wipes `bufnr`, which nothing shows, and raises
---the same.
---@param bufnr integer
---@param change function
---@return any
local function or_wipe(bufnr, change, ...)
  local ok, answer = pcall(change, ...)
  if not ok then
    windows.wipe(bufnr)
    error(answer, 0)
  end
  return answer
end

---Opens a window on `bufnr`, a new buffer, without entering it. Raises if Neovim refuses, wiping the buffer.
---@param bufnr integer
---@param config vim.api.keyset.win_config
---@return integer win
local function open_beside(bufnr, config)
  return or_wipe(bufnr, windows.open, bufnr, config)
end

---The panel, put back on the left of its tab when the user closed its window (which wiped it).
---@param page integer
---@return integer win
---@return integer bufnr
local function ensure_panel(page)
  local win, bufnr = find_panel(page)
  if win and bufnr then
    return win, bufnr
  end
  bufnr = new_panel()
  win = open_beside(bufnr, { split = "left", win = windows_of(page)[1] })
  vim.t[page].lookout_panel = bufnr
  frame_panel(page, win)
  return win, bufnr
end

---Opens an empty pane right of the panel (its scratch buffer wiped once a file replaces it) and
---restores the panel's width. Raises if Neovim refuses the split, wiping the unshown placeholder.
---@param page integer
---@param panel integer
---@return integer win
local function open_pane(page, panel)
  local placeholder = safe_buf.create({ kind = "scratch" }).bufnr
  local win = open_beside(placeholder, { split = "right", win = panel })
  frame_panel(page, panel)
  return win
end

---Shows `panel` in a new last tab with an empty pane beside it; the new tab is current.
---@param panel integer
---@return integer tab
local function frame_tab(panel)
  vim.cmd(("$tab sbuffer %d"):format(panel))
  local page = vim.api.nvim_get_current_tabpage()
  vim.t[page].lookout_panel = panel
  open_pane(page, vim.api.nvim_get_current_win())
  return page
end

---Opens a new last tab holding an empty panel on the left and an empty pane on the right, and makes it
---current with the cursor in the panel. Every other tab, window and buffer stays as it was: the panel
---comes in through `:$tab sbuffer`, so no `[No Name]` buffer is made. Raises if Neovim refuses at any
---step (an autocommand can fail `:$tab sbuffer` after the tab exists), closing every tab the attempt
---made, wiping the panel and making the user's tab current again.
---@return integer tab   the tabpage
function M.open()
  local origin, tabs = vim.api.nvim_get_current_tabpage(), vim.api.nvim_list_tabpages()
  local panel = new_panel()
  local ok, page = pcall(frame_tab, panel)
  if ok then
    return page
  end
  for _, made in ipairs(vim.api.nvim_list_tabpages()) do
    if not vim.tbl_contains(tabs, made) then
      vim.cmd(("%dtabclose!"):format(vim.api.nvim_tabpage_get_number(made)))
    end
  end
  windows.wipe(panel)
  vim.api.nvim_set_current_tabpage(origin)
  error(page, 0)
end

---Closes the review tab `page` only: its windows close and lookout's buffers in them are wiped; a
---buffer with unsaved changes is hidden, its changes kept, whatever 'hidden' says. Closing the only tab
---first opens an empty one, since Neovim keeps at least one. Does nothing for a tab that is gone or not
---a review tab.
---@param page integer
function M.close(page)
  if not is_review(page) then
    return
  end
  if #vim.api.nvim_list_tabpages() == 1 then
    vim.cmd("tabnew")
  end
  vim.cmd(("%dtabclose!"):format(vim.api.nvim_tabpage_get_number(page)))
end

---Sets the tab's label (review_core.summary, FR-038), sanitized and single-lined: kept as
---t:lookout_label for the tab line and shown as the panel window's status line.
---@param page integer
---@param label string
function M.set_label(page, label)
  if not is_review(page) then
    return
  end
  vim.t[page].lookout_label = text.single_line(text.sanitize(label))
  local win = find_panel(page)
  if win then
    show_label(page, win)
  end
end

---The tab's label, or nil when none was set or the tab is not a review tab.
---@param page integer
---@return string?
function M.label(page)
  if not is_review(page) then
    return nil
  end
  return vim.t[page].lookout_label
end

---Draws the panel: the lines' text through safe_buf (sanitized, the buffer staying read-only) and each
---span as a highlight in the `lookout_panel` namespace, clamped to its sanitized line; the previous
---lines and highlights are replaced. `cursor` (1-based, clamped to the panel) moves the panel's cursor;
---without it the cursor stays. A panel the user closed is put back on the left first. Does nothing for
---a tab that is gone or not a review tab.
---@param page integer
---@param lines lookout.PanelLine[]
---@param cursor integer?
function M.draw_panel(page, lines, cursor)
  if not is_review(page) then
    return
  end
  local win, bufnr = ensure_panel(page)
  safe_buf.set_lines(bufnr, 0, -1, vim.tbl_map(function(line)
    return line.text
  end, lines))
  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
  local drawn = vim.api.nvim_buf_get_lines(bufnr, 0, -1, true)
  for row, line in ipairs(lines) do
    local len = #drawn[row]
    for _, span in ipairs(line.spans) do
      local col, end_col = math.min(span.col, len), math.min(span.end_col, len)
      if end_col > col then
        vim.api.nvim_buf_set_extmark(bufnr, NS, row - 1, col, { end_col = end_col, hl_group = span.hl })
      end
    end
  end
  if cursor then
    vim.api.nvim_win_set_cursor(win, { math.max(1, math.min(cursor, #drawn)), 0 })
  end
end

---The panel's window and buffer, or nil when the tab is gone, is not a review tab, or its panel was
---closed (draw_panel puts it back).
---@param page integer
---@return integer? win
---@return integer? bufnr
function M.panel(page)
  if not is_review(page) then
    return nil
  end
  return find_panel(page)
end

---Shows an empty scratch buffer in `win`, a pane's, wiped once a file replaces it. The buffer it showed is hidden,
---never abandoned with unsaved changes. Raises, with no buffer left behind, if Neovim refuses.
---@param win integer
function M.empty(win)
  local placeholder = safe_buf.create({ kind = "scratch" }).bufnr
  or_wipe(placeholder, windows.show, win, placeholder)
end

---The pane's window: the tab's rightmost window beside the panel; when the pane is split, the bottom
---window of the rightmost column. When the user closed it, an empty pane is opened right of the panel
---again (raising, with no buffer left behind, if Neovim refuses the split). Nil when the tab is gone or
---not a review tab.
---@param page integer
---@return integer? win
function M.pane(page)
  if not is_review(page) then
    return nil
  end
  local panel = find_panel(page)
  local wins = windows_of(page)
  local rightmost = wins[#wins]
  if rightmost ~= panel then
    return rightmost
  end
  return open_pane(page, panel)
end

return M
