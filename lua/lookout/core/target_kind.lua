-- core/target_kind: the closed set of lookout.ReviewTarget's kinds, and the tables over it. Every "what does each kind
-- of target do" is a `total`: one that misses a kind, or names another, raises as its module loads, so a new kind
-- cannot be forgotten in a table no test happens to read.

local M = {}

---The kinds that review a PR: each carries `pr`, and its diff runs from the merge base.
---@type lookout.ReviewTargetKind[]
M.PR = { "open_pr", "merged_pr", "closed_pr" }

---The kinds that review commits or a working tree without one.
---@type lookout.ReviewTargetKind[]
M.LOCAL = { "commit", "branch", "since_last_look" }

---@type lookout.ReviewTargetKind[]
M.ALL = vim.list_extend(vim.list_slice(M.PR), M.LOCAL)

---`by_kind`, an entry for every kind, as the function that answers a kind's. A kind outside the set is a caller
---defect, raised at the caller.
---@generic T
---@param by_kind table<lookout.ReviewTargetKind, T>
---@return fun(kind: lookout.ReviewTargetKind): T
function M.total(by_kind)
  local entries = {}
  for _, kind in ipairs(M.ALL) do
    if by_kind[kind] == nil then
      error("a table over ReviewTarget's kinds misses " .. kind, 2)
    end
    entries[kind] = by_kind[kind]
  end
  for kind in pairs(by_kind) do
    if entries[kind] == nil then
      error("a table over ReviewTarget's kinds names another: " .. tostring(kind), 2)
    end
  end
  return function(kind)
    local entry = entries[kind]
    if entry == nil then
      error("ReviewTarget kind outside the closed set: " .. tostring(kind), 3)
    end
    return entry
  end
end

---Whether a kind reviews a PR.
---@type fun(kind: lookout.ReviewTargetKind): boolean
M.is_pr = M.total({ open_pr = true, merged_pr = true, closed_pr = true, commit = false, branch = false, since_last_look = false })

return M
