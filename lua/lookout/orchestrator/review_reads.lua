-- orchestrator/review_reads: what a review tab reads of its target, by the span it lies on (core/review_span). Review
-- calls these in its own flows: each awaits, answers a Result, and draws and says nothing. Every object read goes
-- through objects:reads(span.need), so a missing object is fetched once (FR-074).
--
--   span(target)              the whole target's. A PR's starts at the merge base, which git is asked for.
--   target(target, span)      its files with their diffs and generated flags, and the commits up to its last one.
--   commit(whole, sha, pr)    the narrowed view of one of those commits: its own diff from its first parent.
--   since(pr, reviewed, paths) the interdiff's view (FR-063): only what changed since the reviewed head, on the PR's
--                             files. A renamed file is asked for by its new path alone, so git reports it as added.
--                             Without a path nothing is read: an empty pathspec would diff the whole tree.
--   lines(span, entry, content_of)  a file's base and head lines, read in parallel.
--   edit(target, whole, snap, doc)  a branch review's file as an edit left it, and what the edit moves (FR-064).
--
-- A branch review covers merge base..what I have now (AS-069): a file loaded in a buffer is its lines, unsaved edits
-- included, else the file on disk, and a tracked file changed only in a buffer is listed too; a binary file's blob is
-- its bytes on disk hashed. The rule is core/review's (worktree_*); here are its reads. The loaded buffers are listed
-- here (nvim_list_bufs): the snapshot port answers for one buffer.
--
-- Files are read whole or not at all: a path of a branch review counts as absent at the merge base only when git says
-- so, never because reading it failed.

local async = require("lookout.async")
local content = require("lookout.core.content")
local hunks = require("lookout.core.hunks")
local need = require("lookout.core.object_need")
local result = require("lookout.core.result")
local review_core = require("lookout.core.review")
local review_files = require("lookout.core.review_files")
local review_span = require("lookout.core.review_span")
local target_core = require("lookout.core.target")

local M = {}

---@class lookout.review_reads.Deps
---@field objects lookout.ObjectStore
---@field branch lookout.BranchReview
---@field git lookout.LocalGitPort
---@field read_file fun(abs: string, cb: lookout.Callback<string>)
---@field snapshot fun(root: string, bufnr: integer): lookout.BufferSnapshot?
---@field lockfiles string[]   generated unless check-attr says otherwise

