-- orchestrator/object_store: every git object read and fetch of one Session (AD-22, AD-23, AD-14).
-- The only holder of the full lookout.GitPort. Types: lookout.ObjectStore and lookout.ObjectStorePorts
-- (types/overlay.lua, CT-2).
--
-- Owner of the object-refetch rule (FR-074, tests/matrix/object_refetch_spec.lua): a read through
-- `read_objects` (every method of `reads(need)`) that answers object_missing refetches once, in one
-- git fetch of the need's set (the PR's recorded head and base to its pr and base refs, each OID to its commit
-- ref; core/refs), then re-runs the read once. A second miss, a failed refetch, or a need with
-- nothing to fetch (it names a PR with nothing recorded and no OID) answers object_missing{sha, pr?,
-- cause?}, the cause being why the refetch failed. A timeout or any other read failure is answered as is and
-- starts no refetch. A refetch that failed only because another process (another Neovim) held one of its ref
-- locks still re-runs the read once: that process was fetching the same refs, so the object may have landed
-- all the same.
--
-- A read's failure, object_missing included, is its asker's to show: it is only logged here. A user action
-- shows it at ERROR every time (`report` in orchestrator/review, orchestrator/comments and wiring/history),
-- background work passes it to `background` (orchestrator/overlay), and Placements words its own warning.
--
-- One fetch queue per Session: every git fetch goes through the private `fetch(specs, priority,
-- cb)`. A request whose canonical set (refspecs deduped and sorted by "<oid>:<ref>") equals one in
-- flight or queued joins it, and a user request promotes the set it joins. A read that misses only after a
-- fetch of its set ended, though it started before that end, takes that fetch's answer: reads of one lost
-- object started together cost one refetch, whichever misses first. One git fetch runs at a time;
-- queued user fetches (fetch_pr, the refetch) run before queued background ones (sync_heads, in batches
-- of at most 50 refspecs), so a user fetch waits for at most the one batch in flight. The Sessions of one
-- repository's worktrees write the same refs, so each fetch also takes its turn among theirs
-- (`ports.shared.fetches`), after at most one of each other worktree's. Concurrent
-- fetches from one Neovim therefore never contend for a ref lock; another Neovim's still can, which is
-- what the ref-lock rule above covers.
--
-- Recorded OIDs: each PR's head and the base fetched with it, replaced whole by every record (fetch_pr,
-- sync_heads), so a head-only record leaves no base of an older head behind.
--
-- Retention: `pin(need)` and `unpin(need)` count holds on a need's PR and on each of its distinct OIDs
-- (two tabs of one PR hold it twice; a need naming an OID twice holds it once), in `ports.shared.retained`: a tab
-- opened from another worktree holds the same refs; `prune(index)` CAS-deletes
-- the pr and base refs of PRs neither in the index nor held, the commit refs of OIDs not held, and the
-- reviewed refs of PRs a complete index proves closed, and forgets the recorded OIDs of PRs neither in the
-- index nor held. Each ref is judged just before its delete, so a pin taken while a prune runs counts. The
-- index speaks for one GitHub repository, and a hold on a PR is on that repository's PR: another one's refs,
-- which another worktree's Session may have fetched (`repos`), stay for that Session to judge.
--
-- Every failure that the work no user action waits on (prune, drop_reviewed) gets back from git is logged and
-- passed to `background` here, and the first is answered as a lookout.ShownErr, so callers can sequence on it
-- and never notify it again. sync_heads is part of a refresh, which the user may have asked for: its failures
-- are only logged, and the first is answered as a plain lookout.Err, the Session's to show. A git fetch that
-- raised is already logged and surfaced: sync_heads answers it as a ShownErr, unless another batch failed
-- too. A defect raised in one of these flows itself is answered as a plain Err: only logged and surfaced, it
-- is its caller's to show. fetch_pr's failures are a user action's: answered, never passed to `background`.
--
-- `ports.log` gets one line per failure passed to `background`, one per object_missing answered, one per
-- failed refetch, its cause, ahead of the object_missing it ends in, and each defect once, with its
-- traceback.
--
-- Every operation that answers a caller, and each git fetch of the queue, is an effect flow: no tab starts it,
-- it draws nothing, and staleness is the awaiting view flow's (tests/matrix/stale_work_spec.lua). A defect in
-- one answers its caller local_failed{op = "objects.<op>"} (op: fetch_pr, sync_heads, read, prune,
-- drop_reviewed, fetch), is logged and surfaces (async.answering). A git fetch that raises releases the queue and
-- answers every request that joined it, and a request's callback that raises keeps no other from its answer.

