-- orchestrator/comments_reads: the lines a comment is written on or placed at, read from the ObjectStore. Comments and
-- its submission call these in their own flows: each awaits, answers a Result, and draws and says nothing.
--
--   file_lines(origin, side, path)  the lines a new comment on `side` of `path` counts, at the commit `origin` names: a
--                                   PR's RIGHT side at its pushed head; its LEFT side at the merge base GitHub diffs
--                                   against, where a file the PR renamed or copied is at its old path; a note's commit.
--   placeable_of(pr)                the lines GitHub can place an inline comment on: the PR's -U3 diff from there.

local async = require("lookout.async")
local need = require("lookout.core.object_need")
local renames = require("lookout.core.renames")
local result = require("lookout.core.result")
local submit = require("lookout.core.submit")

local M = {}

---@class lookout.comments_reads.Reads
---@field file_lines fun(origin: lookout.CommentOrigin, side: lookout.Side, path: lookout.RepoPath): lookout.Result<string[]>   `origin`: not the working tree
---@field placeable_of fun(pr: lookout.PrCore): lookout.Result<lookout.submit.Placeable>

---@param objects lookout.ObjectStore
---@return lookout.comments_reads.Reads
function M.new(objects)
  ---The merge base GitHub diffs a PR's head against.
  ---@param reads lookout.ObjectReads
  ---@param pr lookout.PrCore
  ---@return lookout.Result<lookout.Sha>
  local function merge_base_of(reads, pr)
    return async.await(function(cb)
      reads.merge_base(pr.base_oid, pr.head_oid, cb)
    end)
  end

  ---@param reads lookout.ObjectReads
  ---@param rev lookout.Sha
  ---@param path lookout.RepoPath
  ---@return lookout.Result<string[]>
  local function show(reads, rev, path)
    return async.await(function(cb)
      reads.show(rev, path, cb)
    end)
  end

  local reads_of = {}

  function reads_of.file_lines(origin, side, path)
    if origin.kind == "note" then
      local wanted = need.oids({ origin.rev.sha })
      return wanted.ok and show(objects:reads(wanted.value), origin.rev.sha, path) or wanted
    end
    local pr = origin.pr
    local reads = objects:reads(need.pr(pr.number))
    if side == "RIGHT" then
      return show(reads, pr.head_oid, path)
    end
    local base = merge_base_of(reads, pr)
    if not base.ok then
      return base
    end
    local changes = async.await(function(cb)
      reads.diff_files(base.value, pr.head_oid, cb)
    end)
    return changes.ok and show(reads, base.value, renames.base_path(changes.value, path)) or changes
  end

  function reads_of.placeable_of(pr)
    local reads = objects:reads(need.pr(pr.number))
    local base = merge_base_of(reads, pr)
    if not base.ok then
      return base
    end
    local files = async.await(function(cb)
      reads.diff(base.value, pr.head_oid, {}, 3, cb)
    end)
    return files.ok and result.ok(submit.placeable(files.value)) or files
  end

  return reads_of
end

return M
