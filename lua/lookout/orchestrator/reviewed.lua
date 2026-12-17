-- orchestrator/reviewed: the last-reviewed head of an open PR, refs/lookout/reviewed/<n> (AD-20, AD-25).
-- Types: lookout.Reviewed, lookout.ReviewedPorts, lookout.ReviewedRef, lookout.ReviewedMove
-- (types/review.lua, CT-5).
--
--   read(pr, head)         the ref against the head a tab loaded: none, at_head, or behind{baseline}.
--                          A baseline's commit count and rebase flag are object reads, both through
--                          objects:reads(need.pr_oids(pr, { reviewed })), so FR-074's one refetch covers
--                          them; every failure is answered as is (the ObjectStore already noticed an
--                          object_missing; the caller owns the rest).
--   record(pr, head, old)  compare-and-swap update-ref from `old` (nil: the zero OID, "no ref yet").
--                          A lost CAS (another session moved the ref) answers { moved = false, now } and
--                          is no error. Any other failure is work no user action waits on: it is passed
--                          to `background` here and answered, so callers can sequence on it and never
--                          notify it again.
-- Whether a tab records at all, and once per head, is the caller's pure review_core.should_record.
--
-- Stale-work exemption (tests/matrix/stale_work_spec.lua): it draws nothing and answers callers that
-- check their own lookout.Token after the await.

local async = require("lookout.async")
local need = require("lookout.core.object_need")
local path = require("lookout.core.path")
local result = require("lookout.core.result")

local M = {}

---refs/lookout/reviewed/<n>, or a raise naming the caller's defect when `pr` is no PR number.
---@param pr integer
---@return string
local function reviewed_ref(pr)
  local n = type(pr) == "number" and path.pr_number(pr) or nil
  if not (n and n.ok) then
    error("reviewed: not a PR number: " .. vim.inspect(pr), 3)
  end
  return "refs/lookout/reviewed/" .. n.value
end

---The Baseline of a reviewed head behind the loaded one, from its two object reads.
---@param reviewed lookout.Sha
---@param commits lookout.Result<integer>
---@param ancestor lookout.Result<boolean>
---@return lookout.Result<lookout.ReviewedRef>
local function behind(reviewed, commits, ancestor)
  if not commits.ok then
    return commits
  elseif not ancestor.ok then
    return ancestor
  end
  return result.ok({ kind = "behind", baseline = { reviewed = reviewed, commits = commits.value, rebased = not ancestor.value } })
end

---@param objects lookout.ObjectStore
---@param ports lookout.ReviewedPorts
---@return lookout.Reviewed
function M.new(objects, ports)
  local git, background = ports.git, ports.background
  local reviewed = {}

  function reviewed:read(pr, head, cb)
    git.read_ref(reviewed_ref(pr), function(current)
      if not current.ok then
        return cb(current)
      end
      local at = current.value
      if at == nil then
        return cb(result.ok({ kind = "none" }))
      elseif at == head then
        return cb(result.ok({ kind = "at_head" }))
      end
      local wanted = need.pr_oids(pr, { at })
      if not wanted.ok then
        return cb(wanted)
      end
      local reads = objects:reads(wanted.value)
      async.run(function()
        local answers = async.all({
          function(answer)
            reads.rev_list_count(at, head, answer)
          end,
          function(answer)
            reads.is_ancestor(at, head, answer)
          end,
        })
        cb(behind(at, answers[1], answers[2]))
      end)
    end)
  end

  function reviewed:record(pr, head, old, cb)
    git.update_ref(reviewed_ref(pr), head, old, function(moved)
      if not moved.ok then
        background(moved.error)
      end
      cb(moved)
    end)
  end

  return reviewed
end

return M