local async = require("lookout.async")
local refs_core = require("lookout.core.refs")
local result = require("lookout.core.result")

local M = {}

---At most this many refspecs per background fetch (FR-103, AD-23).
local BATCH = 50

---Each object read of lookout.ObjectReads and how many arguments it takes before its callback.
local OBJECT_READS = {
  show = 2,
  diff = 4,
  diff_files = 2,
  log = 2,
  merge_base = 2,
  rev_list_count = 2,
  is_ancestor = 2,
  check_attr = 2,
  blame_line = 4,
}

-- Pure: refs, sets and decisions ---------------------------------------------------------------------

---The PR a need names, if any, and the OIDs it names (AD-27's closed set; any other value is a defect).
---@type table<string, fun(need: lookout.ObjectNeed): integer?, lookout.Sha[]>
local NEED_PARTS = {
  pr = function(need)
    return need.pr, {}
  end,
  oids = function(need)
    return nil, need.oids
  end,
  pr_oids = function(need)
    return need.pr, need.oids
  end,
}

---The list's distinct elements in first-seen order.
---@generic T
---@param list T[]
---@return T[]
local function distinct(list)
  local out, seen = {}, {}
  for _, v in ipairs(list) do
    if not seen[v] then
      seen[v] = true
      out[#out + 1] = v
    end
  end
  return out
end

---The need's PR, if any, and its distinct OIDs (a hand-built need may repeat one).
---@param need lookout.ObjectNeed
---@return integer? pr
---@return lookout.Sha[] oids
local function need_parts(need)
  local parts = type(need) == "table" and NEED_PARTS[need.kind]
  if not parts then
    error("object_store: not an ObjectNeed: " .. vim.inspect(need), 3)
  end
  local pr, oids = parts(need)
  return pr, distinct(oids)
end

---The specs deduped and sorted by "<oid>:<ref>", and that sorted text: the set's identity in the queue.
---@param specs lookout.FetchSpec[]
---@return lookout.FetchSpec[] set, string key
local function canonical(specs)
  local by_text = {}
  for _, s in ipairs(specs) do
    by_text[s.oid .. ":" .. s.ref] = s
  end
  local texts = vim.tbl_keys(by_text)
  table.sort(texts)
  return vim.tbl_map(function(t)
    return by_text[t]
  end, texts), table.concat(texts, " ")
end

---A PR's head and the base fetched with it: one pair, recorded and replaced whole, so a base is only
---ever the one that came with this head (a head-only record has none).
---@class lookout.RecordedPr
---@field head lookout.Sha
---@field base lookout.Sha?

---@alias lookout.RecordedOids table<integer, lookout.RecordedPr>  PR number -> its recorded pair

---FR-074's refetch set for a need: the PR's recorded head and base, and each OID to its commit ref.
---@param need lookout.ObjectNeed
---@param recorded lookout.RecordedOids
---@param refs lookout.PrRefs
---@return lookout.FetchSpec[]
local function refetch_specs(need, recorded, refs)
  local pr, oids = need_parts(need)
  local specs = {}
  local at = pr and recorded[pr]
  if pr and at then
    specs[#specs + 1] = { oid = at.head, ref = refs.pr(pr) }
    if at.base then
      specs[#specs + 1] = { oid = at.base, ref = refs.base(pr) }
    end
  end
  for _, oid in ipairs(oids) do
    specs[#specs + 1] = { oid = oid, ref = refs_core.commit(oid) }
  end
  return specs
end

---The specs whose ref is not already at its OID.
---@param specs lookout.FetchSpec[]
---@param current table<string, lookout.Sha>  ref -> its value
---@return lookout.FetchSpec[]
local function not_at_oid(specs, current)
  return vim.tbl_filter(function(s)
    return current[s.ref] ~= s.oid
  end, specs)
end

---`list` cut into consecutive slices of at most `size` elements.
---@generic T
---@param list T[]
---@param size integer
---@return T[][]
local function slices(list, size)
  local out = {}
  for first = 1, #list, size do
    out[#out + 1] = vim.list_slice(list, first, math.min(first + size - 1, #list))
  end
  return out
end

---Whether a fetch failed only on a ref lock another process held: git's "cannot lock ref" or a
---"<file>.lock': File exists".
---@param e lookout.Error
---@return boolean
local function lost_ref_lock(e)
  if e.kind ~= "fetch_failed" then
    return false
  end
  return e.detail:find("cannot lock ref", 1, true) ~= nil or e.detail:find("%.lock['\"]?:%s*File exists") ~= nil
end

---Why a refetch failed, for the object_missing it ends in: git's own words, which already are about a fetch.
---@param e lookout.Error
---@return string
local function why_unfetched(e)
  return e.kind == "fetch_failed" and e.detail or result.reason(e)
end

---Whether PR n's pr and base refs and recorded OIDs stay: it is in the index or held.
---@param open table<integer, true>
---@param retained lookout.Retained
---@param refs lookout.PrRefs
---@param n integer
---@return boolean
local function kept(open, retained, refs, n)
  return open[n] == true or retained.prs[refs.pr(n)] ~= nil
end

---The open PRs of an index, as a set.
---@param index lookout.PrIndex
---@return table<integer, true>
local function open_prs(index)
  local open = {}
  for _, pr in ipairs(index.prs) do
    open[pr.number] = true
  end
  return open
end

---Whether prune deletes `ref` (AD-14): a pr or base ref of a PR not kept, a commit ref of an OID not held,
---a reviewed ref of a PR a complete index proves closed. Every other ref under refs/lookout/ stays, another
---repository's PR refs included.
---@param ref string
---@param refs lookout.PrRefs                the index's repository's
---@param open table<integer, true>  the index's PRs
---@param complete boolean           the index lists every open PR
---@param retained lookout.Retained
---@return boolean
local function prunable(ref, refs, open, complete, retained)
  local oid = refs_core.commit_oid(ref)
  if oid then
    return retained.oids[oid] == nil
  end
  local of = refs.parse(ref)
  if not of then
    return false
  elseif of.family == "pr" or of.family == "base" then
    return not kept(open, retained, refs, of.pr)
  end
  return of.family == "reviewed" and complete and not open[of.pr]
end

---@param r lookout.Result
---@return boolean
local function is_miss(r)
  return not r.ok and r.error.kind == "object_missing"
end

---`e` as a failure already logged and put before the user.
---@param e lookout.Error
---@return lookout.ShownErr
local function shown(e)
  return { ok = false, error = e, shown = true }
end

---The failed results of `results`, in order.
---@param results (lookout.Result | lookout.ShownErr)[]
---@return (lookout.Err | lookout.ShownErr)[]
local function failures(results)
  return vim.tbl_filter(function(r)
    return not r.ok
  end, results)
end

-- The fetch queue (AD-23) ----------------------------------------------------------------------------

---@alias lookout.FetchPriority "user" | "background"

---@class lookout.FetchJob
---@field key string
---@field specs lookout.FetchSpec[]
---@field priority lookout.FetchPriority
---@field cbs lookout.object_store.OnFetched[]

---What a git fetch answers: ShownErr when it raised, a defect already logged and surfaced.
---@alias lookout.object_store.Fetched lookout.Result<nil> | lookout.ShownErr
---@alias lookout.object_store.OnFetched fun(r: lookout.object_store.Fetched)

---The answers of the fetches that ended since a read started, by their set's key.
---@alias lookout.object_store.Ended table<string, lookout.object_store.Fetched>

---A Session's one fetch queue.
---@class lookout.object_store.Queue
---@field fetch fun(specs: lookout.FetchSpec[], priority: lookout.FetchPriority, cb: lookout.object_store.OnFetched, since: lookout.object_store.Ended?)  with `since`, the answer it holds for the same set is taken when no such fetch is in flight or queued
---@field watch fun(): lookout.object_store.Ended   told every fetch that ends from now on, for as long as its holder keeps it

---The waiting job that runs next: the first user job, else the first.
---@param waiting lookout.FetchJob[]
---@return integer
local function next_job(waiting)
  for i, job in ipairs(waiting) do
    if job.priority == "user" then
      return i
    end
  end
  return 1
end

---Calls every callback with `r`; a raise in one surfaces and the others are still answered.
---@param cbs lookout.object_store.OnFetched[]
---@param r lookout.object_store.Fetched
local function answer_each(cbs, r)
  for _, cb in ipairs(cbs) do
    async.surfacing(cb, r)
  end
end

---The queue over `git`, fetching from `source`, each fetch in its turn of `turns`. Which job runs is decided when
---the turn comes, so a user fetch asked for meanwhile goes first.
---@param git lookout.GitPort
---@param turns lookout.Lane
---@param source string  a remote name or URL
---@param log fun(line: string)
---@return lookout.object_store.Queue
local function fetch_queue(git, turns, source, log)
  local running ---@type lookout.FetchJob?
  local asked = false -- for a turn that has not come yet
  local waiting = {} ---@type lookout.FetchJob[]
  ---What each read still running watches. Weak keys: an entry goes with the flow that holds it.
  local watched = setmetatable({}, { __mode = "k" }) ---@type table<lookout.object_store.Ended, true>

  local launch ---@type fun()

  ---Runs the next waiting job; `done` ends its turn.
  ---@param done fun()
  local function run_next(done)
    asked = false
    local job = table.remove(waiting, next_job(waiting))
    running = job
    local returned = false -- whether git answered; if not, the fetch raised and `r` is that defect
    local answer, on_error = async.answering(function(r)
      local fetched = returned and r or shown(r.error)
      running = nil
      for ended in pairs(watched) do
        ended[job.key] = fetched
      end
      done()
      launch() -- before the answers, so a request an answer makes waits its turn behind queued ones
      answer_each(job.cbs, fetched)
    end, "objects.fetch", log)
    async.effect(function()
      local r = async.await(function(fetched)
        git.fetch(source, job.specs, fetched)
      end)
      returned = true
      answer(r)
    end, on_error)
  end

  function launch()
    if not (running or asked or #waiting == 0) then
      asked = true
      turns(run_next)
    end
  end

  local function fetch(specs, priority, cb, since)
    local set, key = canonical(specs)
    local function same_set(job)
      return job.key == key
    end
    local joined = running and same_set(running) and running or vim.iter(waiting):find(same_set)
    if joined then
      joined.cbs[#joined.cbs + 1] = cb
      joined.priority = priority == "user" and "user" or joined.priority
      return
    elseif since and since[key] then
      return cb(since[key])
    end
    waiting[#waiting + 1] = { key = key, specs = set, priority = priority, cbs = { cb } }
    launch()
  end

  local function watch()
    local ended = {} ---@type lookout.object_store.Ended
    watched[ended] = true
    return ended
  end

  return { fetch = fetch, watch = watch }
end

---Where the chosen repository's objects are fetched from (AD-14).
---@param facts lookout.RepoFacts
---@return string
local function fetch_source(facts)
  local source = facts.github.fetch
  if source.kind == "remote" then
    return source.remote
  elseif source.kind == "url" then
    return source.url
  end
  error("object_store: not a fetch source: " .. vim.inspect(source), 3)
end

-- The ObjectStore ------------------------------------------------------------------------------------

---@param facts lookout.RepoFacts
---@param ports lookout.ObjectStorePorts
---@return lookout.ObjectStore
function M.new(facts, ports)
  local git, background = ports.git, ports.background
  ---Wrapped: the LogPort is a callable table, and async.answering takes a function.
  ---@param line string
  local function log(line)
    ports.log(line)
  end
  local queue = fetch_queue(git, ports.shared.fetches, fetch_source(facts), log)
  local recorded = {} ---@type lookout.RecordedOids
  local retained = ports.shared.retained
  local refs = refs_core.of(facts.github.repo)
  local objects = {}

  ---For work no user action waits on: logs every failure of `results` and passes it to background, then
  ---answers the first as shown, or ok when none failed.
  ---@param cb fun(r: lookout.Result<nil> | lookout.ShownErr)
  ---@param results lookout.Result[]
  local function answer_noticed(cb, results)
    local failed = failures(results)
    for _, r in ipairs(failed) do
      log(result.describe(r.error))
      background(r.error)
    end
    cb(failed[1] and shown(failed[1].error) or result.ok(nil))
  end

  ---For work whose caller shows what failed: logs every failure of `results` not shown yet, then answers the
  ---first of those, else the first one shown, or ok when none failed.
  ---@param cb fun(r: lookout.Result<nil> | lookout.ShownErr)
  ---@param results (lookout.Result | lookout.ShownErr)[]
  local function answer_logged(cb, results)
    local failed = failures(results)
    local unshown = vim.tbl_filter(function(r)
      return not r.shown
    end, failed)
    for _, r in ipairs(unshown) do
      log(result.describe(r.error))
    end
    cb(unshown[1] or failed[1] or result.ok(nil))
  end

  function objects:fetch_pr(pr, oids, cb)
    recorded[pr] = { head = oids.head, base = oids.base }
    local wanted = { { oid = oids.head, ref = refs.pr(pr) } }
    if oids.base then
      wanted[2] = { oid = oids.base, ref = refs.base(pr) }
    end
    local answer, on_error = async.answering(cb, "objects.fetch_pr", log)
    async.effect(function()
      local values = async.all(vim.tbl_map(function(s)
        return function(done)
          git.read_ref(s.ref, done)
        end
      end, wanted))
      local failed = failures(values)[1]
      if failed then
        return answer(failed)
      end
      local current = {}
      for i, s in ipairs(wanted) do
        current[s.ref] = values[i].value
      end
      local specs = not_at_oid(wanted, current)
      if #specs == 0 then
        return answer(result.ok(nil))
      end
      local fetched = async.await(function(done)
        queue.fetch(specs, "user", done)
      end)
      answer(fetched.ok and fetched or result.err(fetched.error)) -- a user action's: never marked shown
    end, on_error)
  end

  function objects:sync_heads(changed, cb)
    if #changed == 0 then
      return cb(result.ok(nil))
    end
    for _, c in ipairs(changed) do
      recorded[c.pr] = { head = c.head }
    end
    local answer, on_error = async.answering(cb, "objects.sync_heads", log)
    async.effect(function()
      local listed = async.await(function(done)
        git.list_refs(refs.pr_prefix, done)
      end)
      if not listed.ok then
        return answer_logged(answer, { listed })
      end
      local current = {}
      for _, e in ipairs(listed.value) do
        current[e.ref] = e.oid
      end
      local heads = vim.tbl_map(function(c)
        return { oid = c.head, ref = refs.pr(c.pr) }
      end, changed)
      local batches = slices(not_at_oid(heads, current), BATCH)
      answer_logged(answer, async.all(vim.tbl_map(function(batch)
        return function(done)
          queue.fetch(batch, "background", done)
        end
      end, batches)))
    end, on_error)
  end

  function objects:read_objects(need, read, cb)
    local pr = need_parts(need)
    local answer, on_error = async.answering(cb, "objects.read", log)
    ---Logged and answered: whoever asked shows it, with why the refetch failed if it did.
    local function missing(e, refetch)
      local failure = { kind = "object_missing", sha = e.sha, pr = pr or e.pr, cause = refetch and why_unfetched(refetch.error) }
      log(result.describe(failure))
      answer(result.err(failure))
    end
    async.effect(function()
      local ended = queue.watch() -- before the read starts
      local first = async.await(read)
      if not is_miss(first) then
        return answer(first)
      end
      local specs = refetch_specs(need, recorded, refs)
      if #specs == 0 then
        return missing(first.error)
      end
      local fetched = async.await(function(done)
        queue.fetch(specs, "user", done, ended)
      end)
      if not fetched.ok then
        if not fetched.shown then
          log(result.describe(fetched.error))
        end
        if not lost_ref_lock(fetched.error) then
          return missing(first.error, fetched)
        end
      end
      local second = async.await(read)
      if is_miss(second) then
        return missing(second.error, not fetched.ok and fetched or nil)
      end
      answer(second)
    end, on_error)
  end

  function objects:reads(need)
    need_parts(need)
    local reads = {}
    for name, arity in pairs(OBJECT_READS) do
      reads[name] = function(...)
        local args = { ... }
        local cb = args[arity + 1]
        if type(cb) ~= "function" then
          error(("objects:reads(need).%s: argument %d must be the callback"):format(name, arity + 1), 2)
        end
        objects:read_objects(need, function(answer)
          args[arity + 1] = answer
          git[name](unpack(args, 1, arity + 1))
        end, cb)
      end
    end
    return reads
  end

  function objects:pin(need)
    local pr, oids = need_parts(need)
    if pr then
      local held = refs.pr(pr)
      retained.prs[held] = (retained.prs[held] or 0) + 1
    end
    for _, oid in ipairs(oids) do
      retained.oids[oid] = (retained.oids[oid] or 0) + 1
    end
  end

  ---Raises, releasing nothing, when any part of the need (its PR or one of its OIDs) is not held: an unpin
  ---without its pin is the caller's defect.
  function objects:unpin(need)
    local pr, oids = need_parts(need)
    if pr and not objects:pinned(pr) then
      error(("object_store: unpin of PR #%d, which is not pinned"):format(pr), 2)
    end
    for _, oid in ipairs(oids) do
      if not retained.oids[oid] then
        error(("object_store: unpin of %s, which is not pinned"):format(oid), 2)
      end
    end
    local function release(holds, key)
      holds[key] = holds[key] > 1 and holds[key] - 1 or nil
    end
    if pr then
      release(retained.prs, refs.pr(pr))
    end
    for _, oid in ipairs(oids) do
      release(retained.oids, oid)
    end
  end

  function objects:pinned(n)
    return retained.prs[refs.pr(n)] ~= nil
  end

  function objects:prune(index, cb)
    local open, complete = open_prs(index), index.total_open == index.shown
    for n in pairs(recorded) do
      if not kept(open, retained, refs, n) then
        recorded[n] = nil
      end
    end
    local answer, on_error = async.answering(cb, "objects.prune", log)
    async.effect(function()
      local listed = async.await(function(done)
        git.list_refs("refs/lookout/", done)
      end)
      if not listed.ok then
        return answer_noticed(answer, { listed })
      end
      local deleted = {}
      for _, e in ipairs(listed.value) do
        if prunable(e.ref, refs, open, complete, retained) then -- asked here: a need may be pinned during the deletes before
          deleted[#deleted + 1] = async.await(function(done) -- one at a time: parallel deletes contend for packed-refs.lock
            git.delete_ref(e.ref, e.oid, done)
          end)
        end
      end
      answer_noticed(answer, deleted)
    end, on_error)
  end

  function objects:drop_reviewed(n, cb)
    local ref = refs.reviewed(n)
    local answer, on_error = async.answering(cb, "objects.drop_reviewed", log)
    async.effect(function()
      local current = async.await(function(done)
        git.read_ref(ref, done)
      end)
      if not current.ok then
        return answer_noticed(answer, { current })
      elseif current.value == nil then
        return answer(result.ok(nil))
      end
      answer_noticed(answer, { async.await(function(done)
        git.delete_ref(ref, current.value, done)
      end) })
    end, on_error)
  end

  return objects
end

return M
