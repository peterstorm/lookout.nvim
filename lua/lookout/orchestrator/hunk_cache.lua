-- orchestrator/hunk_cache: the overlay's PR hunks (AD-1, AD-14, AD-22; FR-001, FR-074, NFR-002). Types:
-- lookout.HunkCache, lookout.PrHunks (types/overlay.lua, CT-2).
--
-- hunks(pr, path, cb) answers one PR's hunks in one file between merge-base(HEAD, PR head) and the PR
-- head: the merge base, the zero-context diff of the path (with the path the PR renamed it from, so git
-- pairs the two) and the file's lines at the merge base, where drift runs from. A path the PR's list does
-- not name on its head may be one the PR renamed away (GitHub names a renamed file by its new path only,
-- AS-008): git's rename detection over the PR (diff_files, merge base to PR head) names its new path, and
-- the old path at the merge base is diffed against the new one at the head. A file the PR adds, or a
-- binary one, has no base lines; a path the diff does not name answers a FileDiff without hunks. Every
-- read goes through session:objects():reads(need.pr(n)), so a missing commit is refetched once (FR-074);
-- a failure, object_missing included, is answered as the read answered it, for the caller to show (the
-- Overlay), and nothing failed is kept.
--
-- HEAD is the one session:facts() names, which each refresh reads again. Answers are kept by (HEAD, PR
-- head, path), the rename detection by (HEAD, PR head), base lines by (merge base, path), so PRs sharing
-- a merge base read the file once. Calls for a key in flight join it. A hit answers before hunks
-- returns (NFR-002: no process); a miss answers after its reads, outside a fast event. What is kept
-- belongs to one HEAD: a call naming another HEAD starts afresh, which bounds the cache by the PR heads
-- and paths asked about since HEAD last moved.
--
-- Each computation of a kept answer is an effect flow: no tab starts it, it draws nothing, and staleness is
-- the awaiting view flow's (tests/matrix/stale_work_spec.lua). A defect in one answers every caller that
-- joined it local_failed{op = "hunks"} and surfaces (async.answering); nothing stays in flight, so the next
-- call reads again. A caller that raises on its answer surfaces too, and keeps no other from its answer.

local async = require("lookout.async")
local need = require("lookout.core.object_need")
local result = require("lookout.core.result")

local M = {}

-- Pure ----------------------------------------------------------------------------------------------

---The paths to diff for a `path` the PR's list names on its head: the path, and the one the PR renamed
---it from; nil when the list does not name it there.
---@param pr lookout.PrSummary
---@param path lookout.RepoPath
---@return lookout.RepoPath[]?
local function listed_paths(pr, path)
  local file = vim.iter(pr.files):find(function(f)
    return f.path == path
  end)
  return file and { path, file.previous_path }
end

---The paths to diff for `path` by git's changes over the PR: the head path it was renamed to and the
---path, or the path alone when the PR did not rename it away.
---@param changes lookout.FileChange[]
---@param path lookout.RepoPath
---@return lookout.RepoPath[]
local function renamed_paths(changes, path)
  local moved = vim.iter(changes):find(function(c)
    return c.status == "R" and c.previous_path == path
  end)
  return moved and { moved.path, path } or { path }
end

---The diff's record of `path`, or one without hunks when the PR leaves it as the merge base has it.
---@param diffs lookout.FileDiff[]
---@param path lookout.RepoPath
---@return lookout.FileDiff
local function file_diff(diffs, path)
  return vim.iter(diffs):find(function(d)
    return d.path == path
  end) or { path = path, status = "M", binary = false, hunks = {} }
end

---Where the merge base holds the file's text: its old path, or nil when it has none to drift from.
---@param file lookout.FileDiff
---@return lookout.RepoPath?
local function base_path(file)
  if file.binary or file.status == "A" then
    return nil
  end
  return file.old_path or file.path
end

-- Shell ---------------------------------------------------------------------------------------------

---Answers `cb` with the kept value of `key`, or with what `compute`, run inside a flow, returns.
---@alias lookout.hunk_cache.Memo<T> fun(key: string, compute: (fun(): lookout.Result<T>), cb: lookout.Callback<T>)

