-- orchestrator/branch_review: a branch review's live diff and its local notes as the content changes
-- (FR-064, AS-069, FR-107, AD-25). Draws nothing and holds no token: it answers Review, which applies
-- the changes, renders and checks its own tab token (stale-work exempt).
--
-- on_change(target, snapshot, doc, cb) answers, for the snapshot's file:
--   * diff: from the target's merge base to the buffer's lines, unsaved edits included (zero context
--     lines, as git's -U0: hunks.from_lines, AD-4). The merge-base content is the one git read, through
--     objects:reads (FR-074); it never changes for a merge base, so each (merge base, path) is read once
--     and later changes of that file read nothing. Changes made while the read is out share it and are answered in the order
--     they were made. A path the merge base lacks is added ("A"): the merge base's `show` fails and the
--     working tree's `git diff <merge base> -- <path>` reports it added; any other failed read is answered
--     as its error. The diff names the snapshot's path only: a file renamed since the merge base is
--     answered as added, as git answers a one-path diff.
--   * changes: placement.worktree_relocations' put_notes for that file, from the content last seen for it
--     (per working tree and path; kept here) to the snapshot's: each live worktree lines note whose code
--     moved, at its new range. A note whose code was rewritten or deleted gets no change (outdated, FR-053).
--
-- Viewed marks get no change. A mark names the blob the file was viewed at, and Review's file entry
-- the blob of the content now, so review_core.status_of already answers `changed` after an edit and
-- `viewed` once the content is back; a whole-file mark has no range to move.
--
-- Pure, for Review to call as a branch review opens (AS-069), with no buffer edited yet:
--   diff(path, base, lines)        the diff on_change answers for those lines

local hunks = require("lookout.core.hunks")
local need = require("lookout.core.object_need")
local placement = require("lookout.core.placement")
local result = require("lookout.core.result")

local M = {}

-- Pure: the diff ----------------------------------------------------------------------------------------

---Buffer lines as file content: a buffer always has a line, so an empty file is one empty line.
---@param lines string[]
---@return string[]
local function content(lines)
  return (#lines == 1 and lines[1] == "") and {} or lines
end

---@param path lookout.RepoPath
---@param base string[]?  the file at the merge base; nil when the merge base lacks it
---@param lines string[]  the buffer's lines
---@return lookout.FileDiff
function M.diff(path, base, lines)
  return { path = path, status = base and "M" or "A", binary = false, hunks = hunks.from_lines(base or {}, content(lines)) }
end

-- Shell -------------------------------------------------------------------------------------------------------

---@alias lookout.branch_review.Base
---| { kind: "loaded", lines: string[]? }                                   -- nil: the merge base lacks the path
---| { kind: "reading", waiting: fun(r: lookout.Result<string[]?>)[] }

---@param objects lookout.ObjectStore
---@return lookout.BranchReview
function M.new(objects)
  local branch = {}
  local bases = {} ---@type table<string, lookout.branch_review.Base>  "<merge base>\0<path>"
  local seen = {} ---@type table<string, string[]>                      "<root>\0<path>" -> lines

  ---The file at the merge base (nil: absent there), read through the ObjectStore.
  ---@param merge_base lookout.Sha
  ---@param path lookout.RepoPath
  ---@param cb fun(r: lookout.Result<string[]?>)
  local function read_base(merge_base, path, cb)
    local oids = need.oids({ merge_base })
    if not oids.ok then
      return cb(oids)
    end
    local reads = objects:reads(oids.value)
    reads.show(merge_base, path, function(shown)
      if shown.ok or shown.error.kind ~= "local_failed" then
        return cb(shown)
      end
      reads.diff(merge_base, nil, { path }, 0, function(diffed)
        for _, d in ipairs(diffed.ok and diffed.value or {}) do
          if d.path == path and d.status == "A" then
            return cb(result.ok(nil))
          end
        end
        cb(shown)
      end)
    end)
  end

  ---read_base once per (merge base, path): joined while out, kept once read, forgotten on failure.
  ---@param merge_base lookout.Sha
  ---@param path lookout.RepoPath
  ---@param cb fun(r: lookout.Result<string[]?>)
  local function base_of(merge_base, path, cb)
    local key = merge_base .. "\0" .. path
    local known = bases[key]
    if known and known.kind == "loaded" then
      return cb(result.ok(known.lines))
    elseif known then
      known.waiting[#known.waiting + 1] = cb
      return
    end
    local reading = { kind = "reading", waiting = { cb } }
    bases[key] = reading
    read_base(merge_base, path, function(r)
      bases[key] = r.ok and { kind = "loaded", lines = r.value } or nil
      for _, waiting in ipairs(reading.waiting) do
        waiting(r)
      end
    end)
  end

  function branch:on_change(target, snapshot, doc, cb)
    assert(target.kind == "branch", "branch_review.on_change needs a branch review's target")
    local path = assert(snapshot.path, "branch_review.on_change needs a buffer with a repository path")
    local now = vim.list_slice(snapshot.lines)
    local key = target.root .. "\0" .. path
    local changes = placement.worktree_relocations(doc, path, seen[key], now)
    seen[key] = now
    base_of(target.merge_base, path, function(base)
      if not base.ok then
        return cb(base)
      end
      cb(result.ok({ diff = M.diff(path, base.value, now), changes = changes }))
    end)
  end

  return branch
end

return M
