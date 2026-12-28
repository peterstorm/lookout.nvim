-- Orders that do not depend on the run: a table's keys, and a list's copy, sorted.
--
--   local sorted = require("support.sorted")
--   for _, op in ipairs(sorted.keys(CALLS)) do … end
--   eq({ "a", "b" }, sorted.list(paths))

local M = {}

---@param t table<string, any>
---@return string[]
function M.keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

---A sorted copy of `list`, which stays as it was.
---@generic T
---@param list T[]
---@return T[]
function M.list(list)
  local out = vim.list_slice(list)
  table.sort(out)
  return out
end

return M
