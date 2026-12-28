-- orchestrator/review_pick: `:Review pick`, the picker over the open PRs of the Session's index (FR-010, FR-024). The
-- order is core/target's, a PR's line core/pr_line's.
--
-- Without a good index (none read yet, or the last read failed) the user asked for the PRs all the same, so a manual
-- refresh reads them. Its loud failure is the Session's to show, at ERROR every time (AD-13), never "no open PRs"; a
-- quiet one the Session keeps quiet, so it is named here.

local index_machine = require("lookout.core.index_machine")
local pr_line = require("lookout.core.pr_line")
local result = require("lookout.core.result")
local target_core = require("lookout.core.target")

local M = {}

---@class lookout.review_pick.Deps
---@field session lookout.Session
---@field picker lookout.PickerPort
---@field now fun(): integer
---@field notify lookout.NotifyFn
---@field report fun(e: lookout.Error)
---@field open fun(pr: integer)   the review of the PR chosen

---@param deps lookout.review_pick.Deps
---@return fun() pick
function M.new(deps)
  local session = deps.session

  ---The picker over a good index's PRs; one line when it lists none.
  ---@param index lookout.PrIndex
  local function offer(index)
    local list = target_core.pick_list(index)
    if list.kind == "none" then
      return deps.notify("lookout: no open PRs", vim.log.levels.INFO)
    end
    local now = deps.now()
    local entries = vim.tbl_map(function(p)
      return pr_line.whole(p, now)
    end, list.prs)
    deps.picker.pick(entries, { header = target_core.hidden_line(list.count) }, function(entry)
      if entry then
        deps.open(entry.pr.number)
      end
    end)
  end

  return function()
    local index = index_machine.good_index(session:index_state())
    if index then
      return offer(index)
    end
    session:refresh("manual", function(answer)
      if answer.ok then
        return offer(assert(index_machine.good_index(answer.value), "review: a refresh that answered ok holds a good index"))
      elseif result.split(answer.error).kind == "quiet" then
        deps.report(answer.error)
      end
    end)
  end
end

return M
