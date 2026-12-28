-- core/pr_line: a PR of the index in one line, wherever one is listed or peeked at: `:Review pick`, the overlay's picker
-- and its peek. Pure.

local actor = require("lookout.core.actor")
local time = require("lookout.core.time")

local M = {}

---`#<n> <title> · <author> · <updated>`
---@param pr lookout.PrSummary
---@param now integer
---@return string
function M.title(pr, now)
  return ("#%d %s · %s · %s"):format(pr.number, pr.title, actor.name(pr.author), time.ago(now, pr.updated_at))
end

---The PR as a picker lists it, with the lines it adds and deletes where the picker looks, and its preview.
---@param pr lookout.PrSummary
---@param now integer
---@param changed { additions: integer, deletions: integer }
---@param preview string[]
---@return lookout.PickerEntry
function M.entry(pr, now, changed, preview)
  return { pr = pr, text = ("%s · +%d −%d"):format(M.title(pr, now), changed.additions, changed.deletions), preview = preview }
end

---The whole PR as a picker lists it: every file's lines together, and each file's in the preview.
---@param pr lookout.PrSummary
---@param now integer
---@return lookout.PickerEntry
function M.whole(pr, now)
  local changed, preview = { additions = 0, deletions = 0 }, {}
  for _, f in ipairs(pr.files) do
    changed.additions, changed.deletions = changed.additions + f.additions, changed.deletions + f.deletions
    preview[#preview + 1] = ("+%d −%d %s"):format(f.additions, f.deletions, f.path)
  end
  return M.entry(pr, now, changed, preview)
end

return M
