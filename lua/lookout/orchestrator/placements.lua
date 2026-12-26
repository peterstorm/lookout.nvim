-- orchestrator/placements (AD-1; FR-021 to FR-023, FR-025, FR-026): where one review tab's stored drafts and
-- notes stand on the span it loaded, for its panel, its signs and the note copy. Declared in
-- types/placements.lua.
--
-- It decides nothing: every change is one step of core/placements_machine (LC-2), and it performs exactly
-- the effects that step names, in their order: the item drifts to read, the calls to answer, the warnings
-- to say (core/notice words them). It holds two values:
--   holder  the machine's, replaced by each step; the waiting calls are in it, as { answer = cb }
--   first   the range each working-tree note was first seen at (core/first_ranges), which outlives the spans
--
-- A read answers with the generation it was started in, so one still out when another span is loaded answers
-- for the span it was read for, and the machine drops it.
--
-- Each read is a view flow on the tab's token (async.view): one that answers after the tab closed ends there.
--
-- An answered call runs its caller's code, which may close the tab or load another span. Once it closed the
-- tab, no further caller is answered and nothing more is said. Once it loaded another span, the calls left
-- over from the replaced one are asked again, on the new one. A caller's raise is its own defect: it surfaces,
-- and the other calls and the warnings go on.

local async = require("lookout.async")
local drift = require("lookout.core.drift")
local first_ranges = require("lookout.core.first_ranges")
local machine = require("lookout.core.placements_machine")
local notice = require("lookout.core.notice")
local renames = require("lookout.core.renames")
local result = require("lookout.core.result")

local WARN = vim.log.levels.WARN

---What this module passes the machine as a call's lookout.placements.Caller.
---@class lookout.placements.Asker : lookout.placements.Caller
---@field answer fun(p: lookout.PlacedItems)

local M = {}
---@cast M lookout.PlacementsModule

---@param deps lookout.PlacementsDeps
---@return lookout.Placements
function M.new(deps)
  local holder = machine.EMPTY
  local first = first_ranges.EMPTY

  ---@return lookout.ReviewDoc
  local function doc()
    return assert(deps.state:loaded(), "placements need the tab's review document loaded").doc
  end

  local function remember()
    first = first_ranges.capture(first, doc())
  end

  ---The generation of the span now loaded; 0 before the first.
  ---@return integer
  local function generation()
    return holder.kind == "loaded" and holder.generation or 0
  end

  ---Performs `plan`, inside a flow: its key's item drift, from the versions of the file it names. The first
  ---read that fails is its answer.
  ---@param plan lookout.placements.ReadPlan
  ---@return lookout.Result<lookout.Drift>
  local function read(plan)
    local key, reads = plan.key, deps.objects:reads(plan.need)

    ---The file's lines at `commit`, which has it at key.path.
    ---@param commit lookout.Sha
    ---@return lookout.Result<string[]>
    local function lines_at(commit)
      return async.await(function(cb)
        reads.show(commit, key.path, cb)
      end)
    end

    ---The file's lines at `base`, which `head`'s changes run from.
    ---@param base lookout.Sha
    ---@param head lookout.Sha
    ---@return lookout.Result<string[]>
    local function base_lines(base, head)
      local changes = async.await(function(cb)
        reads.diff_files(base, head, cb)
      end)
      if not changes.ok then
        return changes
      end
      return async.await(function(cb)
        reads.show(base, renames.base_path(changes.value, key.path), cb)
      end)
    end

    ---@param old string[]
    ---@param new lookout.Result<string[]>
    ---@return lookout.Result<lookout.Drift>
    local function drift_to(old, new)
      return new.ok and result.ok(drift.compute(old, new.value)) or new
    end

    if plan.kind == "show" then
      local old = lines_at(key.commit)
      return old.ok and drift_to(old.value, lines_at(plan.to)) or old
    end
    local base = async.await(function(cb)
      reads.merge_base(plan.base_oid, key.commit, cb)
    end)
    if not base.ok then
      return base
    end
    local old = base_lines(base.value, key.commit)
    return old.ok and drift_to(old.value, base_lines(plan.to, plan.head)) or old
  end

  local take ---@type fun(e: lookout.placements.Event)

  ---Starts `plan`'s read, which answers the machine for the span of generation `started_in`.
  ---@param plan lookout.placements.ReadPlan
  ---@param started_in integer
  local function start(plan, started_in)
    async.view(deps.token, function()
      local r = read(plan)
      take({ kind = "answer", generation = started_in, key = plan.key, result = r, doc = doc() })
    end, async.surface)
  end

  ---Steps the machine with `e` and performs the step's effects; nothing once the tab closed.
  function take(e)
    if not deps.token() then
      return
    end
    local step = machine.transition(holder, e)
    if not step.ok then
      error(("placements: illegal step, %s while %s"):format(step.illegal.event, step.illegal.from))
    end
    holder = step.holder
    local at = step.holder
    if step.stale or at.kind == "unloaded" then
      return -- neither has effects
    end
    for _, plan in ipairs(step.effects.start) do
      start(plan, at.generation)
    end
    for _, caller in ipairs(step.effects.ready) do
      if not deps.token() then
        return
      elseif generation() == at.generation then
        local asker = caller --[[@as lookout.placements.Asker]]
        local placed = machine.placed(at, doc(), first, deps.content_of)
        xpcall(function()
          asker.answer(placed)
        end, function(raised)
          async.surface(debug.traceback(tostring(raised), 2))
        end)
      else
        take({ kind = "ask", doc = doc(), caller = caller })
      end
    end
    for _, w in ipairs(step.effects.warn) do
      if deps.token() and generation() == at.generation then
        deps.notify(notice.unreadable_items(w), WARN)
      end
    end
  end

  ---@type lookout.Placements
  return {
    loaded = function(_, span)
      remember()
      take({ kind = "load", span = span, doc = doc() })
    end,
    placed = function(_, cb)
      remember()
      local caller = { answer = cb } ---@type lookout.placements.Asker
      take({ kind = "ask", doc = doc(), caller = caller })
    end,
    remember = remember,
    forget_unreadable = function()
      take({ kind = "forget_unreadable" })
    end,
  }
end

return M
