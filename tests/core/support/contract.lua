-- tests/core/support/contract: asserting a pure-core function refuses a caller defect by raising.
--
--   local contract = require("core.support.contract")
--   contract.raises_precondition("capture", anchor.capture, lines, R(0, 1))
--   local message = contract.raised(function() rk().resolve(bad) end)
--
-- One copy replaces the per-spec ones the round-2 review found (s13 code-simplifier-1, s16
-- code-simplifier-2): raises_precondition in anchor_spec, drafts_spec, history_spec and mapping_spec
-- (mapping_spec's copy hard-coded "map_hunk": pass it as `name`), and raises(fn) in review_keys_spec
-- and review_keys_clash_spec (now raised(fn)).

local M = {}

---Asserts fn(...) raises a precondition message naming `name`, not a Lua runtime error ("attempt to
---index a nil value" and the like would pass a bare pcall check while proving nothing).
---@param name string
---@param fn function
---@param ... any
function M.raises_precondition(name, fn, ...)
  local ok, e = pcall(fn, ...)
  truthy(not ok, "expected " .. name .. " to raise")
  local message = tostring(e)
  truthy(not message:find("attempt to", 1, true), "a Lua runtime error, not the precondition: " .. message)
  truthy(message:find(name, 1, true), "the message names " .. name .. ": " .. message)
end

---The message `fn` raises; fails the testcase when it returns.
---@param fn fun()
---@return string
function M.raised(fn)
  local ok, e = pcall(fn)
  truthy(not ok, "expected an error")
  return tostring(e)
end

return M
