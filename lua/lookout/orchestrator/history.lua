-- orchestrator/history: blame to PR, the catch-up since the last look, and done (US9, US11; FR-060 to
-- FR-062, FR-104; AD-14, AD-22). Types: lookout.History, lookout.HistoryPorts (types/history.lua, CT-9).
-- The arithmetic is core/history's; this module loads, calls it and persists.
--
--   blame      HEAD (git.resolve_rev) blamed with the buffer's lines through objects:reads(need.oids({ head })),
--              then the commit's PRs and history_core.choose_pr on the default branch.
--   blame_commit  the commit a vim-fugitive blame buffer names (abbreviated; git.resolve_rev), its subject
--              and author from objects:reads(need.oids({ commit })).log, then its PR as blame finds one
--              (AS-075). Keyed by the blame buffer, stale as blame is.
--   catch_up   published (setup injects it as TargetsPorts.catch_up; called without `:`): from the
--              request's `from`, else refs/lookout/last-look/<branch>, else the user's pick among recent
--              merges; the first-parent log from..to (`to`: the branch's head) through
--              objects:reads(need.oids({ from })), each commit's PRs and files, at most READ_AT_ONCE commits at
--              a time (each asks GitHub, then runs several git processes), grouped by history_core.group. A
--              commit that cannot be read ends it: no further one is started, and its failure is answered.
--   done       a CAS update-ref of refs/lookout/last-look/<branch> from the value it read (AD-14).
--
-- The commit-prs cache (FR-104) keeps a commit's PRs forever, so it is given only an answer that settles
-- the branch asked about: one naming a PR merged into it. The store joins it with the list it holds
-- (history_core.join_prs), so a commit first cached for another branch is a hit from then on. GitHub
-- answers `{}` for a commit it does not know yet (not pushed) and an open PR may merge later; those are
-- asked again next time. A cache that cannot be read or written is warned about at most once per blame or
-- per catch-up (however many commits it covers) and GitHub answers; GitHub's own failure is answered.
-- blame and blame_commit share it.
--
-- Stale work (NFR-006, tests/matrix/stale_work_spec.lua): a blame (or blame_commit) is a view flow of its
-- buffer (async.view): it ends, never answered, when that buffer is left (`buf_leave`) or blamed again before
-- it completes. A catch-up is never stale: it always answers (NFR-022), also when a newer catch-up of the same
-- branch overtook it, so it and its reads of each commit are effect flows (async.effect). `last_look` and
-- `done` await nothing and always answer.
--
-- A defect surfaces on the main loop. One in a catch-up first answers its caller local_failed{ catch_up }, as
-- Targets awaits that answer; a blame's caller waits for nothing, so it is told nothing more.
--
-- The default branch (blame's PR choice) is asked of `ports.default_branch` at each blame, the lockfile
-- names (a catch-up's FileEntry.generated) read from `ports.config` at each catch-up: both stay current.
--
-- A catch-up's FileEntry is its commit against its first parent: status, old path and the additions and
-- deletions from the -U0 diff's hunks, `blob` the head-side id git's raw diff names at that path
-- (FileChange.blob, CT-2 revision 3: git's own blob id, whatever the file's line endings or bytes),
-- `generated` from the commit's check-attr mark else the lockfile names, `threads` 0 (no GitHub threads).

local async = require("lookout.async")
local generated = require("lookout.core.generated")
local history_core = require("lookout.core.history")
local need = require("lookout.core.object_need")
local refs = require("lookout.core.refs")
local result = require("lookout.core.result")

local M = {}

---How many recent merges a first catch-up offers as start points (FR-062).
local START_CHOICES = 20
---How many first-parent commits of the branch are scanned for them.
local START_SCAN = 500
---How many commits a catch-up reads at a time.
local READ_AT_ONCE = 8

---@param op string
---@param detail string
---@return lookout.Err
local function failed(op, detail)
  return result.err({ kind = "local_failed", op = op, detail = detail })
end

---Runs `flow` to its end and answers `cb` with what it returns, or with local_failed{ catch_up } when it raises.
---@generic T
---@param flow fun(): lookout.Result<T>
---@param cb lookout.Callback<T>
local function run_catch_up(flow, cb)
  local answer, on_error = async.answering(cb, "catch_up")
  async.effect(function()
    answer(flow())
  end, on_error)
end

-- Pure: a catch-up's file entries ------------------------------------------------------------------

---The commit's check-attr mark decides; with none, the lockfile names (core/generated's rule).
---@param path lookout.RepoPath
---@param marks table<lookout.RepoPath, boolean>  check_attr's answer
---@param lockfiles string[]
---@return boolean
local function is_generated(path, marks, lockfiles)
  if marks[path] ~= nil then
    return marks[path]
  end
  return generated.is_generated(path, {}, lockfiles)
end

---One FileEntry per file of `commit`'s -U0 diff, its blob taken by path from git's raw diff of the same
---commits: the two list files in their own order, and the raw diff (--find-copies) names a copy the -U0
---diff shows as an addition. A file the raw diff names no blob for, though it was not deleted, answers
---local_failed: the two diffs disagree.
---@param commit lookout.Sha
---@param diffs lookout.FileDiff[]
---@param changes lookout.FileChange[]
---@param marks table<lookout.RepoPath, boolean>
---@param lockfiles string[]
---@return lookout.Result<lookout.FileEntry[]>
local function file_entries(commit, diffs, changes, marks, lockfiles)
  local blobs = {}
  for _, c in ipairs(changes) do
    blobs[c.path] = c.blob
  end
  local entries = {}
  for i, d in ipairs(diffs) do
    local blob = d.status ~= "D" and blobs[d.path] or nil
    if d.status ~= "D" and blob == nil then
      return failed("catch_up", ("git's raw diff of %s names no blob for %s"):format(commit, d.path))
    end
    local additions, deletions = 0, 0
    for _, h in ipairs(d.hunks) do
      additions, deletions = additions + h.new_count, deletions + h.old_count
    end
    entries[i] = {
      path = d.path,
      old_path = d.old_path,
      status = d.status,
      additions = additions,
      deletions = deletions,
      blob = blob,
      generated = is_generated(d.path, marks, lockfiles),
      threads = 0,
    }
  end
  return result.ok(entries)
end

-- The History ------------------------------------------------------------------------------------------

---lookout.History and the blame of a commit vim-fugitive's blame buffer names (AS-075). Declared here,
---not in CT-9's frozen types/history.lua: only wiring/history calls it.
---@class lookout.HistoryOrchestrator : lookout.History
---@field blame_commit fun(self: lookout.HistoryOrchestrator, bufnr: integer, rev: string, cb: lookout.Callback<lookout.BlameAnswer>)   -- `rev`: the commit as the blame buffer `bufnr` shows it (abbreviated); stale as blame is, by `bufnr`

---@param objects lookout.ObjectStore
---@param ports lookout.HistoryPorts
---@return lookout.HistoryOrchestrator
function M.new(objects, ports)
  local git, gh, store = ports.git, ports.gh, ports.store
  local gens = async.Generations.new()
  local history = {}

  ---The ObjectStore's reads for objects that need `shas` (AD-22).
  ---@param shas lookout.Sha[]
  ---@return lookout.Result<lookout.ObjectReads>
  local function reads_for(shas)
    local n = need.oids(shas)
    return n.ok and result.ok(objects:reads(n.value)) or n
  end

  ---A warning shown at most once by the flow that made it (one per blame or catch-up).
  ---@return fun(e: lookout.Error)
  local function warner()
    local warned = false
    return function(e)
      if not warned then
        warned = true
        ports.notify(result.describe(e), vim.log.levels.WARN)
      end
    end
  end

  ---The PRs GitHub associates with `commit`: from the cache when it names one merged into `branch`,
  ---else from GitHub, cached when it does.
  ---@param commit lookout.Sha
  ---@param branch string
  ---@param warn fun(e: lookout.Error)
  ---@return lookout.Result<lookout.PrRef[]>
  local function prs_of(commit, branch, warn)
    local cached = async.await(function(cb)
      store.commit_prs_get(commit, cb)
    end)
    if not cached.ok then
      warn(cached.error)
    elseif cached.value and history_core.choose_pr(cached.value, branch) then
      return cached
    end
    local asked = async.await(function(cb)
      gh.commit_prs(commit, cb)
    end)
    if not (asked.ok and history_core.choose_pr(asked.value, branch)) then
      return asked
    end
    local put = async.await(function(cb)
      store.commit_prs_put(commit, asked.value, cb)
    end)
    if not put.ok then
      warn(put.error)
    end
    return asked
  end

  ---What the blame key shows for `blamed`: the PR merged into the default branch that holds its commit,
  ---else the commit itself.
  ---@param blamed lookout.BlamedCommit
  ---@return lookout.Result<lookout.BlameAnswer>
  local function answer_of(blamed)
    local default_branch = ports.default_branch()
    local prs = prs_of(blamed.commit, default_branch, warner())
    if not prs.ok then
      return prs
    end
    local pr = history_core.choose_pr(prs.value, default_branch)
    return result.ok(pr and { kind = "pr", pr = pr, commit = blamed.commit } or blamed)
  end

  ---@param snapshot lookout.BufferSnapshot
  ---@param line integer
  ---@return lookout.Result<lookout.BlameAnswer>
  local function blame_of(snapshot, line)
    if snapshot.path == nil then
      return failed("blame", ("buffer %d is not a file of the repository"):format(snapshot.bufnr))
    end
    local head = async.await(function(cb)
      git.resolve_rev("HEAD", cb)
    end)
    if not head.ok then
      return head
    end
    local reads = reads_for({ head.value })
    if not reads.ok then
      return reads
    end
    local porcelain = async.await(function(cb)
      reads.value.blame_line(head.value, snapshot.path, line, snapshot.lines, cb)
    end)
    if not porcelain.ok then
      return porcelain
    end
    local blamed = history_core.parse_blame(porcelain.value)
    if blamed == nil then
      return failed("blame", ("git blame of %s:%d answered no porcelain"):format(snapshot.path, line))
    elseif blamed.kind == "uncommitted" then
      return result.ok(blamed)
    end
    return answer_of(blamed)
  end

  ---The commit fugitive's blame names by `rev` (its abbreviation), read through need.oids({ commit }),
  ---then its PR as blame finds one.
  ---@param rev string
  ---@return lookout.Result<lookout.BlameAnswer>
  local function blame_commit_of(rev)
    local commit = async.await(function(cb)
      git.resolve_rev(rev, cb)
    end)
    if not commit.ok then
      return commit
    end
    local reads = reads_for({ commit.value })
    if not reads.ok then
      return reads
    end
    local log = async.await(function(cb)
      reads.value.log(commit.value, { max_count = 1 }, cb)
    end)
    if not log.ok then
      return log
    end
    local c = log.value[1]
    if c == nil then
      return failed("blame", ("git log of %s lists no commit"):format(commit.value))
    end
    return answer_of({ kind = "commit", commit = c.sha, summary = c.subject, git_author = c.author })
  end

  ---One commit's changes against its first parent, in diff order.
  ---@param reads lookout.ObjectReads
  ---@param commit lookout.LogCommit
  ---@return lookout.Result<lookout.FileEntry[]>
  local function files_of(reads, commit)
    local parent = commit.parents[1]
    if parent == nil then
      return failed("catch_up", commit.sha .. " has no parent to compare with")
    end
    local read = async.all({
      function(cb)
        reads.diff(parent, commit.sha, {}, 0, cb)
      end,
      function(cb)
        reads.diff_files(parent, commit.sha, cb)
      end,
    })
    local diffs, changes = read[1], read[2]
    if not diffs.ok then
      return diffs
    elseif not changes.ok then
      return changes
    elseif #diffs.value == 0 then
      return result.ok({}) -- check-attr takes no empty path list
    end
    local marks = async.await(function(cb)
      reads.check_attr(commit.sha, vim.tbl_map(function(d)
        return d.path
      end, diffs.value), cb)
    end)
    if not marks.ok then
      return marks
    end
    return file_entries(commit.sha, diffs.value, changes.value, marks.value, ports.config.generated.lockfiles)
  end

  ---One commit's PRs and files.
  ---@param reads lookout.ObjectReads
  ---@param commit lookout.LogCommit
  ---@param branch string
  ---@param warn fun(e: lookout.Error)
  ---@return lookout.Result<{ prs: lookout.PrRef[], files: lookout.FileEntry[] }>
  local function commit_parts(reads, commit, branch, warn)
    local prs = prs_of(commit.sha, branch, warn)
    if not prs.ok then
      return prs
    end
    local files = files_of(reads, commit)
    if not files.ok then
      return files
    end
    return result.ok({ prs = prs.value, files = files.value })
  end

  ---Every commit's PRs and files, in the order of `commits`, READ_AT_ONCE at a time; the first commit's
  ---failure, in that order, when one cannot be read, no further commit started.
  ---@param reads lookout.ObjectReads
  ---@param commits lookout.LogCommit[]
  ---@param branch string
  ---@return lookout.Result<{ prs: lookout.PrRef[], files: lookout.FileEntry[] }[]>
  local function parts_of(reads, commits, branch)
    local warn = warner()
    local answers, started, stopped = {}, 0, false

    ---Reads the next commit not started yet until none is left or one could not be read.
    local function reader(cb)
      run_catch_up(function()
        while started < #commits and not stopped do
          started = started + 1
          local i = started
          answers[i] = async.await(function(answer)
            run_catch_up(function()
              return commit_parts(reads, commits[i], branch, warn)
            end, answer)
          end)
          stopped = stopped or not answers[i].ok
        end
        return result.ok(nil)
      end, cb)
    end

    local readers = {}
    for i = 1, READ_AT_ONCE do
      readers[i] = reader
    end
    async.all(readers)
    local parts = {}
    for i, answer in ipairs(answers) do -- in order: every commit before a failed one was started
      if not answer.ok then
        return answer
      end
      parts[i] = answer.value
    end
    return result.ok(parts)
  end

  ---Where a catch-up of `request` up to `to` starts.
  ---@param request lookout.CatchUpRequest
  ---@param to lookout.Sha
  ---@return lookout.Result<lookout.Sha>
  local function start_of(request, to)
    if request.from then
      return result.ok(request.from)
    end
    local stored = async.await(function(cb)
      git.read_ref(refs.last_look(request.branch), cb)
    end)
    if not stored.ok or stored.value then
      return stored
    end
    local reads = reads_for({ to })
    if not reads.ok then
      return reads
    end
    local log = async.await(function(cb)
      reads.value.log(to, { first_parent = true, max_count = START_SCAN }, cb)
    end)
    if not log.ok then
      return log
    end
    local merges = history_core.recent_merges(log.value, START_CHOICES)
    if #merges == 0 then
      return failed("catch_up.start", ("%s has no merge to start a catch-up from; use :Review since <rev>"):format(request.branch))
    end
    return async.await(function(cb)
      ports.start_picker.choose(merges, function(merge)
        cb(merge and result.ok(merge.from) or failed("catch_up.start", "no start point chosen for " .. request.branch))
      end)
    end)
  end

  ---@param request lookout.CatchUpRequest
  ---@return lookout.Result<lookout.SinceLastLookTarget>
  local function catch_up_of(request)
    local to = async.await(function(cb)
      git.resolve_rev("refs/heads/" .. request.branch, cb)
    end)
    if not to.ok then
      return to
    end
    local from = start_of(request, to.value)
    if not from.ok then
      return from
    end
    local reads = reads_for({ from.value })
    if not reads.ok then
      return reads
    end
    local log = async.await(function(cb)
      reads.value.log(from.value .. ".." .. to.value, { first_parent = true }, cb)
    end)
    if not log.ok then
      return log
    end
    local parts = parts_of(reads.value, log.value, request.branch)
    if not parts.ok then
      return parts
    end
    local prs_by_commit, files_by_commit = {}, {}
    for i, commit in ipairs(log.value) do
      prs_by_commit[commit.sha], files_by_commit[commit.sha] = parts.value[i].prs, parts.value[i].files
    end
    return result.ok({
      kind = "since_last_look",
      branch = request.branch,
      from = from.value,
      to = to.value,
      groups = history_core.group(log.value, prs_by_commit, files_by_commit, request.branch),
    })
  end

  function history:blame(snapshot, line, cb)
    local token = gens:bump(snapshot.bufnr)
    async.view(token, function()
      cb(blame_of(snapshot, line))
    end, async.surface)
  end

  function history:blame_commit(bufnr, rev, cb)
    local token = gens:bump(bufnr)
    async.view(token, function()
      cb(blame_commit_of(rev))
    end, async.surface)
  end

  ---Discards the blame of `bufnr` still running (BufLeave).
  ---@param bufnr integer
  function history:buf_leave(bufnr)
    gens:drop(bufnr)
  end

  function history.catch_up(request, cb)
    run_catch_up(function()
      return catch_up_of(request)
    end, cb)
  end

  function history:last_look(branch, cb)
    git.read_ref(refs.last_look(branch), function(ref)
      if not ref.ok then
        return cb(ref)
      end
      cb(result.ok(ref.value and { kind = "at", branch = branch, sha = ref.value } or { kind = "never", branch = branch }))
    end)
  end

  function history:done(caught_up, cb)
    local ref = refs.last_look(caught_up.branch)
    git.read_ref(ref, function(current)
      if not current.ok then
        return cb(current)
      end
      git.update_ref(ref, caught_up.to, current.value, cb)
    end)
  end

  return history
end

return M
