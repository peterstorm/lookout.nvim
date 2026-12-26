-- orchestrator/object_store: every git object read and fetch of one repository (AD-22, AD-23, AD-14).
-- The only holder of the full lookout.GitPort. Types: lookout.ObjectStore and lookout.ObjectStorePorts
-- (types/overlay.lua, CT-2).
--
-- Owner of the object-refetch rule (FR-074, tests/matrix/object_refetch_spec.lua): a read through
-- `read_objects` (every method of `reads(need)`) that answers object_missing refetches once, in one
-- git fetch of the need's set (the PR's recorded head and base to refs/lookout/pr|base/<n>, each OID to
-- refs/lookout/commit/<oid>), then re-runs the read once. A second miss, a failed refetch, or a PR with
-- nothing recorded answers object_missing{sha, pr?}, logged and passed to `background`. A timeout or
-- any other read failure is answered as is and starts no refetch. A refetch that failed only because
-- another process (another Neovim) held one of its ref locks still re-runs the read once: that process
-- was fetching the same refs, so the object may have landed all the same.
--
-- One fetch queue per repository: every git fetch goes through the private `fetch(specs, priority,
-- cb)`. A request whose canonical set (refspecs deduped and sorted by "<oid>:<ref>") equals one in
-- flight or queued joins it, and a user request promotes the set it joins; one git fetch runs at a time;
-- queued user fetches (fetch_pr, the refetch) run before queued background ones (sync_heads, in batches
-- of at most 50 refspecs), so a user fetch waits for at most the one batch in flight. Concurrent
-- fetches from one Neovim therefore never contend for a ref lock; another Neovim's still can, which is
-- what the ref-lock rule above covers.
--
-- Recorded OIDs: each PR's head and the base fetched with it, replaced whole by every record (fetch_pr,
-- sync_heads), so a head-only record leaves no base of an older head behind.
--
-- Retention: `pin(need)` and `unpin(need)` count holds on a need's PR and on each of its distinct OIDs
-- (two tabs of one PR hold it twice; a need naming an OID twice holds it once); `prune(index)` CAS-deletes the pr and base refs of PRs neither in the index nor held, the
-- commit refs of OIDs not held, and the reviewed refs of PRs a complete index proves closed, and forgets
-- the recorded OIDs of PRs neither in the index nor held.
--
-- Every failure that the work no user action waits on (sync_heads, prune, drop_reviewed) gets back from git
-- or the fetch queue is logged and passed to `background` here, and the first is answered, so callers can
-- sequence on it; callers never notify it again. A defect raised in one of those flows itself is not passed
-- to `background`: `sync_shown` tells sync_heads' caller which of the two it was answered. fetch_pr's
-- failures are a user action's: answered, never passed to `background`.
--
-- `ports.log` gets one line per failure passed to `background` (object_missing included), one per failed
-- refetch, its cause, ahead of the object_missing it ends in, and each defect once, with its traceback.
--
-- Every operation that answers a caller, and each git fetch of the queue, is an effect flow: no tab starts it,
-- it draws nothing, and staleness is the awaiting view flow's (tests/matrix/stale_work_spec.lua). A defect in
-- one answers its caller local_failed{op = "objects.<op>"} (op: fetch_pr, sync_heads, read, prune,
-- drop_reviewed, fetch), is logged and surfaces (async.answering). A git fetch that raises releases the queue and
-- answers every request that joined it, and a request's callback that raises keeps no other from its answer.

local async = require("lookout.async")
local result = require("lookout.core.result")

local M = {}

---At most this many refspecs per background fetch (FR-103, AD-23).
local BATCH = 50

---The op of the local_failed that a defect in the sync_heads flow itself answers.
local SYNC_HEADS = "objects.sync_heads"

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

local function pr_ref(n)
  return "refs/lookout/pr/" .. n
end

local function base_ref(n)
  return "refs/lookout/base/" .. n
end

local function commit_ref(oid)
  return "refs/lookout/commit/" .. oid
end

local function reviewed_ref(n)
  return "refs/lookout/reviewed/" .. n
