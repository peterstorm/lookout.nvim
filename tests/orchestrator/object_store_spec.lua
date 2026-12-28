-- ObjectStore (AD-22, AD-23, FR-074, FR-103): recorded PR OIDs, the serialized and joined fetch queue,
-- the one refetch on object_missing, ref retention and pruning. Driven through ObjectStore.new over a
-- fake GitPort alone (AD-15: fakes only for policies needing many combinations); the temp-repository
-- runs through the real adapter are CT-15/CT-16's and the object-refetch matrix's sibling rows.

local MODULE = "lookout.orchestrator.object_store"

local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local objects_support = require("orchestrator.support.object_store")

local FACTS = objects_support.facts("/repo")

local READ_METHODS = { "show", "diff", "diff_files", "log", "merge_base", "rev_list_count", "is_ancestor", "check_attr", "blame_line" }

---How many arguments each read takes before its callback (lookout.ObjectReads).
local ARITY = objects_support.ARITY

---What origin answers a fetch of the object sha(n) it does not serve.
---@param n integer
---@return string
local function not_served(n)
  return "upload-pack: not our ref " .. sha(n)
end

---A fake GitPort over an in-memory repository: local refs and objects, and the objects origin serves.
---Fetches are held until the test lands them (`land`, `drain`), or land at once with `auto`; every
---object read answers object_missing for the first full object id in its arguments that is not local.
local function fake_git(opts)
  opts = opts or {}
  local g = {
    refs = {}, ---@type table<string, string>
    objects = {}, ---@type table<string, true>
    origin = {}, ---@type table<string, true>
    fetches = {}, ---@type { remote: string, specs: lookout.FetchSpec[] }[]
    held = {},
    in_flight = 0,
    most_in_flight = 0,
    reads = {}, ---@type { name: string, args: any[] }[]
    deletes = {}, ---@type { ref: string, old: string }[]
    answers = {}, ---@type table<string, fun(...): lookout.Result>  per-method answer override
    fail_delete = {}, ---@type table<string, true>
    auto = opts.auto,
  }

  ---What fetching `specs` does to the repository: every object origin serves lands with its ref.
  function g.serve(specs)
    for _, s in ipairs(specs) do
      if not g.origin[s.oid] then
        return err({ kind = "fetch_failed", from = "remote", op = "fetch", detail = "upload-pack: not our ref " .. s.oid })
      end
    end
    for _, s in ipairs(specs) do
      g.objects[s.oid] = true
      g.refs[s.ref] = s.oid
    end
    return ok(nil)
  end

  function g.fetch(remote, specs, cb)
    g.fetches[#g.fetches + 1] = { remote = remote, specs = vim.deepcopy(specs) }
    g.in_flight = g.in_flight + 1
    g.most_in_flight = math.max(g.most_in_flight, g.in_flight)
    g.held[#g.held + 1] = { specs = specs, cb = cb }
    if g.auto then
      g.land()
    end
  end

  ---Completes the oldest fetch in flight, with `r` or what serving it answers.
  function g.land(r)
    local f = assert(table.remove(g.held, 1), "no fetch in flight")
    g.in_flight = g.in_flight - 1
    f.cb(r or g.serve(f.specs))
  end

  function g.drain()
    while #g.held > 0 do
      g.land()
    end
  end

  function g.read_ref(ref, cb)
    cb(ok(g.refs[ref]))
  end

  function g.list_refs(prefix, cb)
    local entries = {}
    for ref, oid in pairs(g.refs) do
      if vim.startswith(ref, prefix) then
        entries[#entries + 1] = { ref = ref, oid = oid }
      end
    end
    table.sort(entries, function(a, b)
      return a.ref < b.ref
    end)
    cb(ok(entries))
  end

  function g.delete_ref(ref, old, cb)
    g.deletes[#g.deletes + 1] = { ref = ref, old = old }
    if g.fail_delete[ref] or g.refs[ref] ~= old then
      return cb(err({ kind = "local_failed", op = "delete_ref", detail = "cannot lock ref " .. ref }))
    end
    g.refs[ref] = nil
    cb(ok(nil))
  end

  ---The first full object id in the arguments (strings, lists of strings) that is not local.
  local function first_missing(args, n)
    for i = 1, n do
      local a = args[i]
      for _, s in ipairs(type(a) == "table" and a or { a }) do
        if type(s) == "string" then
          for oid in s:gmatch("%x+") do
            if #oid == 40 and not g.objects[oid] then
              return oid
            end
          end
        end
      end
    end
  end

  for _, name in ipairs(READ_METHODS) do
    g[name] = function(...)
      local n = select("#", ...)
      local args = { ... }
      local cb, before = args[n], {}
      for i = 1, n - 1 do
        before[i] = args[i]
      end
      g.reads[#g.reads + 1] = { name = name, args = before, n = n - 1 }
      if g.answers[name] then
        return cb(g.answers[name](unpack(args, 1, n - 1)))
      end
      local missing = first_missing(args, n - 1)
      if missing then
        return cb(err({ kind = "object_missing", sha = missing }))
      end
      cb(ok(name .. " answered"))
    end
  end

  ---How many times the read `name` ran.
  function g.read_count(name)
    return #vim.tbl_filter(function(r)
      return r.name == name
    end, g.reads)
  end

  return g
end

---A store over `git`, with the background and log ports recording what they are handed.
---`shared`: what another worktree's store of the repository shares with it (default: its own).
local function store(git, facts, shared)
  local backgrounds, logged = {}, {}
  local objects = require(MODULE).new(facts or FACTS, {
    git = git,
    shared = shared or require("lookout.shell.ports").repo_share(),
    background = function(e)
      backgrounds[#backgrounds + 1] = e
    end,
    log = setmetatable({}, { -- a callable table, as shell/ports.lua's LogPort is
      __call = function(_, line)
        logged[#logged + 1] = line
      end,
    }),
  })
  return objects, backgrounds, logged
end

local answers = require("orchestrator.support.answers").collect

local function need()
  return require("lookout.core.object_need")
end

---An error's one line, as the ObjectStore logs it (required per call, like need()).
local function describe_error(e)
  return require("lookout.core.result").describe(e)
end

---A failure answered as already logged and put before the user (lookout.ShownErr).
local function shown_err(e)
  return { ok = false, error = e, shown = true }
end

local function specs_of(fetch)
  return vim.tbl_map(function(s)
    return s.oid .. ":" .. s.ref
  end, fetch.specs)
end

local REFS = require("support.refs").of("o/r")
local pr_ref, base_ref, reviewed_ref = REFS.pr, REFS.base, REFS.reviewed

local function commit_ref(oid)
  return "refs/lookout/commit/" .. oid
end

---Sorted, as the queue canonicalizes a fetch's refspecs.
local function sorted(list)
  local copy = vim.list_slice(list)
  table.sort(copy)
  return copy
end

local function raises(fn, needle)
  local good, e = pcall(fn)
  truthy(not good, "expected an error")
  truthy(tostring(e):find(needle, 1, true), ("expected an error containing %q, got %q"):format(needle, tostring(e)))
end

---A PrIndex holding PRs numbered `numbers`; complete unless `total_open` says more are open.
local function index_of(numbers, total_open)
  local prs = vim.tbl_map(function(n)
    return { number = n, head_oid = sha(1000 + n) }
  end, numbers)
  return { prs = prs, total_open = total_open or #prs, shown = #prs }
end

---Runs fn and the loop until what it scheduled ran; answers every error raised on a later tick, the way a
---defect surfaces (async.surface), and raises what fn itself raises.
---@param fn fun()
---@return string[]
local function surfaced_by(fn)
  local original, surfaced, drained = vim.schedule, {}, false
  vim.schedule = function(cb)
    original(function()
      local good, e = pcall(cb)
      if not good then
        surfaced[#surfaced + 1] = tostring(e)
      end
    end)
  end
  local good, e = xpcall(fn, debug.traceback)
  vim.schedule(function()
    vim.schedule(function() -- after what the first tick scheduled
      drained = true
    end)
  end)
  local waited = pcall(await, function()
    return drained
  end)
  vim.schedule = original
  if not good then
    error(e, 0)
  end
  truthy(waited, "the scheduled work did not run")
  return surfaced
end

---Fails unless surfaced is one error naming defect, with a traceback.
---@param surfaced string[]
---@param defect string
local function surfaced_once(surfaced, defect)
  eq(1, #surfaced, vim.inspect(surfaced))
  truthy(surfaced[1]:find(defect, 1, true), surfaced[1])
  truthy(surfaced[1]:find("stack traceback", 1, true), surfaced[1])
end

-- fetch_pr ---------------------------------------------------------------------------------------------

describe("fetch_pr", function()
  it("fetches the head and base refs not at their OIDs in one user fetch from the chosen remote", function()
    local git = fake_git({ auto = true })
    git.origin[sha(1)], git.origin[sha(2)] = true, true
    local objects = store(git)
    local got, cb = answers()
    objects:fetch_pr(7, { head = sha(1), base = sha(2) }, cb)
    eq({ ok(nil) }, got)
    eq(1, #git.fetches)
    eq("origin", git.fetches[1].remote)
    eq(sorted({ sha(2) .. ":" .. base_ref(7), sha(1) .. ":" .. pr_ref(7) }), specs_of(git.fetches[1]))
    eq(sha(1), git.refs[pr_ref(7)])
    eq(sha(2), git.refs[base_ref(7)])
  end)

  it("runs no fetch when both refs are already at their OIDs", function()
    local git = fake_git({ auto = true })
    git.refs[pr_ref(7)], git.refs[base_ref(7)] = sha(1), sha(2)
    local objects = store(git)
    local got, cb = answers()
    objects:fetch_pr(7, { head = sha(1), base = sha(2) }, cb)
    eq({ ok(nil) }, got)
    eq(0, #git.fetches)
  end)

  it("fetches only the ref that is not at its OID", function()
    local git = fake_git({ auto = true })
    git.origin[sha(3)] = true
    git.refs[pr_ref(7)], git.refs[base_ref(7)] = sha(9), sha(2)
    local objects = store(git)
    local got, cb = answers()
    objects:fetch_pr(7, { head = sha(3), base = sha(2) }, cb)
    eq({ ok(nil) }, got)
    eq({ sha(3) .. ":" .. pr_ref(7) }, specs_of(git.fetches[1]))
  end)

  it("fetches only the head when no base is given", function()
    local git = fake_git({ auto = true })
    git.origin[sha(1)] = true
    local objects = store(git)
    local got, cb = answers()
    objects:fetch_pr(7, { head = sha(1) }, cb)
    eq({ ok(nil) }, got)
    eq({ sha(1) .. ":" .. pr_ref(7) }, specs_of(git.fetches[1]))
  end)

  it("fetches from the repository URL an override chose", function()
    local git = fake_git({ auto = true })
    git.origin[sha(1)] = true
    local facts = vim.deepcopy(FACTS)
    facts.github = { reason = "override", repo = { host = "github.com", owner = "up", name = "r" }, fetch = { kind = "url", url = "https://github.com/up/r.git" } }
    local objects = store(git, facts)
    objects:fetch_pr(7, { head = sha(1) }, function() end)
    eq("https://github.com/up/r.git", git.fetches[1].remote)
  end)

  it("answers a failed fetch as is and notifies nothing (the user's action shows it)", function()
    local git = fake_git({ auto = true })
    local objects, backgrounds = store(git)
    local got, cb = answers()
    objects:fetch_pr(7, { head = sha(1), base = sha(2) }, cb)
    eq(1, #got)
    eq(false, got[1].ok)
    eq("fetch_failed", got[1].error.kind)
    eq({}, backgrounds)
  end)

  it("answers a failed ref read as is, with no fetch", function()
    local git = fake_git({ auto = true })
    local failure = { kind = "local_failed", op = "read_ref", detail = "timed out" }
    git.read_ref = function(_, cb)
      cb(err(failure))
    end
    local objects = store(git)
    local got, cb = answers()
    objects:fetch_pr(7, { head = sha(1) }, cb)
    eq({ err(failure) }, got)
    eq(0, #git.fetches)
  end)

  it("records the OIDs even when no fetch was needed: a later miss refetches exactly them", function()
    local git = fake_git({ auto = true })
    git.refs[pr_ref(7)], git.refs[base_ref(7)] = sha(1), sha(2)
    git.origin[sha(1)], git.origin[sha(2)] = true, true
    local objects = store(git)
    objects:fetch_pr(7, { head = sha(1), base = sha(2) }, function() end)
    eq(0, #git.fetches)
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    eq({ ok("show answered") }, got)
    eq(1, #git.fetches)
    eq(sorted({ sha(2) .. ":" .. base_ref(7), sha(1) .. ":" .. pr_ref(7) }), specs_of(git.fetches[1]))
  end)

  it("a later head-only record replaces the head and base whole: a miss refetches no stale base", function()
    for name, record_head_only in pairs({
      fetch_pr = function(objects)
        objects:fetch_pr(7, { head = sha(3) }, function() end)
      end,
      sync_heads = function(objects)
        objects:sync_heads({ { pr = 7, head = sha(3) } }, function() end)
      end,
    }) do
      local git = fake_git({ auto = true })
      for i = 1, 3 do
        git.origin[sha(i)] = true
      end
      local objects = store(git)
      objects:fetch_pr(7, { head = sha(1), base = sha(2) }, function() end)
      record_head_only(objects)
      git.objects = {} -- gone locally (pruned, gc'd)
      git.fetches = {}
      local got, cb = answers()
      objects:reads(need().pr(7)).show(sha(3), "a.lua", cb)
      eq({ ok("show answered") }, got, name)
      eq({ { remote = "origin", specs = { { oid = sha(3), ref = pr_ref(7) } } } }, git.fetches, name)
    end
  end)
end)

-- read_objects (FR-074, AD-22) ---------------------------------------------------------------------------

describe("read_objects", function()
  it("runs an answering read once and fetches nothing", function()
    local git = fake_git({ auto = true })
    git.objects[sha(1)] = true
    local objects = store(git)
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    eq({ ok("show answered") }, got)
    eq(1, git.read_count("show"))
    eq(0, #git.fetches)
  end)

  it("pr: a miss refetches the recorded head and base in one user fetch and re-runs the read once", function()
    local git = fake_git({ auto = true })
    git.origin[sha(1)], git.origin[sha(2)] = true, true
    git.refs[pr_ref(7)], git.refs[base_ref(7)] = sha(1), sha(2) -- refs present, objects gone
    local objects = store(git)
    objects:fetch_pr(7, { head = sha(1), base = sha(2) }, function() end)
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    eq({ ok("show answered") }, got)
    eq(2, git.read_count("show"))
    eq(1, #git.fetches)
    eq(sorted({ sha(2) .. ":" .. base_ref(7), sha(1) .. ":" .. pr_ref(7) }), specs_of(git.fetches[1]))
  end)

  it("oids: a miss fetches each OID to refs/lookout/commit/<oid> and re-runs the read once", function()
    local git = fake_git({ auto = true })
    git.origin[sha(5)], git.origin[sha(6)] = true, true
    local objects = store(git)
    local got, cb = answers()
    local n = need().oids({ sha(5), sha(6) }).value
    objects:reads(n).merge_base(sha(5), sha(6), cb)
    eq({ ok("merge_base answered") }, got)
    eq(2, git.read_count("merge_base"))
    eq(1, #git.fetches)
    eq(sorted({ sha(5) .. ":" .. commit_ref(sha(5)), sha(6) .. ":" .. commit_ref(sha(6)) }), specs_of(git.fetches[1]))
  end)

  it("pr_oids: a miss fetches the recorded head and base and each OID in one fetch", function()
    local git = fake_git({ auto = true })
    for i = 1, 3 do
      git.origin[sha(i)] = true
    end
    local objects = store(git)
    objects:fetch_pr(7, { head = sha(1), base = sha(2) }, function() end)
    git.objects = {} -- gone locally after the fetch (pruned, gc'd)
    git.fetches = {}
    local got, cb = answers()
    objects:reads(need().pr_oids(7, { sha(3) }).value).rev_list_count(sha(3), sha(1), cb)
    eq({ ok("rev_list_count answered") }, got)
    eq(1, #git.fetches)
    eq(
      sorted({ sha(2) .. ":" .. base_ref(7), sha(1) .. ":" .. pr_ref(7), sha(3) .. ":" .. commit_ref(sha(3)) }),
      specs_of(git.fetches[1])
    )
  end)

  it("a second miss answers object_missing{sha, pr}, logged and left to its asker to show", function()
    local git = fake_git({ auto = true })
    git.origin[sha(1)] = true
    local objects, backgrounds, logged = store(git)
    objects:fetch_pr(7, { head = sha(1) }, function() end)
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(4), "a.lua", cb) -- origin serves the head, not sha(4)
    local missing = { kind = "object_missing", sha = sha(4), pr = 7 }
    eq({ err(missing) }, got)
    eq(2, git.read_count("show"))
    eq(2, #git.fetches) -- fetch_pr's and the one refetch
    eq({}, backgrounds)
    eq({ describe_error(missing) }, logged)
  end)

  it("a failed refetch answers object_missing without re-running the read", function()
    local git = fake_git({ auto = true })
    local objects, backgrounds = store(git)
    objects:fetch_pr(7, { head = sha(1), base = sha(2) }, function() end) -- origin serves neither
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    eq({ err({ kind = "object_missing", sha = sha(1), pr = 7, cause = not_served(1) }) }, got)
    eq(1, git.read_count("show"))
    eq({}, backgrounds)
  end)

  it("a failed refetch logs its fetch error, the cause, before the object_missing line", function()
    local git = fake_git()
    local objects, backgrounds, logged = store(git)
    objects:fetch_pr(7, { head = sha(1) }, function() end)
    git.land(ok(nil))
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    local cause = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "fatal: unable to access 'https://github.com/o/r/': Could not resolve host" }
    git.land(err(cause))
    local missing = { kind = "object_missing", sha = sha(1), pr = 7, cause = cause.detail }
    eq({ err(missing) }, got)
    eq({}, backgrounds)
    eq({ describe_error(cause), describe_error(missing) }, logged)
  end)

  it("pr with no recorded OIDs answers object_missing with no fetch", function()
    local git = fake_git({ auto = true })
    local objects, _, logged = store(git)
    local got, cb = answers()
    objects:reads(need().pr(9)).show(sha(1), "a.lua", cb)
    local missing = { kind = "object_missing", sha = sha(1), pr = 9 }
    eq({ err(missing) }, got)
    eq(0, #git.fetches)
    eq({ describe_error(missing) }, logged)
  end)

  it("pr_oids with no recorded PR still fetches its OIDs and answers", function()
    local git = fake_git({ auto = true })
    git.origin[sha(3)] = true
    local got, cb = answers()
    store(git):reads(need().pr_oids(9, { sha(3) }).value).show(sha(3), "a.lua", cb)
    eq({ ok("show answered") }, got)
    eq({ sha(3) .. ":" .. commit_ref(sha(3)) }, specs_of(git.fetches[1]))
  end)

  it("oids: object_missing names no PR", function()
    local git = fake_git({ auto = true })
    local got, cb = answers()
    store(git):reads(need().oids({ sha(5) }).value).show(sha(5), "a.lua", cb)
    eq({ err({ kind = "object_missing", sha = sha(5), cause = not_served(5) }) }, got)
  end)

  it("a timeout or other failure of the read is answered as is: no refetch, no notice", function()
    for _, failure in ipairs({
      { kind = "local_failed", op = "show", detail = "timed out after 10000 ms" },
      { kind = "fetch_failed", from = "remote", op = "show", detail = "timed out" },
    }) do
      local git = fake_git({ auto = true })
      git.answers.show = function()
        return err(failure)
      end
      local objects, backgrounds = store(git)
      objects:fetch_pr(7, { head = sha(1) }, function() end)
      git.fetches = {}
      local got, cb = answers()
      objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
      eq({ err(failure) }, got)
      eq(1, git.read_count("show"))
      eq(0, #git.fetches)
      eq({}, backgrounds)
    end
  end)

  it("a refetch lost to another process's ref lock re-runs the read once, which answers", function()
    local git = fake_git()
    local objects = store(git)
    objects:fetch_pr(7, { head = sha(1) }, function() end)
    git.land(ok(nil))
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    eq(2, #git.fetches)
    git.objects[sha(1)] = true -- the other process's fetch brought it
    git.land(err({
      kind = "fetch_failed",
      from = "remote",
      op = "fetch",
      detail = "error: cannot lock ref 'refs/lookout/pr/7': Unable to create '/repo/.git/refs/lookout/pr/7.lock': File exists.",
    }))
    eq({ ok("show answered") }, got)
    eq(2, git.read_count("show"))
  end)

  it("a refetch lost to a ref lock whose re-run still misses answers object_missing", function()
    local git = fake_git()
    local objects = store(git)
    objects:fetch_pr(7, { head = sha(1) }, function() end)
    git.land(ok(nil))
    local got, cb = answers()
    objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    local locked = "fatal: Unable to create '/repo/.git/packed-refs.lock': File exists."
    git.land(err({ kind = "fetch_failed", from = "remote", op = "fetch", detail = locked }))
    eq({ err({ kind = "object_missing", sha = sha(1), pr = 7, cause = locked }) }, got)
    eq(2, git.read_count("show"))
  end)
end)

-- reads(need) ------------------------------------------------------------------------------------------------

describe("reads", function()
  it("passes each method's arguments, optional ones absent included, to the GitPort's method", function()
    local git = fake_git({ auto = true })
    for i = 1, 2 do
      git.objects[sha(i)] = true
    end
    local objects = store(git)
    local reads = objects:reads(need().oids({ sha(1), sha(2) }).value)
    local calls = {
      show = { sha(1), "a.lua" },
      diff = { sha(1), nil, { "a.lua" }, 0 },
      diff_files = { sha(1), sha(2) },
      log = { sha(1) .. ".." .. sha(2), { first_parent = true } },
      merge_base = { sha(1), sha(2) },
      rev_list_count = { sha(1), sha(2) },
      is_ancestor = { sha(1), sha(2) },
      check_attr = { sha(1), { "a.lua", "b.lua" } },
      blame_line = { nil, "a.lua", 3, { "x" } },
    }
    for _, name in ipairs(READ_METHODS) do
      local got, cb = answers()
      local args = vim.deepcopy(calls[name])
      args[ARITY[name] + 1] = cb
      reads[name](unpack(args, 1, ARITY[name] + 1))
      eq({ ok(name .. " answered") }, got, name)
      local last = git.reads[#git.reads]
      eq(name, last.name)
      eq(ARITY[name], last.n, name .. " argument count")
      for i = 1, ARITY[name] do
        eq(calls[name][i], last.args[i], name .. " argument " .. i)
      end
    end
  end)

  it("every method refetches on object_missing", function()
    for _, name in ipairs(READ_METHODS) do
      local git = fake_git({ auto = true })
      git.origin[sha(1)] = true
      local objects = store(git)
      local got, cb = answers()
      local args = {
        show = { sha(1), "a.lua" },
        diff = { sha(1), nil, { "a.lua" }, 3 },
        diff_files = { sha(1), nil },
        log = { sha(1), {} },
        merge_base = { sha(1), sha(1) },
        rev_list_count = { sha(1), sha(1) },
        is_ancestor = { sha(1), sha(1) },
        check_attr = { sha(1), { "a.lua" } },
        blame_line = { sha(1), "a.lua", 1, nil },
      }
      local a, n = args[name], ARITY[name]
      a[n + 1] = cb
      objects:reads(need().oids({ sha(1) }).value)[name](unpack(a, 1, n + 1))
      eq({ ok(name .. " answered") }, got, name)
      eq(1, #git.fetches, name)
      eq(2, git.read_count(name), name)
    end
  end)

  it("raises when the last argument is not a callback (the caller's defect)", function()
    local objects = store(fake_git({ auto = true }))
    raises(function()
      objects:reads(need().pr(1)).show(sha(1), "a.lua")
    end, "callback")
  end)
end)

-- The fetch queue (AD-23) --------------------------------------------------------------------------------------

describe("the fetch queue", function()
  it("identical misses join one fetch, and each re-runs its own read once", function()
    local git = fake_git()
    git.origin[sha(1)] = true
    local objects = store(git)
    objects:fetch_pr(7, { head = sha(1) }, function() end)
    git.land(ok(nil)) -- the ref, not the object
    local got, cb = answers()
    for _ = 1, 3 do
      objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    end
    eq(2, #git.fetches)
    eq(1, git.in_flight)
    git.drain()
    eq({ ok("show answered"), ok("show answered"), ok("show answered") }, got)
    eq(2, #git.fetches)
    eq(6, git.read_count("show"))
  end)

  it("a failed joined refetch answers object_missing to every joiner", function()
    local git = fake_git()
    local objects = store(git)
    objects:fetch_pr(7, { head = sha(1) }, function() end)
    git.land(ok(nil))
    local got, cb = answers()
    for _ = 1, 2 do
      objects:reads(need().pr(7)).show(sha(1), "a.lua", cb)
    end
    git.drain() -- origin does not serve sha(1)
    local missing = { kind = "object_missing", sha = sha(1), pr = 7, cause = not_served(1) }
    eq({ err(missing), err(missing) }, got)
    eq(2, #git.fetches)
  end)

  ---Two reads of sha(1) started together, held by git: the first misses, `first_fetch` ends its refetch,
  ---and only then does the second miss. Answers the fake, the store and what the reads answered.
  ---@param first_fetch lookout.Result?  nil: what origin serves
  local function late_miss(first_fetch)
    local git, held = fake_git(), {}
    git.origin[sha(1)] = true
    local missed = git.show
    git.show = function(rev, path, cb) -- git judged the object before the fetch; its answer is held
      missed(rev, path, function(r)
        held[#held + 1] = function()
          cb(r)
        end
      end)
    end
    local objects = store(git)
    local reads = objects:reads(need().oids({ sha(1) }).value)
    local got, cb = answers()
    reads.show(sha(1), "a.lua", cb)
    reads.show(sha(1), "b.lua", cb)
    git.show = missed -- every later read answers at once
    held[1]()
    eq(1, #git.fetches, "the first miss refetches")
    git.land(first_fetch)
    eq(1, #got, "the first read answered")
    held[2]()
    return git, objects, got
  end

  it("a read that misses after a fetch of its set ended, started before that end, takes its answer", function()
    local git, _, got = late_miss()
    eq(1, #git.fetches, "one refetch for both reads")
    eq({ ok("show answered"), ok("show answered") }, got)
    eq(4, git.read_count("show"), "each read ran once and once again")
  end)

  it("such a read takes a failed fetch's answer too", function()
    local git, _, got = late_miss(err({ kind = "fetch_failed", from = "remote", op = "fetch", detail = "timed out" }))
    eq(1, #git.fetches, "one refetch for both reads")
    local missing = err({ kind = "object_missing", sha = sha(1), cause = "timed out" })
    eq({ missing, missing }, got)
  end)

  it("a read started after that fetch ended refetches afresh", function()
    local git, objects, got = late_miss()
    git.objects = {}
    objects:reads(need().oids({ sha(1) }).value).show(sha(1), "a.lua", function(r)
      got[#got + 1] = r
    end)
    eq(2, #git.fetches)
    git.land()
    eq(ok("show answered"), got[3])
  end)

  it("different sets are serialized: one git fetch at a time, in request order", function()
    local git = fake_git()
    for i = 1, 3 do
      git.origin[sha(i)] = true
    end
    local objects = store(git)
    local got, cb = answers()
    objects:fetch_pr(1, { head = sha(1) }, cb)
    objects:fetch_pr(2, { head = sha(2) }, cb)
    objects:fetch_pr(3, { head = sha(3) }, cb)
    eq(1, #git.fetches)
    git.land()
    eq(2, #git.fetches)
    eq({ sha(2) .. ":" .. pr_ref(2) }, specs_of(git.fetches[2]))
    git.drain()
    eq(3, #git.fetches)
    eq(1, git.most_in_flight)
    eq({ ok(nil), ok(nil), ok(nil) }, got)
  end)

  it("a fetch_pr queued behind a 3-batch sync_heads starts right after the batch in flight", function()
    local git = fake_git()
    local changed = {}
    for i = 1, 120 do
      git.origin[sha(i)] = true
      changed[i] = { pr = i, head = sha(i) }
    end
    git.origin[sha(500)] = true
    local objects = store(git)
    local synced, sync_cb = answers()
    objects:sync_heads(changed, sync_cb)
    eq(1, #git.fetches)
    local fetched, pr_cb = answers()
    objects:fetch_pr(500, { head = sha(500) }, pr_cb)
    git.land()
    eq(2, #git.fetches)
    eq({ sha(500) .. ":" .. pr_ref(500) }, specs_of(git.fetches[2]))
    git.land()
    eq({ ok(nil) }, fetched)
    git.drain()
    eq(4, #git.fetches)
    eq({ ok(nil) }, synced)
    eq(1, git.most_in_flight)
  end)

  it("a user request joining a queued background set runs it before the other queued batches", function()
    local git = fake_git()
    local changed = {}
    for i = 1, 101 do
      git.origin[sha(i)] = true
      changed[i] = { pr = i, head = sha(i) }
    end
    local objects = store(git)
    objects:sync_heads(changed, function() end) -- batches of 50, 50 and 1 (PR 101's head)
    local got, cb = answers()
    objects:reads(need().pr(101)).show(sha(101), "a.lua", cb) -- its refetch set is the third batch
    eq(1, #git.fetches)
    git.land()
    eq({ sha(101) .. ":" .. pr_ref(101) }, specs_of(git.fetches[2]))
    git.land()
    eq({ ok("show answered") }, got)
    git.drain()
    eq(3, #git.fetches)
  end)
end)

-- sync_heads (FR-103) -------------------------------------------------------------------------------------------

describe("sync_heads", function()
  it("fetches 120 changed heads in background batches of 50, 50 and 20 and answers once after all", function()
    local git = fake_git({ auto = true })
    local changed = {}
    for i = 1, 120 do
      git.origin[sha(i)] = true
      changed[i] = { pr = i, head = sha(i) }
    end
    local objects = store(git)
    local got, cb = answers()
    objects:sync_heads(changed, cb)
    eq({ ok(nil) }, got)
    eq({ 50, 50, 20 }, vim.tbl_map(function(f)
      return #f.specs
    end, git.fetches))
    for i = 1, 120 do
      eq(sha(i), git.refs[pr_ref(i)])
    end
  end)

  it("skips heads whose ref is already at the OID, and fetches nothing when all are", function()
    local git = fake_git({ auto = true })
    git.origin[sha(2)] = true
    git.refs[pr_ref(1)] = sha(1)
    local objects = store(git)
    local got, cb = answers()
    objects:sync_heads({ { pr = 1, head = sha(1) }, { pr = 2, head = sha(2) } }, cb)
    eq({ ok(nil) }, got)
    eq({ { remote = "origin", specs = { { oid = sha(2), ref = pr_ref(2) } } } }, git.fetches)
    objects:sync_heads({ { pr = 1, head = sha(1) }, { pr = 2, head = sha(2) } }, cb)
    eq(1, #git.fetches)
    eq({ ok(nil), ok(nil) }, got, "the call with nothing to fetch answers too")
  end)

  it("answers at once with no git call when nothing changed", function()
    local git = fake_git({ auto = true })
    git.list_refs = function()
      error("no git call expected")
    end
    local got, cb = answers()
    store(git):sync_heads({}, cb)
    eq({ ok(nil) }, got)
  end)

  it("records the heads: a later miss refetches the PR's head", function()
    local git = fake_git({ auto = true })
    git.origin[sha(4)] = true
    git.refs[pr_ref(4)] = sha(4) -- at its OID, so sync_heads fetches nothing
    local objects = store(git)
    objects:sync_heads({ { pr = 4, head = sha(4) } }, function() end)
    local got, cb = answers()
    objects:reads(need().pr(4)).show(sha(4), "a.lua", cb)
    eq({ ok("show answered") }, got)
    eq({ sha(4) .. ":" .. pr_ref(4) }, specs_of(git.fetches[1]))
  end)

  it("logs a failed batch and answers it, its caller's to show; the other batches still run", function()
    local git = fake_git({ auto = true })
    local changed = {}
    for i = 1, 60 do
      git.origin[sha(i)] = i > 50 or nil -- the first batch fails, the second lands
      changed[i] = { pr = i, head = sha(i) }
    end
    local objects, backgrounds, logged = store(git)
    local got, cb = answers()
    objects:sync_heads(changed, cb)
    eq(2, #git.fetches)
    eq(1, #got)
    eq("fetch_failed", got[1].error.kind)
    eq(nil, got[1].shown, "the refresh it is part of shows it")
    eq({}, backgrounds)
    eq({ describe_error(got[1].error) }, logged)
    eq(sha(60), git.refs[pr_ref(60)])
  end)

  it("logs every failed batch, not only the first, and answers the first", function()
    local git = fake_git({ auto = true })
    local changed = {}
    for i = 1, 120 do
      git.origin[sha(i)] = i > 100 or nil -- the first two batches fail, the third lands
      changed[i] = { pr = i, head = sha(i) }
    end
    local objects, backgrounds, logged = store(git)
    local got, cb = answers()
    objects:sync_heads(changed, cb)
    eq(3, #git.fetches)
    eq(1, #got)
    eq({}, backgrounds)
    eq(2, #logged)
    eq(describe_error(got[1].error), logged[1])
    truthy(logged[1] ~= logged[2], "the second batch's failure is its own")
    eq(sha(120), git.refs[pr_ref(120)])
  end)

  it("a batch whose git fetch raised, already surfaced, does not hide another batch's failure", function()
    local git = fake_git({ auto = true })
    local changed = {}
    for i = 1, 60 do
      changed[i] = { pr = i, head = sha(i) } -- origin has none of them
    end
    local fetch = git.fetch
    git.fetch = function()
      git.fetch = fetch
      error("fetch exploded")
    end
    local objects, backgrounds, logged = store(git)
    local got, cb = answers()
    surfaced_once(surfaced_by(function()
      objects:sync_heads(changed, cb)
    end), "fetch exploded")
    eq({ "fetch_failed" }, { got[1].error.kind })
    eq(nil, got[1].shown, "still to be shown")
    eq({}, backgrounds)
    eq(2, #logged, "the defect and the failure")
  end)

  it("logs a failed ref listing and answers it, with no fetch", function()
    local git = fake_git({ auto = true })
    local failure = { kind = "local_failed", op = "list_refs", detail = "timed out" }
    git.list_refs = function(_, cb)
      cb(err(failure))
    end
    local objects, backgrounds, logged = store(git)
    local got, cb = answers()
    objects:sync_heads({ { pr = 1, head = sha(1) } }, cb)
    eq({ err(failure) }, got)
    eq({}, backgrounds)
    eq({ describe_error(failure) }, logged)
    eq(0, #git.fetches)
  end)
end)

-- Retention: pin, its lease, pinned ---------------------------------------------------------------------------

describe("pin", function()
  it("a PR is pinned until its lease is released", function()
    local objects = store(fake_git())
    eq(false, objects:pinned(7))
    local release = objects:pin(need().pr(7))
    eq(true, objects:pinned(7))
    release()
    eq(false, objects:pinned(7))
  end)

  it("a lease lets go of its own pin alone, once: called twice it leaves another tab's", function()
    local objects = store(fake_git())
    local one, other = objects:pin(need().pr(7)), objects:pin(need().pr(7))
    one()
    one()
    eq(true, objects:pinned(7))
    other()
    eq(false, objects:pinned(7))
  end)

  it("pr_oids pins the PR; oids pins no PR", function()
    local objects = store(fake_git())
    objects:pin(need().pr_oids(7, { sha(1) }).value)
    objects:pin(need().oids({ sha(2) }).value)
    eq(true, objects:pinned(7))
    eq(false, objects:pinned(2))
  end)

  it("a need repeating an OID holds it once, and its lease lets go of it whole", function()
    local git = fake_git({ auto = true })
    git.refs[commit_ref(sha(1))] = sha(1)
    local objects = store(git)
    local release = objects:pin({ kind = "pr_oids", pr = 7, oids = { sha(1), sha(1) } })
    release()
    eq(false, objects:pinned(7))
    local got, cb = answers()
    objects:prune(index_of({}, 1), cb)
    eq({ ok(nil) }, got)
    eq(nil, git.refs[commit_ref(sha(1))])
  end)

  it("property: whatever leases are released, and however often, a PR is pinned exactly while one of its own is out", function()
    property(function(rand)
      local prs, releases = {}, {}
      for i = 1, rand(1, 8) do
        prs[i] = rand(1, 3)
      end
      for i = 1, rand(0, 12) do
        releases[i] = rand(1, #prs)
      end
      return { prs = prs, releases = releases }
    end, function(c)
      local objects = store(fake_git())
      local leases, out = {}, {}
      for i, pr in ipairs(c.prs) do
        leases[i], out[i] = objects:pin(need().pr(pr)), pr
      end
      for _, i in ipairs(c.releases) do
        leases[i]()
        out[i] = nil
      end
      for pr = 1, 3 do
        eq(vim.list_contains(vim.tbl_values(out), pr), objects:pinned(pr), "#" .. pr)
      end
    end)
  end)
end)

-- prune(index) (AD-14) -----------------------------------------------------------------------------------------

describe("prune", function()
  local function seeded()
    local git = fake_git({ auto = true })
    for _, n in ipairs({ 1, 2, 3 }) do
      git.refs[pr_ref(n)] = sha(100 + n)
      git.refs[base_ref(n)] = sha(200 + n)
      git.refs[reviewed_ref(n)] = sha(300 + n)
    end
    git.refs[commit_ref(sha(401))] = sha(401)
    git.refs[commit_ref(sha(402))] = sha(402)
    git.refs["refs/lookout/last-look/main"] = sha(500)
    return git
  end

  local function deleted(git)
    local refs = vim.tbl_map(function(d)
      return d.ref
    end, git.deletes)
    table.sort(refs)
    return refs
  end

  it("CAS-deletes unpinned pr, base and commit refs of PRs not in the index", function()
    local git = seeded()
    local objects = store(git)
    local got, cb = answers()
    objects:prune(index_of({ 1 }, 5), cb) -- incomplete index: reviewed refs stay
    eq({ ok(nil) }, got)
    eq(sorted({ pr_ref(2), base_ref(2), pr_ref(3), base_ref(3), commit_ref(sha(401)), commit_ref(sha(402)) }), deleted(git))
    for _, d in ipairs(git.deletes) do
      truthy(d.old ~= nil, "a delete without its old value: " .. d.ref)
    end
    eq(sha(101), git.refs[pr_ref(1)])
    eq(sha(500), git.refs["refs/lookout/last-look/main"])
  end)

  it("keeps the refs of pinned PRs and pinned OIDs", function()
    local git = seeded()
    local objects = store(git)
    objects:pin(need().pr_oids(2, { sha(401) }).value)
    objects:prune(index_of({ 1 }, 5), function() end)
    eq(sorted({ pr_ref(3), base_ref(3), commit_ref(sha(402)) }), deleted(git))
  end)

  it("deletes reviewed refs only of PRs a complete index proves closed", function()
    local git = seeded()
    local objects = store(git)
    objects:pin(need().pr(2))
    objects:prune(index_of({ 1 }), function() end)
    eq(
      sorted({ pr_ref(3), base_ref(3), commit_ref(sha(401)), commit_ref(sha(402)), reviewed_ref(2), reviewed_ref(3) }),
      deleted(git)
    )
    eq(sha(301), git.refs[reviewed_ref(1)])
  end)

  it("forgets the recorded OIDs of pruned PRs, so a later miss has nothing to refetch", function()
    local git = fake_git({ auto = true })
    git.origin[sha(1)] = true
    local objects = store(git)
    objects:fetch_pr(2, { head = sha(1) }, function() end)
    objects:prune(index_of({}, 3), function() end)
    git.objects = {}
    git.fetches = {}
    local got, cb = answers()
    objects:reads(need().pr(2)).show(sha(1), "a.lua", cb)
    eq({ err({ kind = "object_missing", sha = sha(1), pr = 2 }) }, got)
    eq(0, #git.fetches)
  end)

  it("passes a failed delete to background, answers it, and still runs the other deletes", function()
    local git = seeded()
    git.fail_delete[pr_ref(2)] = true
    local objects, backgrounds = store(git)
    local got, cb = answers()
    objects:prune(index_of({ 1, 3 }, 5), cb)
    eq(1, #got)
    eq("local_failed", got[1].error.kind)
    eq({ got[1].error }, backgrounds)
    eq(nil, git.refs[base_ref(2)])
  end)

  it("logs and passes every failed delete to background, not only the first, and answers the first", function()
    local git = seeded()
    git.fail_delete[pr_ref(2)], git.fail_delete[pr_ref(3)] = true, true
    local objects, backgrounds, logged = store(git)
    local got, cb = answers()
    objects:prune(index_of({ 1 }, 5), cb)
    local function failed(ref)
      return { kind = "local_failed", op = "delete_ref", detail = "cannot lock ref " .. ref }
    end
    eq({ shown_err(failed(pr_ref(2))) }, got)
    eq({ failed(pr_ref(2)), failed(pr_ref(3)) }, backgrounds)
    eq({ describe_error(failed(pr_ref(2))), describe_error(failed(pr_ref(3))) }, logged)
    eq(nil, git.refs[base_ref(3)])
  end)

  it("deletes one ref at a time", function()
    local git = seeded()
    local held = {}
    git.delete_ref = function(ref, old, cb)
      held[#held + 1] = function()
        git.refs[ref] = nil
        cb(ok(nil))
      end
    end
    local objects = store(git)
    local got, cb = answers()
    objects:prune(index_of({}, 5), cb)
    local runs = 0
    while #held > 0 do
      eq(1, #held)
      table.remove(held, 1)()
      runs = runs + 1
    end
    eq(8, runs)
    eq({ ok(nil) }, got)
  end)

  it("a need pinned while the prune runs keeps its refs not deleted yet", function()
    local git = seeded()
    local objects = store(git)
    local working = git.delete_ref
    git.delete_ref = function(ref, old, cb)
      git.delete_ref = working
      objects:pin(need().pr_oids(3, { sha(402) }).value) -- a tab opened during the first delete
      working(ref, old, cb)
    end
    local got, cb = answers()
    objects:prune(index_of({ 1 }, 5), cb)
    eq({ ok(nil) }, got)
    eq({ sha(103), sha(203), sha(402) }, { git.refs[pr_ref(3)], git.refs[base_ref(3)], git.refs[commit_ref(sha(402))] })
    eq(sorted({ pr_ref(2), base_ref(2), commit_ref(sha(401)) }), deleted(git))
  end)
end)

-- drop_reviewed --------------------------------------------------------------------------------------------------

describe("drop_reviewed", function()
  it("CAS-deletes the PR's reviewed ref at its current value", function()
    local git = fake_git({ auto = true })
    git.refs[reviewed_ref(7)] = sha(1)
    local got, cb = answers()
    store(git):drop_reviewed(7, cb)
    eq({ ok(nil) }, got)
    eq({ { ref = reviewed_ref(7), old = sha(1) } }, git.deletes)
  end)

  it("answers at once with no delete when there is no ref", function()
    local git = fake_git({ auto = true })
    local got, cb = answers()
    store(git):drop_reviewed(7, cb)
    eq({ ok(nil) }, got)
    eq({}, git.deletes)
  end)

  it("passes a failed delete to background and answers it", function()
    local git = fake_git({ auto = true })
    git.refs[reviewed_ref(7)] = sha(1)
    git.fail_delete[reviewed_ref(7)] = true
    local objects, backgrounds, logged = store(git)
    local got, cb = answers()
    objects:drop_reviewed(7, cb)
    eq("local_failed", got[1].error.kind)
    eq({ got[1].error }, backgrounds)
    eq({ describe_error(got[1].error) }, logged)
  end)
end)

-- Defects (FR-032, NFR-021) ---------------------------------------------------------------------------------------

describe("a defect", function()
  ---Fails unless got is one local_failed{op} naming the defect on one line.
  local function answered_defect(got, op, defect)
    eq(1, #got, op .. ": answers")
    local e = got[1].error or {}
    eq({ false, "local_failed", op }, { got[1].ok, e.kind, e.op })
    truthy(e.detail:find(defect, 1, true), e.detail)
    eq(nil, e.detail:find("\n", 1, true), e.detail)
  end

  ---Each flow: how it starts, every git method it calls itself, and its answer's value (nil: none).
  local FLOWS = {
    fetch_pr = {
      ports = { "read_ref" },
      start = function(objects, cb)
        objects:fetch_pr(1, { head = sha(1) }, cb)
      end,
    },
    sync_heads = {
      ports = { "list_refs" },
      start = function(objects, cb)
        objects:sync_heads({ { pr = 1, head = sha(1) } }, cb)
      end,
    },
    prune = {
      ports = { "list_refs", "delete_ref" },
      start = function(objects, cb)
        objects:prune(index_of({}), cb)
      end,
    },
    read = {
      ports = { "show" },
      value = "show answered",
      start = function(objects, cb)
        objects:reads(need().oids({ sha(1) }).value).show(sha(1), "a.lua", cb)
      end,
    },
    drop_reviewed = {
      ports = { "read_ref", "delete_ref" },
      start = function(objects, cb)
        objects:drop_reviewed(9, cb)
      end,
    },
  }

  local function world()
    local git = fake_git({ auto = true })
    git.origin[sha(1)] = true
    git.refs[pr_ref(9)], git.refs[reviewed_ref(9)] = sha(9), sha(9)
    return git
  end

  it("AS-028: raised by a git port before the answer answers local_failed{op} once and surfaces once", function()
    for op, flow in pairs(FLOWS) do
      for _, port in ipairs(flow.ports) do
        local git = world()
        git[port] = function()
          error(port .. " exploded")
        end
        local objects = store(git)
        local got, cb = answers()
        local surfaced = surfaced_by(function()
          flow.start(objects, cb)
        end)
        answered_defect(got, "objects." .. op, port .. " exploded")
        surfaced_once(surfaced, port .. " exploded")
      end
    end
  end)

  ---Fails unless line is defect's with its traceback.
  local function logged_defect(line, defect)
    truthy(line:find(defect, 1, true), line)
    truthy(line:find("stack traceback", 1, true), line)
  end

  it("raised by a git port in any operation is logged once with its traceback and not passed to background", function()
    for op, flow in pairs(FLOWS) do
      for _, port in ipairs(flow.ports) do
        local git = world()
        git[port] = function()
          error(port .. " exploded")
        end
        local objects, backgrounds, logged = store(git)
        surfaced_by(function()
          flow.start(objects, function() end)
        end)
        eq(1, #logged, op .. ": " .. vim.inspect(logged))
        logged_defect(logged[1], port .. " exploded")
        eq({}, backgrounds, op)
      end
    end
  end)

  it("raised by a git fetch is logged once with its traceback and never passed to background: it already surfaced", function()
    local function exploding()
      local git = world()
      git.fetch = function()
        error("fetch exploded")
      end
      return store(git)
    end

    local objects, backgrounds, logged = exploding()
    local got, cb = answers()
    surfaced_by(function()
      FLOWS.fetch_pr.start(objects, cb)
    end)
    answered_defect(got, "objects.fetch", "fetch exploded")
    eq(nil, got[1].shown, "fetch_pr's failure is its caller's to show")
    eq(1, #logged, vim.inspect(logged))
    logged_defect(logged[1], "fetch exploded")
    eq({}, backgrounds)

    objects, backgrounds, logged = exploding()
    got, cb = answers()
    local surfaced = surfaced_by(function()
      FLOWS.sync_heads.start(objects, cb)
    end)
    answered_defect(got, "objects.fetch", "fetch exploded")
    eq(true, got[1].shown, "the caller shows it no more")
    surfaced_once(surfaced, "fetch exploded")
    eq({}, backgrounds)
    eq(1, #logged, vim.inspect(logged))
    logged_defect(logged[1], "fetch exploded")
  end)

  it("raised by the git fetch of a read's refetch answers object_missing, the defect logged and surfaced once", function()
    local git = world()
    git.fetch = function()
      error("fetch exploded")
    end
    local objects, backgrounds, logged = store(git)
    local got, cb = answers()
    local surfaced = surfaced_by(function()
      FLOWS.read.start(objects, cb)
    end)
    local missing = got[1].error
    truthy(missing.cause:find("fetch exploded", 1, true), "the refetch's defect is the cause: " .. missing.cause)
    eq({ err({ kind = "object_missing", sha = sha(1), cause = missing.cause }) }, got)
    eq(1, git.read_count("show"), "a refetch that failed runs the read no more")
    surfaced_once(surfaced, "fetch exploded")
    eq(2, #logged, vim.inspect(logged))
    logged_defect(logged[1], "fetch exploded")
    eq(describe_error(missing), logged[2])
    eq({}, backgrounds)
  end)

  it("raised in the sync itself is answered as not shown, for the caller to show", function()
    local git = world()
    git.list_refs = function()
      error("list_refs exploded")
    end
    local got, cb = answers()
    surfaced_by(function()
      FLOWS.sync_heads.start(store(git), cb)
    end)
    answered_defect(got, "objects.sync_heads", "list_refs exploded")
    eq(nil, got[1].shown)
  end)

  it("raised by the caller on its answer surfaces once and answers nothing more", function()
    for op, flow in pairs(FLOWS) do
      local objects = store(world())
      local got = {}
      local surfaced = surfaced_by(function()
        flow.start(objects, function(r)
          got[#got + 1] = r
          error("caller defect")
        end)
      end)
      eq({ ok(flow.value) }, got, op)
      surfaced_once(surfaced, "caller defect")
    end
  end)

  it("AS-028: raised by a git fetch answers every request that joined it, surfaces once, and the queue runs on", function()
    local git = fake_git()
    git.origin[sha(1)], git.origin[sha(3)] = true, true
    local objects = store(git)
    objects:fetch_pr(1, { head = sha(1) }, function() end) -- in flight: the next ones queue
    local got, cb = answers()
    objects:fetch_pr(2, { head = sha(2) }, cb)
    objects:fetch_pr(2, { head = sha(2) }, cb)
    local later, later_cb = answers()
    objects:fetch_pr(3, { head = sha(3) }, later_cb)
    local working = git.fetch
    git.fetch = function()
      git.fetch = working
      error("fetch exploded")
    end
    local surfaced = surfaced_by(function()
      git.land()
      git.drain()
    end)
    answered_defect({ got[1] }, "objects.fetch", "fetch exploded")
    eq({ got[1], got[1] }, got)
    surfaced_once(surfaced, "fetch exploded")
    eq({ ok(nil) }, later, "the fetch queued behind the one that raised")
    eq(sha(3), git.refs[pr_ref(3)])
  end)

  it("AS-028: raised by the read run again after its refetch answers local_failed{objects.read} once and surfaces once", function()
    local git = fake_git()
    git.origin[sha(1)] = true
    local got, cb = answers()
    store(git):reads(need().oids({ sha(1) }).value).show(sha(1), "a.lua", cb)
    git.show = function()
      error("show exploded")
    end
    local surfaced = surfaced_by(git.land)
    answered_defect(got, "objects.read", "show exploded")
    surfaced_once(surfaced, "show exploded")
  end)

  it("raised by one request of a joined fetch does not keep the others from their answer", function()
    local git = fake_git()
    git.origin[sha(1)] = true
    local reads = store(git):reads(need().oids({ sha(1) }).value)
    reads.show(sha(1), "a.lua", function()
      error("caller defect")
    end)
    local got, cb = answers()
    reads.show(sha(1), "a.lua", cb)
    eq(1, #git.fetches, "both joined one fetch")
    surfaced_once(surfaced_by(git.land), "caller defect")
    eq({ ok("show answered") }, got)
  end)
end)

-- Random interleavings ---------------------------------------------------------------------------------------------

describe("random interleavings", function()
  it("never two fetches in flight, and every read and fetch answers exactly once", function()
    property(function(rand)
      local steps = {}
      for i = 1, rand(5, 40) do
        steps[i] = { op = rand(1, 5), pr = rand(1, 4), oid = rand(1, 6), served = rand(0, 1) == 1 }
      end
      return steps
    end, function(steps)
      local git = fake_git()
      local objects = store(git)
      local counts, started = {}, 0
      local function counter()
        started = started + 1
        local id = started
        counts[id] = 0
        return function()
          counts[id] = counts[id] + 1
        end
      end
      for _, s in ipairs(steps) do
        git.origin[sha(s.oid)] = s.served or nil
        if s.op == 1 then
          objects:fetch_pr(s.pr, { head = sha(s.oid), base = sha(s.pr) }, counter())
        elseif s.op == 2 then
          objects:sync_heads({ { pr = s.pr, head = sha(s.oid) } }, counter())
        elseif s.op == 3 then
          objects:reads(need().pr(s.pr)).show(sha(s.oid), "a.lua", counter())
        elseif s.op == 4 then
          objects:reads(need().pr_oids(s.pr, { sha(s.oid) }).value).show(sha(s.oid), "a.lua", counter())
        elseif #git.held > 0 then
          git.land()
        end
        truthy(git.in_flight <= 1, "two fetches in flight")
      end
      git.drain()
      truthy(git.most_in_flight <= 1, "two fetches in flight")
      for id = 1, started do
        eq(1, counts[id], "call " .. id .. " answered")
      end
    end)
  end)
end)

describe("the ObjectStores of two worktrees of one repository", function()
  ---Two stores over `git`, sharing what their Sessions share.
  local function two(git)
    local shared = require("lookout.shell.ports").repo_share()
    return store(git, nil, shared), (store(git, nil, shared))
  end

  it("a PR and an OID either one's tab holds are pinned for both, and neither's prune deletes their refs", function()
    local git = fake_git()
    git.refs = { [pr_ref(1)] = sha(1), [commit_ref(sha(2))] = sha(2), [pr_ref(3)] = sha(3) }
    local a, b = two(git)
    local release_pr, release_oid = a:pin(need().pr(1)), a:pin(need().oids({ sha(2) }).value)
    eq({ true, true }, { a:pinned(1), b:pinned(1) })
    local got, cb = answers()
    b:prune(index_of({}), cb)
    eq({ [pr_ref(1)] = sha(1), [commit_ref(sha(2))] = sha(2) }, git.refs)
    release_pr()
    release_oid()
    eq(false, b:pinned(1))
    b:prune(index_of({}), cb)
    eq({}, git.refs)
    eq({ ok(nil), ok(nil) }, got)
  end)

  it("that chose two GitHub repositories keep each PR of the same number apart: refs, pins, prunes and dropped heads", function()
    local git = fake_git({ auto = true })
    local shared = require("lookout.shell.ports").repo_share()
    local fork = { host = "github.com", owner = "fork", name = "r" }
    local theirs = require("support.refs").of(fork)
    local a = store(git, nil, shared)
    local b = store(git, vim.tbl_deep_extend("force", FACTS, { github = { repo = fork } }), shared)
    for i = 1, 4 do
      git.origin[sha(i)] = true
    end
    local got, cb = answers()
    a:fetch_pr(7, { head = sha(1), base = sha(2) }, cb)
    b:fetch_pr(7, { head = sha(3), base = sha(4) }, cb)
    git.refs[reviewed_ref(7)], git.refs[theirs.reviewed(7)] = sha(1), sha(3)
    a:pin(need().pr(7))
    eq({ true, false }, { a:pinned(7), b:pinned(7) }, "a hold is on one repository's #7")

    a:prune(index_of({}), cb) -- a's index says nothing of the fork's PRs
    eq({ sha(3), sha(4), sha(3) }, { git.refs[theirs.pr(7)], git.refs[theirs.base(7)], git.refs[theirs.reviewed(7)] }, "the fork's refs stay")
    b:prune(index_of({}), cb)
    eq({}, { git.refs[theirs.pr(7)], git.refs[theirs.base(7)], git.refs[theirs.reviewed(7)] }, "its own store prunes them")
    eq({ sha(1), sha(2) }, { git.refs[pr_ref(7)], git.refs[base_ref(7)] }, "a's pinned #7 stays")

    git.refs[reviewed_ref(7)] = sha(1)
    b:drop_reviewed(7, cb)
    eq(sha(1), git.refs[reviewed_ref(7)], "another repository's last-reviewed head is not dropped")
    eq({ ok(nil), ok(nil), ok(nil), ok(nil), ok(nil) }, got)
  end)

  it("fetch one at a time between them, and a user's fetch goes before its own store's batches when the turn comes", function()
    local git = fake_git()
    for i = 1, 60 do
      git.origin[sha(i)] = true
    end
    local a, b = two(git)
    local got, cb = answers()
    a:sync_heads({ { pr = 1, head = sha(1) } }, cb)
    b:sync_heads({ { pr = 2, head = sha(2) } }, cb)
    b:fetch_pr(3, { head = sha(3) }, cb)
    eq(1, #git.fetches)
    git.land()
    eq({ sha(3) .. ":" .. pr_ref(3) }, specs_of(git.fetches[2]))
    git.drain()
    eq({ 3, 1 }, { #git.fetches, git.most_in_flight })
    eq({ ok(nil), ok(nil), ok(nil) }, got)
  end)
end)
