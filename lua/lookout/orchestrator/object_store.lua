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
-- Failures of the work no user action waits on (sync_heads, prune, drop_reviewed) are each logged and
-- passed to `background` here, every one of them, and the first is answered, so callers can sequence on
-- it; callers never notify them again. fetch_pr's failures are a user action's: answered, never passed
-- to `background`.
--
-- `ports.log` gets one line per failure passed to `background` (object_missing included) and one per
-- failed refetch, its cause, ahead of the object_missing it ends in (lookout.LogPort is named by
-- types/overlay.lua but declared nowhere; this module uses it as fun(line: string)).
--
-- Stale-work exemption (tests/matrix/stale_work_spec.lua): it draws nothing and answers callers that
-- check their own lookout.Token after the await.

local async = require("lookout.async")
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

---The repository's one fetch queue over `git`, fetching from `source`.
---@param git lookout.GitPort
---@param source string  a remote name or URL
---@return fun(specs: lookout.FetchSpec[], priority: lookout.FetchPriority, cb: lookout.Callback<nil>)
local function fetch_queue(git, source)
  local running ---@type lookout.FetchJob?
  local waiting = {} ---@type lookout.FetchJob[]

  local function launch()
    if running or #waiting == 0 then
      return
    end
    local job = table.remove(waiting, next_job(waiting))
    running = job
    git.fetch(source, job.specs, function(r)
      running = nil
      launch() -- before the answers, so a request an answer makes waits its turn behind queued ones
      for _, cb in ipairs(job.cbs) do
        cb(r)
      end
    end)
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
  local git, background, log = ports.git, ports.background, ports.log
  local fetch = fetch_queue(git, fetch_source(facts))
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
    async.run(function()
      local values = async.all(vim.tbl_map(function(s)
        return function(answer)
          git.read_ref(s.ref, answer)
        end
      end, wanted))
      local failed = failures(values)[1]
      if failed then
        return cb(failed)
      end
      local current = {}
      for i, s in ipairs(wanted) do
        current[s.ref] = values[i].value
      end
      local specs = not_at_oid(wanted, current)
      if #specs == 0 then
        return cb(result.ok(nil))
      end
      fetch(specs, "user", cb)
    end)
  end

  function objects:sync_heads(changed, cb)
    if #changed == 0 then
      return cb(result.ok(nil))
    end
    for _, c in ipairs(changed) do
      recorded[c.pr] = { head = c.head }
    end
    git.list_refs("refs/lookout/pr/", function(listed)
      if not listed.ok then
        return answer_noticed(cb, { listed })
      end
      local current = {}
      for _, e in ipairs(listed.value) do
        current[e.ref] = e.oid
      end
      local heads = vim.tbl_map(function(c)
        return { oid = c.head, ref = pr_ref(c.pr) }
      end, changed)
      local batches = slices(not_at_oid(heads, current), BATCH)
      if #batches == 0 then
        return cb(result.ok(nil))
      end
      async.run(function()
        local fetched = async.all(vim.tbl_map(function(batch)
          return function(answer)
            fetch(batch, "background", answer)
          end
        end, batches))
        answer_noticed(cb, fetched)
      end)
    end)
  end

  function objects:read_objects(need, read, cb)
    local pr = need_parts(need)
    local function missing(e)
      local failure = { kind = "object_missing", sha = e.sha, pr = pr or e.pr }
      notice(failure)
      cb(result.err(failure))
    end
    read(function(first)
      if not is_miss(first) then
        return cb(first)
      end
      local specs = refetch_specs(need, recorded)
      if #specs == 0 then
        return missing(first.error)
      end
      fetch(specs, "user", function(fetched)
        if not fetched.ok then
          log(result.describe(fetched.error)) -- the cause; background gets the object_missing
          if not lost_ref_lock(fetched.error) then
            return missing(first.error)
          end
        end
        read(function(second)
          if is_miss(second) then
            return missing(second.error)
          end
          cb(second)
        end)
      end)
    end)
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
    git.list_refs("refs/lookout/", function(listed)
      if not listed.ok then
        return answer_noticed(cb, { listed })
      end
      local doomed = prunable(listed.value, index, retained)
      async.run(function()
        local deleted = {}
        for i, e in ipairs(doomed) do -- one at a time: parallel deletes contend for packed-refs.lock
          deleted[i] = async.await(function(answer)
            git.delete_ref(e.ref, e.oid, answer)
          end)
        end
        answer_noticed(cb, deleted)
      end)
    end)
  end

  function objects:drop_reviewed(n, cb)
    local ref = reviewed_ref(n)
    git.read_ref(ref, function(current)
      if not current.ok then
        return answer_noticed(cb, { current })
      elseif current.value == nil then
        return cb(result.ok(nil))
      end
      git.delete_ref(ref, current.value, function(deleted)
        answer_noticed(cb, { deleted })
      end)
    end)
  end

  return objects
end

return M
