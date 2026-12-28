-- core/pane_file: what the review tab's pane shows (lookout.PaneFile), from the lines read of a file, and where the next
-- change in it is. Pure; shell/file_pane draws it.

local inline = require("lookout.core.inline")

local M = {}

---A PaneFile: the real file under `root` when there is one, else the object at `sha`.
---@param path lookout.RepoPath
---@param root string?
---@param sha lookout.Sha
---@param from { sha: lookout.Sha, path: lookout.RepoPath }   the commit `base` was read at, and the file's path there
---@param base string[]
---@param head string[]
---@param deleted boolean        the head lacks the file: `head` is empty
---@return lookout.PaneFile
function M.of(path, root, sha, from, base, head, deleted)
  local both = { path = path, base = from.sha, base_path = from.path, lines = head, base_lines = base, render = inline.render(base, head) }
  if root then
    return vim.tbl_extend("error", both, { kind = "worktree", abs = root .. "/" .. path })
  end
  return vim.tbl_extend("error", both, { kind = "object", sha = sha, deleted = deleted })
end

---A shown working-tree file with its head now `head`: the same real file (its own path under its own
---root, whatever view is current), diffed again over the base it was shown against.
---@param file lookout.PaneFile   a worktree PaneFile
---@param head string[]
---@return lookout.PaneFile
function M.rerendered(file, head)
  return vim.tbl_extend("force", file, { lines = head, render = inline.render(file.base_lines, head) })
end

---The first of `stops` after the pane's line `line`, wrapping to the first; nil for none.
---@param stops lookout.PaneStop[]
---@param line integer
---@return lookout.PaneStop?
function M.next_stop(stops, line)
  for _, s in ipairs(stops) do
    if s.line > line then
      return s
    end
  end
  return stops[1]
end

return M
