-- core/renames: the path a diff's base holds a file at. Pure.
--
-- A review names a file by its path on the head's side, as GitHub does for a comment on either side
-- (FR-039). The base has a renamed or copied file at the path it came from, so a read of a base-side file
-- goes through base_path, with the changes git's rename detection found from that base (ObjectReads.diff_files).

local M = {}

---Where the base of `changes` holds the file the head has at `path`: the path it was renamed or copied from,
---else `path` itself.
---@param changes lookout.FileChange[]
---@param path lookout.RepoPath
---@return lookout.RepoPath
function M.base_path(changes, path)
  local change = vim.iter(changes):find(function(c)
    return c.path == path
  end)
  return change and change.previous_path or path
end

return M
