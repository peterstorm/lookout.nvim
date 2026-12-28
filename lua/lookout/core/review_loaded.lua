-- core/review_loaded: what a review tab has read of its target, and so what its panel may show. Pure.
--
--   reading      nothing yet: the panel appears with its files, never claiming a count it has not read. A tab whose
--                target is read again keeps the panel it had on screen until then.
--   unreadable   the target's files could not be read: the panel is its header alone.
--   placing      the target's files are read, its drafts and notes not yet placed on them.
--   read         both: the panel is whole.
-- With files, `whole` is the target's and `view` what the current view's diffs are: `whole` itself in the full view,
-- a commit's or the interdiff's otherwise. So no view outlives the target it is of.

local M = {}

---What the diffs of a view run between, and the diff of each of its files.
---@class lookout.review_loaded.View
---@field span lookout.ReviewSpan
---@field diffs table<lookout.RepoPath, lookout.FileDiff>

---The whole target's files as the panel lists them, and the commits between its ends; for a working tree's span,
---each present file's content as I have it now (none for a span with a head).
---@class lookout.review_loaded.Whole : lookout.review_loaded.View
---@field files lookout.FileEntry[]
---@field contents table<lookout.RepoPath, string[]>
---@field commits lookout.LogCommit[]   oldest first

---@alias lookout.review_loaded.Loaded
---| { kind: "reading", whole: nil, view: nil }
---| { kind: "unreadable", whole: nil, view: nil }
---| { kind: "placing", whole: lookout.review_loaded.Whole, view: lookout.review_loaded.View }
---| { kind: "read", whole: lookout.review_loaded.Whole, view: lookout.review_loaded.View }

M.READING = { kind = "reading" } ---@type lookout.review_loaded.Loaded
M.UNREADABLE = { kind = "unreadable" } ---@type lookout.review_loaded.Loaded

---The target's files, just read: in the full view.
---@param whole lookout.review_loaded.Whole
---@return lookout.review_loaded.Loaded
function M.placing(whole)
  return { kind = "placing", whole = whole, view = whole }
end

---@param l lookout.review_loaded.Loaded   placing
---@return lookout.review_loaded.Loaded
function M.placed(l)
  assert(l.kind == "placing", "review_loaded: only files that were read are placed on")
  return { kind = "read", whole = l.whole, view = l.view }
end

---@param l lookout.review_loaded.Loaded   read
---@param view lookout.review_loaded.View?   nil: the full view
---@return lookout.review_loaded.Loaded
function M.in_view(l, view)
  assert(l.kind == "read", "review_loaded: a view is of files that were read")
  return { kind = "read", whole = l.whole, view = view or l.whole }
end

---A working tree's file as an edit left it.
---@class lookout.review_loaded.Edit
---@field path lookout.RepoPath
---@field diff lookout.FileDiff
---@field content string[]
---@field entry { additions: integer, deletions: integer, blob: lookout.Sha }

---The target with one of its files edited. A view that is not the full one keeps its own diffs.
---@param l lookout.review_loaded.Loaded   with files
---@param edit lookout.review_loaded.Edit
---@return lookout.review_loaded.Loaded
function M.edited(l, edit)
  local was = assert(l.whole, "review_loaded: an edit is of files that were read")
  local whole = {
    span = was.span,
    files = vim.tbl_map(function(f)
      return f.path == edit.path and vim.tbl_extend("force", f, edit.entry) or f
    end, was.files),
    diffs = vim.tbl_extend("force", was.diffs, { [edit.path] = edit.diff }),
    contents = vim.tbl_extend("force", was.contents, { [edit.path] = edit.content }),
    commits = was.commits,
  }
  return { kind = l.kind, whole = whole, view = l.view == was and whole or l.view }
end

return M
