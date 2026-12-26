-- core/first_ranges: the range each working-tree lines note had when a review tab first saw it, so a note
-- placed elsewhere since is marked moved (↷, FR-064). Pure. Every capture keeps the ranges already
-- recorded, so the mark does not depend on who captures first, as long as a capture comes before a
-- relocation is applied.

local M = {}

---Immutable; built only by this module.
---@class lookout.FirstRanges
---@field package by_id table<string, lookout.LineRange>  by note id

---@type lookout.FirstRanges
M.EMPTY = { by_id = {} }

---`first`, with the current range of every live working-tree lines note it has none for.
---@param first lookout.FirstRanges
---@param doc lookout.ReviewDoc
---@return lookout.FirstRanges
function M.capture(first, doc)
  local by_id = vim.tbl_extend("force", {}, first.by_id)
  for id, item in pairs(doc.notes) do
    local n = not item.deleted and item.value or nil
    if n and n.kind == "lines" and n.rev.kind == "worktree" and not by_id[id] then
      by_id[id] = n.range
    end
  end
  return { by_id = by_id }
end

---The range `n` was first seen at: its own when no capture saw it.
---@param first lookout.FirstRanges
---@param n lookout.LinesNote  rev worktree
---@return lookout.LineRange
function M.of(first, n)
  return first.by_id[n.id] or n.range
end

return M
