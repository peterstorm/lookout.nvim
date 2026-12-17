-- The wiring specs' case wrapper and the patches they share (round-2 review, s26 architecture-tech-lead-1/3,
-- code-simplifier-1/2). Before, the comments, history and review wiring specs each held a copy of
-- close_reviews and case.
--
--   local cases = require("wiring.support.cases")
--   local case = cases.case
--   case("AS-047: ...", function() ... end)   -- it(), then every review tab closed, whatever the case did
--   patch.with_patched(cases.slow_git({ diff = 2500 }), function() ... end)
--
-- A case closes every review tab it left open (`:Review close`) while lookout is still loaded. The work in
-- flight for those tabs then drops before the world's reset and restart, which close the tab and unload
-- lookout. The triggers and waits are support.driver's.

local driver = require("support.driver")
local world = require("support.world")

local M = {}

---Closes every review tab left open (`:Review close` in each), then lets the work in flight for them drop
---(100 ms). Raises ":Review close failed: <each error>" if any close raised, after trying every tab.
function M.close_reviews()
  local failed = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if vim.t[tab].lookout_panel ~= nil then
      vim.api.nvim_set_current_tabpage(tab)
      local closed, e = pcall(driver.review, "close")
      if not closed then
        failed[#failed + 1] = tostring(e)
      end
    end
  end
  driver.settle(100)
  if #failed > 0 then
    error(":Review close failed: " .. table.concat(failed, "; "), 0)
  end
end

---Runs `fn` (with a traceback on failure), then `close` whatever `fn` did. Raises `fn`'s error, followed
---by `close`'s on a line of its own when both failed. Raises `close`'s error alone when only it failed.
---@param fn fun()
---@param close fun()
function M.closing(fn, close)
  local ok, err = xpcall(fn, debug.traceback)
  local closed, close_err = pcall(close)
  if not ok then
    error(closed and err or (err .. "\n" .. tostring(close_err)), 0)
  elseif not closed then
    error(close_err, 0)
  end
end

---it(), then close_reviews whatever the case did. A failed close fails the case, reported after the
---case's own error.
---@param name string
---@param fn fun()
function M.case(name, fn)
  it(name, function()
    M.closing(fn, M.close_reviews)
  end)
end

---A patch (support.patch) slowing the git subcommands in `delays` ({ [subcommand] = ms }) through
---world.slow_git. Undoing it ends every delay.
---@param delays table<string, integer>
---@return support.patch.Patch
function M.slow_git(delays)
  return function()
    world.slow_git(delays)
    return function()
      world.slow_git(nil)
    end
  end
end

return M
