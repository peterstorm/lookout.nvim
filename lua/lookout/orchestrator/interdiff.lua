-- orchestrator/interdiff: only what changed since the last-reviewed head, on the PR's files (FR-063,
-- AS-065, AS-066, AD-20, AD-25). Draws nothing and holds no token: it answers Review, which renders and
-- checks its own tab token (stale-work exempt).
--
-- compute(pr, baseline, head, paths, cb) answers `git diff <baseline.reviewed> <head> -- <paths>` with no
-- context lines, read through objects:reads(need.pr_oids(pr, { baseline.reviewed })): a missing object
-- refetches the PR's recorded head and base plus the reviewed head once (FR-074). `rebased` is the
-- baseline's flag (reviewed:read decided it once per loaded head), so after a rebase the diff holds the
-- base branch's changes to those files and the header says so. With no paths there is nothing to diff
-- and nothing is read: an empty pathspec would diff the whole tree.

local need = require("lookout.core.object_need")
local result = require("lookout.core.result")

local M = {}

---@param objects lookout.ObjectStore
---@return lookout.Interdiff
function M.new(objects)
  local interdiff = {}

  function interdiff:compute(pr, baseline, head, paths, cb)
    if #paths == 0 then
      return cb(result.ok({ diffs = {}, rebased = baseline.rebased }))
    end
    local needed = need.pr_oids(pr, { baseline.reviewed })
    if not needed.ok then
      return cb(needed)
    end
    objects:reads(needed.value).diff(baseline.reviewed, head, paths, 0, function(diffs)
      if not diffs.ok then
        return cb(diffs)
      end
      cb(result.ok({ diffs = diffs.value, rebased = baseline.rebased }))
    end)
  end

  return interdiff
end

return M
