-- tests/core/support/contract: asserting a pure-core function refuses a caller defect by raising.
--
--   local contract = require("core.support.contract")
--   contract.raises_precondition("capture", placement.capture, lines, R(0, 1))
--   local message = contract.raised(function() rk().resolve(bad) end)
--
-- Specs use these rather than a pcall of their own: `not pcall(fn)` holds for any error, a Lua runtime
-- error in the function under test included.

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

---Asserts `fn` raises an error whose message holds `needle`.
---@param fn fun()
---@param needle string
function M.raises(fn, needle)
  local message = M.raised(fn)
  truthy(message:find(needle, 1, true), ("expected an error containing %q, got %q"):format(needle, message))
end

return M
