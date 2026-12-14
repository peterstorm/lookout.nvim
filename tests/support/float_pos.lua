-- Where a float anchored to a buffer line (`relative = "win"`, `bufpos`) sits, for the view specs, on
-- every supported Neovim (NFR-024).
--
--   local float_pos = require("support.float_pos")
--   float_pos.expect_below(float_win, src_win, line, what)
--
-- lookout owns the anchor: the float's config names the source window, the line as bufpos and row 1 (the
-- screen row below it). Neovim owns the screen row it resolves that to. Neovim 0.11+ resolves it at once;
-- 0.10 resolves it only while a UI redraws, so under `nvim -l` (no UI) it reports the float at the
-- window's top. The anchor is checked everywhere and the screen row wherever Neovim resolves it here.

local M = {}

local resolves ---@type boolean?

---Whether this Neovim reports a bufpos float's screen position without a UI: a probe float anchored to
---line 3 of a scratch window, asked once per run.
---@return boolean
function M.resolves_headless()
  if resolves == nil then
    local prev = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "1", "2", "3", "4", "5" })
    local src = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 0, col = 0, width = 10, height = 5 })
    local probe = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
      relative = "win",
      win = src,
      bufpos = { 2, 0 },
      row = 1,
      col = 0,
      width = 5,
      height = 1,
    })
    resolves = vim.api.nvim_win_get_position(probe)[1] == vim.api.nvim_win_get_position(src)[1] + 3
    vim.api.nvim_win_close(probe, true)
    vim.api.nvim_win_close(src, true)
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.api.nvim_set_current_win(prev)
  end
  return resolves
end

---Fails unless `float` is anchored below `line` of `src` (its config), and, where Neovim resolves the
---anchor without a UI, shows on a screen row below that line's.
---@param float integer
---@param src integer
---@param line integer  1-based
---@param what string
function M.expect_below(float, src, line, what)
  local cfg = vim.api.nvim_win_get_config(float)
  if not vim.deep_equal({ "win", src, { line - 1, 0 } }, { cfg.relative, cfg.win, cfg.bufpos }) or cfg.row < 1 then
    error(("%s: not anchored below line %d of window %d: %s"):format(what, line, src, vim.inspect(cfg)), 2)
  end
  if M.resolves_headless() then
    local top = vim.fn.win_screenpos(float)[1]
    local line_row = vim.fn.win_screenpos(src)[1] + vim.api.nvim_win_call(src, function()
      return line - vim.fn.line("w0")
    end)
    if top <= line_row then
      error(("%s: the float (screen row %d) is not below line %d (screen row %d)"):format(what, top, line, line_row), 2)
    end
  end
end

return M