end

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
---@return lookout.FetchSpec[]
local function refetch_specs(need, recorded)
  local pr, oids = need_parts(need)
  local specs = {}
  local at = pr and recorded[pr]
  if at then
    specs[#specs + 1] = { oid = at.head, ref = pr_ref(pr) }
    if at.base then
      specs[#specs + 1] = { oid = at.base, ref = base_ref(pr) }
    end
  end
  for _, oid in ipairs(oids) do
    specs[#specs + 1] = { oid = oid, ref = commit_ref(oid) }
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

---@class lookout.Retained
---@field prs table<integer, integer>      PR -> holds (absent: none)
---@field oids table<lookout.Sha, integer> OID -> holds (absent: none)

---Whether PR n's pr and base refs and recorded OIDs stay: it is in the index or held.
---@param open table<integer, true>
---@param retained lookout.Retained
---@param n integer
---@return boolean
local function kept(open, retained, n)
  return open[n] == true or retained.prs[n] ~= nil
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

---The refs prune deletes, each with the value it must still hold (AD-14): pr and base refs of PRs not
---kept, commit refs of OIDs not held, reviewed refs of PRs a complete index proves closed. Every other
---ref under refs/lookout/ stays.
---@param entries lookout.RefEntry[]
---@param index lookout.PrIndex
---@param retained lookout.Retained
---@return lookout.RefEntry[]
local function prunable(entries, index, retained)
  local open = open_prs(index)
  local complete = index.total_open == index.shown
  return vim.tbl_filter(function(e)
    local family, id = e.ref:match("^refs/lookout/([%a]+)/([^/]+)$")
    local n = tonumber(id)
    if family == "pr" or family == "base" then
      return n ~= nil and not kept(open, retained, n)
    elseif family == "commit" then
      return retained.oids[id] == nil
    elseif family == "reviewed" then
      return n ~= nil and complete and not open[n]
    end
    return false
  end, entries)
end

---@param r lookout.Result
---@return boolean
local function is_miss(r)
  return not r.ok and r.error.kind == "object_missing"
end

---Whether the failure sync_heads answered was already passed to `background`: every one was, but a defect
---raised in its own flow, which is its caller's to show.
---@param e lookout.Error
---@return boolean
function M.sync_shown(e)
  return not (e.kind == "local_failed" and e.op == SYNC_HEADS)
end

---The failed results of `results`, in order.
---@param results lookout.Result[]
---@return lookout.Err[]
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
---@field cbs lookout.Callback<nil>[]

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
---@param cbs lookout.Callback<nil>[]
---@param r lookout.Result<nil>
local function answer_each(cbs, r)
  for _, cb in ipairs(cbs) do
    local good, raised = xpcall(cb, debug.traceback, r)
    if not good then
      async.surface(tostring(raised))
    end
  end
end

---The repository's one fetch queue over `git`, fetching from `source`.
---@param git lookout.GitPort
---@param source string  a remote name or URL
---@param log fun(line: string)
---@return fun(specs: lookout.FetchSpec[], priority: lookout.FetchPriority, cb: lookout.Callback<nil>)
local function fetch_queue(git, source, log)
  local running ---@type lookout.FetchJob?
  local waiting = {} ---@type lookout.FetchJob[]

  local function launch()
    if running or #waiting == 0 then
      return
    end
    local job = table.remove(waiting, next_job(waiting))
    running = job
    local answer, on_error = async.answering(function(r)
      running = nil
      launch() -- before the answers, so a request an answer makes waits its turn behind queued ones
      answer_each(job.cbs, r)
    end, "objects.fetch", log)
    async.effect(function()
      answer(async.await(function(done)
        git.fetch(source, job.specs, done)
      end))
    end, on_error)
  end

  return function(specs, priority, cb)
    local set, key = canonical(specs)
    local function same_set(job)
      return job.key == key
    end
    local joined = running and same_set(running) and running or vim.iter(waiting):find(same_set)
    if joined then
      joined.cbs[#joined.cbs + 1] = cb
      joined.priority = priority == "user" and "user" or joined.priority
      return
    end
    waiting[#waiting + 1] = { key = key, specs = set, priority = priority, cbs = { cb } }
    launch()
  end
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
  local fetch = fetch_queue(git, fetch_source(facts), log)
  local recorded = {} ---@type lookout.RecordedOids
  local retained = { prs = {}, oids = {} } ---@type lookout.Retained
  local objects = {}

  ---Logs `e` and passes it to background (a failure of work no user action waits on).
  local function notice(e)
    log(result.describe(e))
    background(e)
  end

  ---Notices every failure of `results` and answers the first, or ok when none failed.
  local function answer_noticed(cb, results)
    local failed = failures(results)
    for _, r in ipairs(failed) do
      notice(r.error)
    end
    cb(failed[1] or result.ok(nil))
  end

  function objects:fetch_pr(pr, oids, cb)
    recorded[pr] = { head = oids.head, base = oids.base }
    local wanted = { { oid = oids.head, ref = pr_ref(pr) } }
    if oids.base then
      wanted[2] = { oid = oids.base, ref = base_ref(pr) }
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
      answer(async.await(function(done)
        fetch(specs, "user", done)
      end))
    end, on_error)
  end

  function objects:sync_heads(changed, cb)
    if #changed == 0 then
      return cb(result.ok(nil))
    end
    for _, c in ipairs(changed) do
      recorded[c.pr] = { head = c.head }
    end
    local answer, on_error = async.answering(cb, SYNC_HEADS, log)
    async.effect(function()
      local listed = async.await(function(done)
        git.list_refs("refs/lookout/pr/", done)
      end)
      if not listed.ok then
        return answer_noticed(answer, { listed })
      end
      local current = {}
      for _, e in ipairs(listed.value) do
        current[e.ref] = e.oid
      end
      local heads = vim.tbl_map(function(c)
        return { oid = c.head, ref = pr_ref(c.pr) }
      end, changed)
      local batches = slices(not_at_oid(heads, current), BATCH)
      answer_noticed(answer, async.all(vim.tbl_map(function(batch)
        return function(done)
          fetch(batch, "background", done)
        end
      end, batches)))
    end, on_error)
  end

  function objects:read_objects(need, read, cb)
    local pr = need_parts(need)
    local answer, on_error = async.answering(cb, "objects.read", log)
    local function missing(e)
      local failure = { kind = "object_missing", sha = e.sha, pr = pr or e.pr }
      notice(failure)
      answer(result.err(failure))
    end
    async.effect(function()
      local first = async.await(read)
      if not is_miss(first) then
        return answer(first)
      end
      local specs = refetch_specs(need, recorded)
      if #specs == 0 then
        return missing(first.error)
      end
      local fetched = async.await(function(done)
        fetch(specs, "user", done)
      end)
      if not fetched.ok then
        log(result.describe(fetched.error)) -- the cause; background gets the object_missing
        if not lost_ref_lock(fetched.error) then
          return missing(first.error)
        end
      end
      local second = async.await(read)
      if is_miss(second) then
        return missing(second.error)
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
      retained.prs[pr] = (retained.prs[pr] or 0) + 1
    end
    for _, oid in ipairs(oids) do
      retained.oids[oid] = (retained.oids[oid] or 0) + 1
    end
  end

  ---Raises when the need holds nothing to release: an unpin without its pin is the caller's defect.
  function objects:unpin(need)
    local pr, oids = need_parts(need)
    if pr and not retained.prs[pr] then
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
      release(retained.prs, pr)
    end
    for _, oid in ipairs(oids) do
      release(retained.oids, oid)
    end
  end

  function objects:pinned(n)
    return retained.prs[n] ~= nil
  end

  function objects:prune(index, cb)
    local open = open_prs(index)
    for n in pairs(recorded) do
      if not kept(open, retained, n) then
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
      for i, e in ipairs(prunable(listed.value, index, retained)) do
        deleted[i] = async.await(function(done) -- one at a time: parallel deletes contend for packed-refs.lock
          git.delete_ref(e.ref, e.oid, done)
        end)
      end
      answer_noticed(answer, deleted)
    end, on_error)
  end

  function objects:drop_reviewed(n, cb)
    local ref = reviewed_ref(n)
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
