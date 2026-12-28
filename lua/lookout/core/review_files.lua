-- core/review_files: the FileEntry list of a review tab, from what git answers: the changes and their diffs, check-attr's
-- marks, the threads GitHub counts. Pure. Which files a view lists and what a key does to them is core/review's; a
-- working tree's own files are assembled there too (worktree_*) before they become entries here.

local generated = require("lookout.core.generated")

local M = {}

---@param diff lookout.FileDiff?
---@return integer additions
---@return integer deletions
function M.counts(diff)
  local additions, deletions = 0, 0
  for _, h in ipairs(diff and diff.hunks or {}) do
    additions, deletions = additions + h.new_count, deletions + h.old_count
  end
  return additions, deletions
end

---@param diffs lookout.FileDiff[]
---@return table<lookout.RepoPath, lookout.FileDiff>
function M.by_path(diffs)
  local out = {}
  for _, d in ipairs(diffs) do
    out[d.path] = d
  end
  return out
end

---The files an interdiff lists: each of the target's `files` it changed, with what the interdiff did to it
---(status, the path it came from, counts). The target says how the file differs from the merge base, which is
---not where the interdiff starts: a file the PR adds may have been there at the reviewed head.
---@param files lookout.FileEntry[]
---@param diffs table<lookout.RepoPath, lookout.FileDiff>
---@return lookout.FileEntry[]
function M.changed_since(files, diffs)
  local out = {}
  for _, f in ipairs(files) do
    local diff = diffs[f.path]
    if diff then
      local additions, deletions = M.counts(diff)
      out[#out + 1] = {
        path = f.path,
        status = diff.status,
        old_path = diff.old_path,
        blob = f.blob,
        additions = additions,
        deletions = deletions,
        generated = f.generated,
        threads = f.threads,
      }
    end
  end
  return out
end

---The FileEntry of each change: its counts from the diff, generated from check-attr's marks (else the
---lockfile names), its blob from the change (else, for a working-tree file, from `blobs`).
---@param changes lookout.FileChange[]
---@param diffs table<lookout.RepoPath, lookout.FileDiff>
---@param attrs table<lookout.RepoPath, boolean>
---@param lockfiles string[]
---@param blobs table<lookout.RepoPath, lookout.Sha>
---@return lookout.FileEntry[]
function M.entries(changes, diffs, attrs, lockfiles, blobs)
  local marks = {}
  for p, is in pairs(attrs) do
    marks[p] = is and "generated" or "not_generated"
  end
  return vim.tbl_map(function(c)
    local additions, deletions = M.counts(diffs[c.path])
    return {
      path = c.path,
      status = c.status,
      old_path = (c.status == "R" or c.status == "C") and c.previous_path or nil,
      blob = c.status ~= "D" and (c.blob or blobs[c.path]) or nil,
      additions = additions,
      deletions = deletions,
      generated = generated.is_generated(c.path, marks, lockfiles),
      threads = 0,
    }
  end, changes)
end

---Each file's GitHub thread count.
---@param files lookout.FileEntry[]
---@param threads lookout.Thread[]
---@return lookout.FileEntry[]
function M.with_threads(files, threads)
  local count = {}
  for _, t in ipairs(threads) do
    count[t.path] = (count[t.path] or 0) + 1
  end
  return vim.tbl_map(function(f)
    return vim.tbl_extend("force", f, { threads = count[f.path] or 0 })
  end, files)
end

---@param files lookout.FileEntry[]
---@param path lookout.RepoPath?
---@return lookout.FileEntry?
function M.find(files, path)
  for _, f in ipairs(files) do
    if f.path == path then
      return f
    end
  end
  return nil
end

return M
