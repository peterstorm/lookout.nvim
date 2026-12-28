-- What fugitive shows, for the specs that hand it a file or a blame.

local M = {}

---The current tab's window whose buffer is fugitive's blame (filetype fugitiveblame), or nil.
---@return integer?
function M.blame_window()
  return vim.iter(vim.api.nvim_tabpage_list_wins(0)):find(function(win)
    return vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "fugitiveblame"
  end)
end

---The parts of a fugitive object buffer's name, or nil: `fugitive://<common dir>//<commit>/<path>`.
---@param buf integer
---@return { dir: string, commit: string, path: string }?
function M.object_of(buf)
  local dir, commit, path = vim.api.nvim_buf_get_name(buf):match("^fugitive://(.-)//(%x+)/(.+)$")
  return dir and { dir = vim.uv.fs_realpath(dir) or dir, commit = commit, path = path } or nil
end

return M
