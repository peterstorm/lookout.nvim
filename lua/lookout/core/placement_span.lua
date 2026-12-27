-- core/placement_span: the span a tab's items are placed against, the one rule for what each item needs on
-- it, and the item-drift reads a document needs (AD-1, FR-022, FR-024, FR-025). Pure: a read is planned as
-- data, never started.
--
--   of             the PlacementSpan of a review span and its PR; the only place one is built
--   need_for       what placing one draft or note takes. Planning (reads_needed), placing and warning
--                  (core/placements_machine) all go through it, so they cannot disagree on an item
--   reads_needed   how each item drift the document needs is read, one plan per key
--
-- A LEFT line is counted in the base its commit was diffed against, so its drift runs from that merge base
-- to the span's base, in each at the path that base has the file at (core/renames). Only a PR has a base to
-- find it with: on a commits span the read is refused.

local object_need = require("lookout.core.object_need")
local result = require("lookout.core.result")

local M = {}

---@param op string
---@param detail string
---@return lookout.err.LocalFailed
local function local_failed(op, detail)
  return { kind = "local_failed", op = op, detail = detail }
end

---@param s lookout.review.Span
---@param pr lookout.PrCore?  the review's PR, when it is of one
---@return lookout.Result<lookout.PlacementSpan>
function M.of(s, pr)
  if s.head and s.root then
    return result.err(local_failed("placements.span", "a review span has both a head and a working tree"))
  elseif s.root then
    return result.ok({ kind = "worktree", base = s.base, root = s.root })
  elseif not s.head then
    return result.err(local_failed("placements.span", "a review span has neither a head nor a working tree"))
  elseif pr then
    return result.ok({ kind = "pr", base = s.base, head = s.head, pr = { number = pr.number, base_oid = pr.base_oid } })
  end
  return result.ok({ kind = "commits", base = s.base, head = s.head })
end

---The only constructor of a Key.
---@param side lookout.Side
---@param commit lookout.Sha
---@param path lookout.RepoPath
---@return lookout.placements.Key
local function key_of(side, commit, path)
  return { side = side, commit = commit, path = path }
end

---What a line item written at `commit` needs.
---@param span lookout.PlacementSpan
---@param side lookout.Side
---@param commit lookout.Sha
---@param path lookout.RepoPath
---@return lookout.placements.ItemNeed
local function line_need(span, side, commit, path)
  if span.kind == "worktree" then
    return { kind = "unplaceable" }
  elseif commit == span.head then
    return { kind = "head" }
  end
  return { kind = "keyed", key = key_of(side, commit, path) }
end

---@param span lookout.PlacementSpan
---@param item lookout.Draft | lookout.Note
---@return lookout.placements.ItemNeed
function M.need_for(span, item)
  if item.kind == "file" then
    return { kind = "file" }
  elseif item.kind ~= "lines" then
    return line_need(span, item.side, item.commit, item.path)
  elseif item.rev.kind == "worktree" then
    return { kind = "worktree_note" }
  end
  return line_need(span, "RIGHT", item.rev.sha, item.path) -- a note is on the head's file
end

---@param span lookout.placements.HeadSpan
---@param key lookout.placements.Key
---@return lookout.placements.Plan
local function plan_for(span, key)
  local pr = span.kind == "pr" and span.pr or nil
  local need = pr and object_need.pr_oids(pr.number, { key.commit }) or object_need.oids({ key.commit, span.head })
  if not need.ok then
    return { kind = "refused", key = key, error = need.error }
  elseif key.side == "RIGHT" then
    return { kind = "show", key = key, to = span.head, need = need.value }
  elseif pr then
    return { kind = "merge_base", key = key, base_oid = pr.base_oid, to = span.base, head = span.head, need = need.value }
  end
  local detail = ("a LEFT-side line at %s has no PR base"):format(key.commit)
  return { kind = "refused", key = key, error = local_failed("review.drift", detail) }
end

---One plan per distinct key the live items need, in document order: drafts by id, then notes by id.
---@param span lookout.PlacementSpan
---@param doc lookout.ReviewDoc
---@return lookout.placements.Plan[]
function M.reads_needed(span, doc)
  if span.kind == "worktree" then
    return {}
  end
  local plans, planned = {}, {}
  for _, section in ipairs({ doc.drafts, doc.notes }) do
    for _, item in vim.spairs(section) do
      local need = not item.deleted and M.need_for(span, item.value) or nil
      if need and need.kind == "keyed" then
        local id = table.concat({ need.key.side, need.key.commit, need.key.path }, "\0")
        if not planned[id] then
          planned[id] = true
          plans[#plans + 1] = plan_for(span --[[@as lookout.placements.HeadSpan]], need.key)
        end
      end
    end
  end
  return plans
end

return M