---What a view shows: its diffs (nil: the target's own), and its files, given the target's as they are when the view
---is entered. A read says how they follow and never looks itself: by its answer the target may be another's, or
---an edit may have changed it.
---@class lookout.review_reads.Listing
---@field own { span: lookout.ReviewSpan, diffs: table<lookout.RepoPath, lookout.FileDiff> }?
---@field files fun(whole: lookout.review_loaded.Whole): lookout.FileEntry[]

---@class lookout.review_reads.WorktreeFiles
---@field changes lookout.FileChange[]
---@field blobs table<lookout.RepoPath, lookout.Sha>
---@field contents table<lookout.RepoPath, string[]>
---@field diffs table<lookout.RepoPath, lookout.FileDiff>

---What an edit leaves: its file, and the notes and marks to store at the lines it moved them to.
---@class lookout.review_reads.Edited
---@field edit lookout.review_loaded.Edit
---@field changes lookout.DocChange[]

---@class lookout.review_reads.Reads
---@field span fun(target: lookout.ReviewTarget): lookout.Result<lookout.ReviewSpan>
---@field target fun(target: lookout.ReviewTarget, span: lookout.ReviewSpan): lookout.Result<lookout.review_loaded.Whole>
---@field commit fun(whole: lookout.review_loaded.Whole, sha: lookout.Sha, pr: lookout.PrCore?): lookout.Result<lookout.review_reads.Listing>
---@field since fun(pr: lookout.PrCore, reviewed: lookout.Sha, paths: lookout.RepoPath[]): lookout.Result<lookout.review_reads.Listing>
---@field lines fun(span: lookout.ReviewSpan, entry: lookout.FileEntry, content_of: fun(path: lookout.RepoPath): string[]?): lookout.Result<{ base: string[], head: string[] }>
---@field edit fun(target: lookout.BranchTarget, whole: lookout.review_loaded.Whole, snap: lookout.BufferSnapshot, doc: lookout.ReviewDoc): lookout.Result<lookout.review_reads.Edited>

---@param deps lookout.review_reads.Deps
---@return lookout.review_reads.Reads
function M.new(deps)
  local objects = deps.objects

  -- A working tree's files (AS-069) ---------------------------------------------------------------------------

  ---The lines of every buffer loaded from a file under `root`, unsaved edits included, by path.
  ---@param root string
  ---@return table<lookout.RepoPath, string[]>
  local function loaded_lines(root)
    local out = {}
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      local snap = deps.snapshot(root, bufnr)
      if snap and snap.path then
        out[snap.path] = snap.lines
      end
    end
    return out
  end

  ---The candidates' lines at the merge base, by path; none for a path it lacks. A loaded buffer git does not
  ---report is often a file it does not track, which the merge base lacks; but git fails a read of a path
  ---that is absent as it fails any other. So git is then asked which of the failed paths are there, and a
  ---failure is an absence only for one that is not. When that cannot be read either, its failure is the
  ---answer: the first ones may be no more than absences. An added file is not read.
  ---@param span lookout.WorktreeReviewSpan
  ---@param candidates lookout.review.WorktreeCandidate[]
  ---@return lookout.Result<table<lookout.RepoPath, string[]>>
  local function base_lines(span, candidates)
    local reads = objects:reads(span.need)
    local shown = async.all(vim.tbl_map(function(candidate)
      local c = candidate.change
      return function(cb)
        if c.status == "A" then
          return cb(result.ok(nil))
        end
        reads.show(span.base, c.previous_path or c.path, cb)
      end
    end, candidates))
    local lines, failed = {}, {}
    for i, candidate in ipairs(candidates) do
      local got, path = shown[i], candidate.change.path
      if got.ok then
        lines[path] = got.value
      elseif candidate.kind == "unreported" and got.error.kind == "local_failed" then
        failed[path] = got
      else
        return got
      end
    end
    if next(failed) then
      local there = async.await(function(cb)
        reads.diff(review_span.empty_tree(span.base), span.base, vim.tbl_keys(failed), 0, cb)
      end)
      if not there.ok then
        return there
      end
      for _, d in ipairs(there.value) do
        if failed[d.path] then
          return failed[d.path]
        end
      end
    end
    return result.ok(lines)
  end

  ---The blob of a working-tree file as I have it now: its content hashed, or a binary file's bytes on disk.
  ---@param root string
  ---@param path lookout.RepoPath
  ---@param kind string   "file" or "binary"
  ---@param lines string[]
  ---@param cb lookout.Callback<lookout.Sha>
  local function hash_now(root, path, kind, lines, cb)
    if kind == "file" then
      return deps.git.hash_object(content.text(lines), cb)
    end
    deps.read_file(root .. "/" .. path, function(bytes)
      if not bytes.ok then
        return cb(bytes)
      end
      deps.git.hash_object(bytes.value, cb)
    end)
  end

  ---Each present working-tree file as I have it now, with its blob and its diff.
  ---@param span lookout.WorktreeReviewSpan
  ---@param changes lookout.FileChange[]   git's, from the files on disk
  ---@param diffs table<lookout.RepoPath, lookout.FileDiff>   git's, from the files on disk
  ---@return lookout.Result<lookout.review_reads.WorktreeFiles>
  local function worktree_files(span, changes, diffs)
    local root = span.root
    local loaded = loaded_lines(root)
    local candidates = review_core.worktree_candidates(changes, vim.tbl_keys(loaded))
    local bases = base_lines(span, candidates)
    if not bases.ok then
      return bases
    end
    local got = async.all(vim.tbl_map(function(candidate)
      local path = candidate.change.path
      local base, lines = bases.value[path], loaded[path]
      local file = review_core.worktree_file({
        candidate = candidate,
        base = base,
        disk_diff = diffs[path],
        buffer = lines and {
          lines = lines,
          diff = function()
            return hunks.buffer_diff(path, base, lines)
          end,
        },
      })
      return function(cb)
        if file.kind == "skip" then
          return cb(result.ok(file))
        end
        hash_now(root, path, file.kind, file.content, function(blob)
          cb(blob.ok and result.ok(vim.tbl_extend("force", file, { blob = blob.value })) or blob)
        end)
      end
    end, candidates))
    local failed = result.first_failure(got)
    if failed then
      return failed
    end
    local files = vim.tbl_map(function(file)
      return file.value
    end, got)
    return result.ok(review_core.worktree_merge(changes, diffs, files))
  end

  -- Files -----------------------------------------------------------------------------------------------------

  ---The span's files, and (with `log_head`) the commits up to it. A working tree's files are read as I have them
  ---now before check-attr, which marks every one listed.
  ---@param span lookout.ReviewSpan
  ---@param log_head lookout.Sha?
  ---@return lookout.Result<lookout.review_loaded.Whole>
  local function files_of(span, log_head)
    local reads = objects:reads(span.need)
    local got = async.all({
      function(cb)
        reads.diff_files(span.base, span.head, cb)
      end,
      function(cb)
        reads.diff(span.base, span.head, {}, 0, cb)
      end,
      function(cb)
        if not log_head then
          return cb(result.ok({}))
        end
        reads.log(span.base .. ".." .. log_head, {}, cb)
      end,
    })
    local failed = result.first_failure(got)
    if failed then
      return failed
    end
    local changes, diffs = got[1].value, review_files.by_path(got[2].value)
    local blobs, contents = {}, {}
    if span.kind == "worktree" then
      local now = worktree_files(span, changes, diffs)
      if not now.ok then
        return now
      end
      local merged = now.value ---@type lookout.review_reads.WorktreeFiles
      changes, blobs, contents, diffs = merged.changes, merged.blobs, merged.contents, merged.diffs
    end
    local paths = vim.tbl_map(function(c)
      return c.path
    end, changes)
    local attrs = {}
    if #paths > 0 then
      local marked = async.await(function(cb)
        reads.check_attr(span.head or span.base, paths, cb)
      end)
      if not marked.ok then
        return marked
      end
      attrs = marked.value
    end
    return result.ok({
      span = span,
      files = review_files.entries(changes, diffs, attrs, deps.lockfiles, blobs),
      diffs = diffs,
      contents = contents,
      commits = vim.fn.reverse(got[3].value),
    })
  end

  local reads_of = {}

  function reads_of.span(target)
    local pr = target.pr
    if not pr then
      ---@cast target lookout.CommitTarget|lookout.SinceLastLookTarget|lookout.BranchTarget
      return review_span.of_target(target)
    end
    local base = async.await(function(cb)
      objects:reads(need.pr(pr.number)).merge_base(pr.base_oid, pr.head_oid, cb)
    end)
    return base.ok and result.ok(review_span.of_pr(pr, base.value)) or base
  end

  function reads_of.target(target, span)
    return files_of(span, target.kind ~= "commit" and target_core.tip(target) or nil)
  end

  function reads_of.commit(whole, sha, pr)
    local listed = vim.iter(whole.commits):find(function(c)
      return c.sha == sha
    end)
    local span = review_span.of_commit(sha, listed and listed.parents[1], pr)
    if not span.ok then
      return span
    end
    local got = files_of(span.value, nil)
    if not got.ok then
      return got
    end
    local of_commit = got.value ---@type lookout.review_loaded.Whole
    return result.ok({
      own = { span = span.value, diffs = of_commit.diffs },
      files = function(now)
        return review_core.at_head(of_commit.files, now.files)
      end,
    })
  end

  function reads_of.since(pr, reviewed, paths)
    local span = review_span.of_reviewed(pr, reviewed)
    if not span.ok then
      return span
    end
    local s = span.value ---@type lookout.CommitsReviewSpan
    local got = #paths == 0 and result.ok({}) or async.await(function(cb)
      objects:reads(s.need).diff(s.base, s.head, paths, 0, cb)
    end)
    if not got.ok then
      return got
    end
    local diffs = review_files.by_path(got.value)
    return result.ok({
      own = { span = s, diffs = diffs },
      files = function(now)
        return review_files.changed_since(now.files, diffs)
      end,
    })
  end

  function reads_of.lines(span, entry, content_of)
    local reads = objects:reads(span.need)
    local function none(cb)
      cb(result.ok({}))
    end
    local function show(rev, path)
      return function(cb)
        reads.show(rev, path, cb)
      end
    end
    local deleted = entry.status == "D"
    local got = async.all({
      entry.status == "A" and none or show(span.base, entry.old_path or entry.path),
      (deleted or span.kind == "worktree") and none or show(span.head, entry.path),
    })
    local failed = result.first_failure(got)
    if failed then
      return failed
    end
    -- asked for once the base is read: an edit taken meanwhile counts
    local now = span.kind == "worktree" and not deleted and content_of(entry.path)
    return result.ok({ base = got[1].value, head = now or got[2].value })
  end

  ---BranchReview's diff and relocations and the edited content's blob, read in parallel. A binary file's buffer lines
  ---are not its content: its bytes on disk are hashed again, and nothing else changes.
  function reads_of.edit(target, whole, snap, doc)
    local path = assert(snap.path, "review_reads: an edit is of a file of the working tree")
    local was, known, entry = whole.diffs[path], whole.contents[path], review_files.find(whole.files, path)
    local file = was and was.binary and { kind = "binary", content = known }
      or { kind = "file", content = content.of_buffer(snap.lines, known) }
    local got = async.all({
      function(cb)
        if file.kind == "binary" then
          return cb(result.ok({ diff = was, changes = {} }))
        end
        local edit = { path = path, base_path = entry and entry.old_path or path, was = known, now = snap.lines }
        deps.branch:on_change(target, edit, doc, cb)
      end,
      function(cb)
        hash_now(target.root, path, file.kind, file.content, cb)
      end,
    })
    local failed = result.first_failure(got)
    if failed then
      return failed
    end
    local changed = got[1].value ---@type { diff: lookout.FileDiff, changes: lookout.DocChange[] }
    local additions, deletions = review_files.counts(changed.diff)
    return result.ok({
      edit = {
        path = path,
        diff = changed.diff,
        content = file.content,
        entry = { additions = additions, deletions = deletions, blob = got[2].value },
      },
      changes = changed.changes,
    })
  end

  return reads_of
end

return M