---What the memos answer (the payloads of lookout.hunk_cache.Memos): a function's generic does not reach the
---types of its locals, so memo's tables name these.
---@alias lookout.hunk_cache.Value lookout.PrHunks | lookout.FileChange[] | string[]

---Answers by key, each computed once at a time: a call for a key in flight joins it, an ok answer is
---kept and answered at once after, a failure is answered and forgotten.
---@generic T
---@return lookout.hunk_cache.Memo<T>
local function memo()
  local kept = {} ---@type table<string, lookout.Ok<lookout.hunk_cache.Value>>
  local waiting = {} ---@type table<string, lookout.Callback<lookout.hunk_cache.Value>[]>
  return function(key, compute, cb)
    if kept[key] then
      return cb(kept[key])
    elseif waiting[key] then
      table.insert(waiting[key], cb)
      return
    end
    waiting[key] = { cb }
    local answer, on_error = async.answering(function(r)
      local cbs = waiting[key]
      waiting[key] = nil
      if r.ok then
        kept[key] = r
      end
      for _, waiter in ipairs(cbs) do
        local good, raised = xpcall(waiter, debug.traceback, r)
        if not good then
          async.surface(tostring(raised))
        end
      end
    end, "hunks")
    async.effect(function()
      answer(compute())
    end, on_error)
  end
end

---What one HEAD keeps: answers by (PR head, path), rename detections by PR head, base lines by
---(merge base, path).
---@class lookout.hunk_cache.Memos
---@field hunks lookout.hunk_cache.Memo<lookout.PrHunks>
---@field renames lookout.hunk_cache.Memo<lookout.FileChange[]>
---@field lines lookout.hunk_cache.Memo<string[]>

---@param session lookout.Session
---@return lookout.HunkCache
function M.new(session)
  local head ---@type lookout.Sha?  the HEAD `memos` belongs to
  local memos ---@type lookout.hunk_cache.Memos

  ---The memos of `oid`'s HEAD, started afresh when HEAD moved.
  ---@param oid lookout.Sha
  ---@return lookout.hunk_cache.Memos
  local function at_head(oid)
    if oid ~= head then
      head, memos = oid, { hunks = memo(), renames = memo(), lines = memo() }
    end
    return memos
  end

  ---Inside a flow: the PrHunks of `pr` in `path` above `from` (HEAD).
  ---@param pr lookout.PrSummary
  ---@param path lookout.RepoPath
  ---@param from lookout.Sha
  ---@param kept lookout.hunk_cache.Memos  `from`'s
  ---@return lookout.Result<lookout.PrHunks>
  local function read(pr, path, from, kept)
    local reads = session:objects():reads(need.pr(pr.number))
    local base = async.await(function(answer)
      reads.merge_base(from, pr.head_oid, answer)
    end)
    if not base.ok then
      return base
    end
    local paths = listed_paths(pr, path)
    if not paths then
      local changes = async.await(function(answer)
        kept.renames(pr.head_oid, function()
          return async.await(function(got)
            reads.diff_files(base.value, pr.head_oid, got)
          end)
        end, answer)
      end)
      if not changes.ok then
        return changes
      end
      paths = renamed_paths(changes.value, path)
    end
    local diffs = async.await(function(answer)
      reads.diff(base.value, pr.head_oid, paths, 0, answer)
    end)
    if not diffs.ok then
      return diffs
    end
    local file = file_diff(diffs.value, paths[1])
    local at = base_path(file)
    local base_lines = at == nil and result.ok({}) or async.await(function(answer)
      kept.lines(base.value .. ":" .. at, function()
        return async.await(function(got)
          reads.show(base.value, at, got)
        end)
      end, answer)
    end)
    if not base_lines.ok then
      return base_lines
    end
    return result.ok({ merge_base = base.value, diff = file, base_lines = base_lines.value })
  end

  local cache = {}

  function cache:hunks(pr, path, cb)
    local current = session:facts().head
    if current.kind == "unborn" then
      return cb(result.err({ kind = "local_failed", op = "hunks", detail = "HEAD is on " .. current.name .. ", which has no commit yet" }))
    end
    local kept = at_head(current.oid)
    kept.hunks(pr.head_oid .. ":" .. path, function()
      return read(pr, path, current.oid, kept)
    end, cb)
  end

  return cache
end

return M
