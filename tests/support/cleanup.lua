-- What a testcase changed outside itself, put back when it ends, whatever its outcome.
--
--   local cleanup = require("support.cleanup")
--   cleanup.after_this_testcase(function() vim.g.clipboard = saved end)
--   cleanup.set_env("PATH", bin)
--
-- The last registered runs first, so two changes of one thing end at what it was. Every one runs, a failing one
-- included: one bad restore cannot leak the others' state into the next testcase. Then every failure is raised,
-- failing this testcase by name. The runner's after-each checks are process-wide, so the check is registered with a
-- testcase's first cleanup and unregisters itself: it runs after the world's reset and the SC-002 check.

local M = {}

local pending_restores = {} ---@type fun()[]

local function run_all()
  local restores = pending_restores
  pending_restores = {}
  local errors = {}
  for i = #restores, 1, -1 do
    local ok, e = pcall(restores[i])
    if not ok then
      errors[#errors + 1] = tostring(e)
    end
  end
  if #errors > 0 then
    error(("%d testcase cleanup(s) failed:\n%s"):format(#errors, table.concat(errors, "\n")), 0)
  end
end

---Runs `restore` once, after the current testcase.
---@param restore fun()
function M.after_this_testcase(restore)
  if #pending_restores == 0 then
    local unregister
    unregister = after_each_check(function()
      unregister()
      run_all()
    end)
  end
  pending_restores[#pending_restores + 1] = restore
end

---Sets an environment variable for this testcase only (nil unsets it).
---@param name string
---@param value string?
function M.set_env(name, value)
  local old = vim.env[name]
  vim.env[name] = value
  M.after_this_testcase(function()
    vim.env[name] = old
  end)
end

return M
