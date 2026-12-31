-- core/number: what a whole number is, for the readers of values from outside lookout: gh's JSON, the stored files, the
-- user's options, git's arguments. Pure.

local M = {}

---@param v any
---@return boolean   false for an infinity and for NaN
function M.is_integer(v)
  return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
end

return M
