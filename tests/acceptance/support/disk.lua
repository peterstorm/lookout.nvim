-- Work without the disk's flush, for the cases that bound how long the editor is held up by something else.
-- The store flushes its file and directory synchronously (fsync), for as long as the disk takes: a slow disk
-- alone would fail such a bound.

local M = {}

---Runs `fn` with vim.uv.fs_fsync answering success at once, and restores it even when `fn` raises.
---@param fn fun()
function M.without_flush(fn)
  local fsync = vim.uv.fs_fsync
  vim.uv.fs_fsync = function()
    return true
  end
  local ok, err = pcall(fn)
  vim.uv.fs_fsync = fsync
  if not ok then
    error(err, 0)
  end
end

return M
