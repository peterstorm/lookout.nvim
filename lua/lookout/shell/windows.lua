-- shell/windows: window and buffer changes that run the user's autocommands (BufLeave, BufEnter, WinClosed and
-- the like), made so that the change either happened or did not, whatever those autocommands do.
--
-- Neovim's API raises when an autocommand does, also when the change was made, and some raise before it was. At the
-- command line neither keeps a window from changing: the error is shown and the command goes on. The same here: an
-- autocommand that raises does not stop the change, and its error, unless Neovim already showed it, surfaces on the
-- next tick, as the user's own. What raises from these functions is Neovim's refusal alone (no room, 'winfixbuf', the command-line window), with
-- nothing changed.

local async = require("lookout.async")

local M = {}

---Runs `change`. When it raises but `done` says it was made, the error is an autocommand's.
---@param change fun()
---@param done fun(): boolean
local function run(change, done)
  local ok, err = pcall(change)
  if ok then
    return
  elseif not done() then
    error(err, 0)
  end
  async.surface(tostring(err))
end

---Shows `buf` in `win`. The buffer it showed is hidden, never abandoned with unsaved changes.
---@param win integer
---@param buf integer
function M.show(win, buf)
  local function shows()
    return vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
  end
  if shows() then
    return
  end
  local function hide(prefix)
    vim.api.nvim_win_call(win, function()
      vim.cmd(("%shide buffer %d"):format(prefix, buf))
    end)
  end
  run(function()
    local ok, err = pcall(hide, "")
    if not ok then
      if not shows() then
        pcall(hide, "silent! ") -- one that raised before the switch (BufLeave) stopped it; now its error does not
      end
      error(err, 0)
    end
  end, shows)
end

---Opens a window on `buf`, one no window shows yet, without entering it.
---@param buf integer
---@param config vim.api.keyset.win_config
---@return integer win
function M.open(buf, config)
  run(function()
    vim.api.nvim_open_win(buf, false, config)
  end, function()
    return vim.fn.win_findbuf(buf)[1] ~= nil
  end)
  return vim.fn.win_findbuf(buf)[1]
end

---Closes `win`, if there is one and it is open.
---@param win integer?
function M.close(win)
  if win and vim.api.nvim_win_is_valid(win) then
    run(function()
      vim.api.nvim_win_close(win, true)
    end, function()
      return not vim.api.nvim_win_is_valid(win)
    end)
  end
end

---Wipes `buf`, if there is such a buffer, its changes with it.
---@param buf integer
function M.wipe(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    run(function()
      vim.api.nvim_buf_delete(buf, { force = true })
    end, function()
      return not vim.api.nvim_buf_is_valid(buf)
    end)
  end
end

---Puts `win` in diff mode, or out of it.
---@param win integer
---@param on boolean
function M.diff(win, on)
  if vim.wo[win].diff ~= on then
    run(function()
      vim.api.nvim_win_call(win, function()
        vim.cmd(on and "diffthis" or "diffoff")
      end)
    end, function()
      return vim.wo[win].diff == on
    end)
  end
end

---Makes `win` the current window.
---@param win integer
function M.enter(win)
  run(function()
    vim.api.nvim_set_current_win(win)
  end, function()
    return vim.api.nvim_get_current_win() == win
  end)
end

return M
