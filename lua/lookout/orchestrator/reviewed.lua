-- orchestrator/reviewed: the last-reviewed head of an open PR, its `reviewed` ref (core/refs; AD-20, AD-25).
-- Types: lookout.Reviewed, lookout.ReviewedPorts, lookout.ReviewedRef, lookout.ReviewedMove
-- (types/review.lua, CT-5).
--
--   read(pr, head)         the ref against the head a tab loaded: none, at_head, or behind{baseline}.
--                          A baseline's commit count and rebase flag are object reads, both through
--                          objects:reads(need.pr_oids(pr, { reviewed })), so FR-074's one refetch covers
--                          them; every failure, object_missing included, is answered as is, for the
--                          caller to show (Review).
--   record(pr, head, old)  compare-and-swap update-ref from `old` (nil: the zero OID, "no ref yet").
--                          A lost CAS (another session moved the ref) answers { moved = false, now } and
--                          is no error. Any other failure is work no user action waits on: it is passed
--                          to `background` here and answered, so callers can sequence on it and never
--                          notify it again.
-- Whether a tab records at all, and once per head, is the caller's pure review_core.should_record.
--
-- Both are effect flows: no tab starts them, they draw nothing, and staleness is the awaiting view flow's
-- (tests/matrix/stale_work_spec.lua). A defect in one answers its caller local_failed{op =
-- "reviewed.<read|record>"} and surfaces (async.answering).

local async = require("lookout.async")
local need = require("lookout.core.object_need")
local path = require("lookout.core.path")
local refs_core = require("lookout.core.refs")
local result = require("lookout.core.result")

local M = {}

---PR `pr`'s reviewed ref, or a raise naming the caller's defect when `pr` is no PR number.
---@param refs lookout.PrRefs
---@param pr integer
---@return string
local function reviewed_ref(refs, pr)
  local n = type(pr) == "number" and path.pr_number(pr) or nil
  if not (n and n.ok) then
    error("reviewed: not a PR number: " .. vim.inspect(pr), 3)
  end
  return refs.reviewed(n.value)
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
  local refs = refs_core.of(ports.repo)

  ---Runs `body` as an effect flow and answers `cb` with what it returns.
  ---@generic T
  ---@param op "read" | "record"
  ---@param body fun(): lookout.Result<T>
  ---@param cb lookout.Callback<T>
  local function flow(op, body, cb)
    local answer, on_error = async.answering(cb, "reviewed." .. op)
    async.effect(function()
      answer(body())
    end, on_error)
  end

  local reviewed = {}

  function reviewed:read(pr, head, cb)
    local ref = reviewed_ref(refs, pr)
    flow("read", function()
      local current = async.await(function(answer)
        git.read_ref(ref, answer)
      end)
      if not current.ok then
        return current
      end
      local at = current.value
      if at == nil then
        return result.ok({ kind = "none" })
      elseif at == head then
        return result.ok({ kind = "at_head" })
      end
      local wanted = need.pr_oids(pr, { at })
      if not wanted.ok then
        return wanted
      end
      local reads = objects:reads(wanted.value)
      local answers = async.all({
        function(answer)
          reads.rev_list_count(at, head, answer)
        end,
        function(answer)
          reads.is_ancestor(at, head, answer)
        end,
      })
      return behind(at, answers[1], answers[2])
    end, cb)
  end

  function reviewed:record(pr, head, old, cb)
    local ref = reviewed_ref(refs, pr)
    flow("record", function()
      local moved = async.await(function(answer)
        git.update_ref(ref, head, old, answer)
      end)
      if not moved.ok then
        background(moved.error)
      end
      return moved
    end, cb)
  end

  return reviewed
end

return M
