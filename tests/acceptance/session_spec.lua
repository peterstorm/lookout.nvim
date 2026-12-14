-- CT-15: Session refresh, object fetching and its budget share (FR-074, FR-103; AD-14, AD-16, AD-22, AD-23).
--
-- Phase 3 builds no init.lua, so every testcase builds the Session the way `setup` will:
--   Session.for_dir(root, ports.session_ports(config), cb), the ObjectStore from session:objects(),
--   the event loop through vim.wait.
-- Real git runs behind the logging shim, GitHub is the stand-in gh on PATH, vim.notify and os.time are the
-- world's stand-ins; no lookout port is faked. Behavior cases use a temp repository with a bare origin,
-- budget cases the benchmark world (tests/support/bench.lua).
--
-- Production modules are required inside each testcase (a missing one fails that testcase, not the file).
-- Call shapes, as lua/lookout/types/overlay.lua (CT-2) declares them:
--   the open-PR index is GraphQL operation "LookoutOpenPrs" (page cursor variable `after`);
--   objects:reads(need).show(rev, path, cb) answers string[], .diff_files(base, head, cb),
--   .check_attr(source, paths, cb), .log("<base>..<head>", opts, cb); SessionPorts.gh.pr(n, cb) answers a
--   PrDetail { core, state }; hunk_cache:hunks(pr: PrSummary, path, cb) answers a PrHunks; every callback
--   answers one lookout.Result.
-- PR detail is GraphQL operation "LookoutPrDetail" (variable `number`), the name the review world serves.
-- The working repository's origin reads as https://github.com/<slug>.git, rewritten to the bare origin by
-- url.<path>.insteadOf (and the repos override names the same slug), so fetches reach the temp origin.

local world = require("support.world")
local gh = require("support.gh")
local bench = require("support.bench")

local FILE = "src/a.lua"
local EXTRA_FILE = "notes/extra.txt"
local SLUG = "lookout/session"
local BENCH_SLUG = "lookout/bench"
local INDEX_OP = "LookoutOpenPrs"
local DETAIL_OP = "LookoutPrDetail"

-- Helpers: loading lookout ------------------------------------------------------------------------------

---Requires a production module; a module that does not exist yet fails the testcase as not implemented.
---@param name string
local function load_module(name)
  local ok, mod = pcall(require, name)
  if ok then
    return mod
  end
  if tostring(mod):find(("module '%s' not found"):format(name), 1, true) then
    error(("not implemented: %s (Phase 3 builds it)"):format(name), 0)
  end
  error(mod, 0)
end

local function lookout()
  return {
    config = load_module("lookout.core.config"),
    ports = load_module("lookout.shell.ports"),
    Session = load_module("lookout.orchestrator.session"),
    HunkCache = load_module("lookout.orchestrator.hunk_cache"),
    need = load_module("lookout.core.object_need"),
    async = load_module("lookout.async"),
  }
end

-- Helpers: answers ------------------------------------------------------------------------------------

-- How long `answer` keeps the loop running after the first answer, so a second callback shows up.
local SECOND_ANSWER_MS = 50

---Keeps every answer of one callback-style call: `cb` is its callback, `answered()` is true once it ran,
---`one()` returns the single answer after waiting SECOND_ANSWER_MS for a second one, and fails when the
---call never answered or answered more than once.
---@param what string
local function recorder(what)
  local got = {}
  local rec = {}
  function rec.cb(r)
    got[#got + 1] = r
  end
  function rec.answered()
    return #got > 0
  end
  ---@return lookout.Result
  function rec.one()
    if #got == 0 then
      error(("timed out waiting for %s"):format(what), 2)
    end
    vim.wait(SECOND_ANSWER_MS, function()
      return #got > 1
    end, 5)
    if #got ~= 1 then
      error(("%s answered %d times: %s"):format(what, #got, vim.inspect(got)), 2)
    end
    return got[1]
  end
  return rec
end

---Starts a callback-style call, runs the event loop until it answers, and returns its one answer (see
---recorder: a second answer fails).
---@param start fun(cb: fun(r: lookout.Result))
---@param what string
---@param ms integer?
---@return lookout.Result
local function answer(start, what, ms)
  local rec = recorder(what)
  start(rec.cb)
  vim.wait(ms or world.WAIT_MS, rec.answered, 5)
  return rec.one()
end

---The value of an ok Result; fails naming the error otherwise.
---@param r lookout.Result
---@param what string
local function value_of(r, what)
  if not (type(r) == "table" and r.ok) then
    error(("%s failed: %s"):format(what, vim.inspect(type(r) == "table" and r.error or r)), 2)
  end
  return r.value
end

---True when `needle` occurs in any string inside `v` (a show answer may be text or lines).
local function has_text(v, needle)
  if type(v) == "string" then
    return v:find(needle, 1, true) ~= nil
  end
  if type(v) == "table" then
    for _, x in pairs(v) do
      if has_text(x, needle) then
        return true
      end
    end
  end
  return false
end

-- Helpers: repositories -------------------------------------------------------------------------------

---Makes the working repository's origin read as GitHub while fetching from the temp bare origin.
---@param r lookout.test.Repo
---@param slug string
local function as_github(r, slug)
  local url = ("https://github.com/%s.git"):format(slug)
  r:query({ "config", "remote.origin.url", url })
  r:query({ "config", ("url.%s.insteadOf"):format(r.origin), url })
end

local function pr_ref(n)
  return ("refs/lookout/pr/%d"):format(n)
end

local function base_ref(n)
  return ("refs/lookout/base/%d"):format(n)
end

local function reviewed_ref(n)
  return ("refs/lookout/reviewed/%d"):format(n)
end

local function commit_ref(sha)
  return "refs/lookout/commit/" .. sha
end

---Every ref under refs/lookout/ in the working repository: name → OID.
---@param r lookout.test.Repo
---@return table<string, string>
local function lookout_refs(r)
  local refs = {}
  for line in r:query({ "for-each-ref", "--format=%(refname) %(objectname)", "refs/lookout/" }):gmatch("[^\n]+") do
    local name, oid = line:match("^(%S+) (%x+)$")
    refs[name] = oid
  end
  return refs
end

local function assert_missing(r, sha)
  local _, code = r:query({ "cat-file", "-e", sha .. "^{commit}" }, { allow_failure = true })
  truthy(code ~= 0, ("precondition: %s should be missing from the working repository"):format(sha))
end

---Deletes refs from the working repository and prunes what only they reached (the object is gone locally).
---@param r lookout.test.Repo
---@param refs string[]
local function lose_locally(r, refs)
  for _, ref in ipairs(refs) do
    r:query({ "update-ref", "-d", ref })
  end
  r:query({ "reflog", "expire", "--expire=now", "--all" })
  r:query({ "gc", "--prune=now", "--quiet" })
end

---Runs fn while the bare origin is unreachable (moved aside), so every `git fetch` fails; puts it back.
---@param r lookout.test.Repo
---@param fn fun(): any
local function with_origin_offline(r, fn)
  local away = r.origin .. ".offline"
  assert(vim.uv.fs_rename(r.origin, away))
  local ok, res = pcall(fn)
  assert(vim.uv.fs_rename(away, r.origin))
  if not ok then
    error(res, 0)
  end
  return res
end

---Removes PR n's head from the origin (a force-push that dropped the commit): no fetch can restore it.
---@param r lookout.test.Repo
---@param n integer
local function lose_in_origin(r, n)
  r:origin_git({ "update-ref", "-d", ("refs/pull/%d/head"):format(n) })
  r:origin_git({ "gc", "--prune=now", "--quiet" })
end

-- Helpers: the git shim's log -------------------------------------------------------------------------

---The logged `git fetch` calls, in start order.
local function fetches()
  local calls = world.git_calls("fetch")
  table.sort(calls, function(a, b)
    return a.start_ms < b.start_ms
  end)
  return calls
end

---The refs/lookout refspecs of one fetch call, `+` (force) stripped.
---@return { oid: string, ref: string }[]
local function refspecs(call)
  local out = {}
  for _, a in ipairs(call.argv) do
    local oid, ref = a:match("^%+?(%x+):(refs/lookout/.+)$")
    if oid then
      out[#out + 1] = { oid = oid, ref = ref }
    end
  end
  return out
end

local function by_ref(specs)
  table.sort(specs, function(a, b)
    return a.ref < b.ref
  end)
  return specs
end

local function all_refspecs()
  local out = {}
  for _, c in ipairs(fetches()) do
    vim.list_extend(out, refspecs(c))
  end
  return by_ref(out)
end

local function has_refspec(specs, oid, ref)
  for _, s in ipairs(specs) do
    if s.oid == oid and s.ref == ref then
      return true
    end
  end
  return false
end

---Compare-and-swap deletes the shim logged (`update-ref -d <ref> <old>`): ref → old OID.
---@return table<string, string>
local function cas_deletes()
  local out = {}
  for _, c in ipairs(world.git_calls("update-ref")) do
    for i, a in ipairs(c.argv) do
      if a == "-d" and c.argv[i + 1] and c.argv[i + 2] then
        out[c.argv[i + 1]] = c.argv[i + 2]
      end
    end
  end
  return out
end

-- Helpers: GitHub -------------------------------------------------------------------------------------

local OPEN_PR = { state = "OPEN", body = "", viewerDidAuthor = false, reviewRequests = { nodes = {} } }

---bench.lua's node in CT-2's index shape: open, not the viewer's, each file with its GitHub changeType.
local function index_node(_, node)
  local files = vim.deepcopy(node.files)
  for _, f in ipairs(files.nodes) do
    f.changeType = f.deletions == 0 and "ADDED" or "MODIFIED"
  end
  return vim.tbl_extend("force", node, OPEN_PR, { files = files })
end

---bench.lua's PR detail with GitHub's state fields: open, never merged or closed, checks passing.
local function pr_detail(pr, body)
  local detail = vim.tbl_extend("force", index_node(pr, body.data.repository.pullRequest), {
    merged = false,
    mergedBy = vim.NIL,
    mergedAt = vim.NIL,
    closed = false,
    closedAt = vim.NIL,
    commits = { nodes = { { commit = { oid = pr.head_oid, statusCheckRollup = { state = "SUCCESS" } } } } },
    timelineItems = { nodes = {} },
  })
  return { data = { repository = { pullRequest = detail } } }
end

---Points the stand-in gh at an index query that fails with GitHub's HTTP 502 on every call.
local function serve_failing_index()
  gh.scenario({
    responses = { [INDEX_OP] = { stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", exit = 1, repeats = true } },
  })
end

---Points the stand-in gh at an undelayed index of w.model.prs (pages of 100) and every PR's detail.
---@param w { model: { prs: lookout.bench.Pr[] } }
---@param slug string
local function serve(w, slug)
  gh.scenario({
    responses = bench.gh_responses(w, { index_op = INDEX_OP, detail_op = DETAIL_OP, slug = slug, node = index_node, detail = pr_detail }),
  })
end

-- The behavior world ----------------------------------------------------------------------------------

local W = {} ---@type { base: string, heads: string[], extra: string }

local function base_lines()
  local lines = {}
  for i = 1, 20 do
    lines[i] = ("local a%02d = %d"):format(i, i)
  end
  return lines
end

---PR n's version of src/a.lua: line 5n replaced by a line carrying `tag`.
local function pr_text(n, tag)
  local lines = base_lines()
  lines[5 * n] = ("local a%02d = %q"):format(5 * n, ("PR %d %s"):format(n, tag))
  return table.concat(lines, "\n") .. "\n"
end

---Serves these PRs as the open index (each { n, head? }; head defaults to the world's).
---@param prs { [1]: integer, [2]: string? }[]
local function serve_index(prs)
  local model = {}
  for i, p in ipairs(prs) do
    local n = p[1]
    model[i] = {
      number = n,
      title = ("PR %d"):format(n),
      author = ("author%d"):format(n),
      head_ref = ("feature/%d"):format(n),
      head_oid = p[2] or W.heads[n],
      base_oid = W.base,
      updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", 1765411200 + (10 - n) * 60),
      files = { { path = FILE, additions = 1, deletions = 1 } },
    }
  end
  serve({ model = { prs = model } }, SLUG)
end

---A fresh copy of: main with src/a.lua, pushed to the origin; PR #1..#3 heads and one commit no PR names,
---which exist only in the origin (the working repository lacks their objects); origin reads as GitHub.
---The stand-in serves PRs 1..3 open until a testcase re-serves.
local function behavior_world()
  local r = world.template("ct15-session", function(t)
    W.base = t:commit({ [FILE] = table.concat(base_lines(), "\n") .. "\n" }, "add src/a.lua")
    t:push("main")
    W.heads = {}
    for n = 1, 3 do
      W.heads[n] = t:pr_head(n, { files = { [FILE] = pr_text(n, "head") } })
    end
    W.extra = t:commit_on("main", { [EXTRA_FILE] = "extra commit\n" }, "a commit no PR names")
    t:origin_git({ "update-ref", "refs/extra/commit", W.extra }) -- reachable, so an origin gc keeps it
  end)
  as_github(r, SLUG)
  serve_index({ { 1 }, { 2 }, { 3 } })
  return r
end

-- The Session, built as setup builds it -------------------------------------------------------------------

---Session.for_dir over ports.session_ports(config), answered; returns the Session and its SessionPorts.
---@param L table  lookout()
---@param r lookout.test.Repo
---@param slug string
---@param opts table?  extra config options
local function open_session(L, r, slug, opts)
  local ports, Session = L.ports, L.Session
  local options = vim.tbl_extend("force", { repos = { [vim.uv.fs_realpath(r.dir)] = slug } }, opts or {})
  local config = value_of(L.config.parse(options), "config.parse")
  local session_ports = ports.session_ports(config)
  local session
  local built = answer(function(cb)
    session = Session.for_dir(r.dir, session_ports, cb)
  end, "Session.for_dir")
  value_of(built, "Session.for_dir")
  return session or built.value, session_ports
end

local function refresh(session, ms)
  return value_of(answer(function(cb)
    session:refresh("manual", cb)
  end, "session:refresh", ms), "session:refresh")
end

---Runs a manual refresh that must fail; returns its error.
---@return lookout.Error
local function refresh_error(session)
  local res = answer(function(cb)
    session:refresh("manual", cb)
  end, "session:refresh")
  eq(false, res.ok, "session:refresh answers an error: " .. vim.inspect(res))
  return res.error
end

---PR number → head OID of the PRs the Session's index holds.
---@return table<integer, string>
local function index_heads(session)
  local heads = {}
  local state = session:index_state()
  for _, pr in ipairs(state.index and state.index.prs or {}) do
    heads[pr.number] = pr.head_oid
  end
  return heads
end

---PR n's PrSummary in the Session's index (what Overlay hands hunk_cache:hunks).
---@return lookout.PrSummary
local function summary_of(session, n)
  local state = session:index_state()
  for _, pr in ipairs(state.index and state.index.prs or {}) do
    if pr.number == n then
      return pr
    end
  end
  error(("PR %d is not in the Session's index (%s)"):format(n, state.kind), 2)
end

local function fetch_pr(objects, n, head, base)
  return value_of(answer(function(cb)
    objects:fetch_pr(n, { head = head, base = base }, cb)
  end, "objects:fetch_pr"), "objects:fetch_pr")
end

---Runs fn as an async flow and the loop until it returns; returns its result.
local function run_flow(L, fn, what, ms)
  local done, result, failure = false, nil, nil
  L.async.run(function()
    result = fn()
    done = true
  end, function(msg)
    failure, done = msg, true
  end)
  vim.wait(ms or world.WAIT_MS, function()
    return done
  end, 5)
  if not done then
    error(("timed out waiting for %s"):format(what), 2)
  end
  if failure then
    error(("%s raised: %s"):format(what, failure), 2)
  end
  return result
end

-- Budgets (AD-16) -------------------------------------------------------------------------------------

---Measures one budget; every timed call must also answer correctly.
---@param spec lookout.bench.Spec
---@param wrong string[]  what the spec's dispatch saw answered wrongly
local function assert_within(spec, wrong)
  local result = bench.measure(spec)
  eq({}, wrong, spec.label .. ": every timed call answers correctly")
  bench.assert_budget(result)
  return result
end

local function bench_world()
  local w = bench.world()
  as_github(w.repo, BENCH_SLUG)
  serve(w, BENCH_SLUG)
  return w
end

---Starts every hunk_cache:hunks call of the 5 touching PRs on src/big.lua in the cache `cache_of()` gives;
---done once all answered. The PR summaries are read from the index before any sample.
local function hunks_dispatch(L, w, session, cache_of, wrong)
  local touching = vim.tbl_map(function(n)
    return summary_of(session, n)
  end, bench.TOUCHING)
  return function(done)
    local cache = cache_of()
    L.async.run(function()
      local starts = {}
      for i, pr in ipairs(touching) do
        starts[i] = function(cb)
          cache:hunks(pr, bench.BIG, cb)
        end
      end
      for i, r in ipairs(L.async.all(starts)) do
        local n = bench.TOUCHING[i]
        if not r.ok then
          wrong[#wrong + 1] = ("PR %d: %s"):format(n, vim.inspect(r.error))
        elseif r.value.merge_base ~= w.model.prs[n].base_oid or r.value.diff.path ~= bench.BIG then
          wrong[#wrong + 1] = ("PR %d: merge base %s, path %s"):format(n, tostring(r.value.merge_base), tostring(r.value.diff.path))
        end
      end
      done()
    end, function(msg)
      wrong[#wrong + 1] = msg
      done()
    end)
  end
end

-- Testcases -------------------------------------------------------------------------------------------

describe("CT-15 session refresh", function()
  it("FR-103: a second refresh after one head moved fetches exactly that OID to refs/lookout/pr/<n>", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    local refs = lookout_refs(r)
    for n = 1, 3 do
      eq(W.heads[n], refs[pr_ref(n)], ("the first refresh fetched PR %d's head"):format(n))
    end

    local moved = r:pr_head(2, { files = { [FILE] = pr_text(2, "force-pushed") } })
    serve_index({ { 1 }, { 2, moved }, { 3 } })
    world.git_log()
    refresh(session)

    eq({ { oid = moved, ref = pr_ref(2) } }, all_refspecs(), "the second refresh's fetches")
    eq(moved, lookout_refs(r)[pr_ref(2)])
  end)

  it("FR-103: a refresh with no moved head fetches nothing", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    local queries = gh.count(INDEX_OP)

    world.git_log()
    refresh(session)

    truthy(gh.count(INDEX_OP) > queries, "the second refresh queried the index")
    eq({}, fetches(), "no git fetch on a refresh with no moved head")
    for n = 1, 3 do
      eq(W.heads[n], lookout_refs(r)[pr_ref(n)])
    end
  end)

  it("FR-103: after a PR closes, the next refresh CAS-deletes its pr, base and reviewed refs", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    fetch_pr(session:objects(), 1, W.heads[1], W.base)
    r:query({ "update-ref", reviewed_ref(1), W.heads[1] })
    local before = lookout_refs(r)
    eq({ W.heads[1], W.base, W.heads[1] }, { before[pr_ref(1)], before[base_ref(1)], before[reviewed_ref(1)] })

    serve_index({ { 2 }, { 3 } })
    world.git_log()
    refresh(session)

    local after = lookout_refs(r)
    eq({}, { after[pr_ref(1)], after[base_ref(1)], after[reviewed_ref(1)] }, "PR 1's refs after it closed")
    eq({ W.heads[2], W.heads[3] }, { after[pr_ref(2)], after[pr_ref(3)] }, "open PRs keep their refs")
    local deletes = cas_deletes()
    eq(W.heads[1], deletes[pr_ref(1)], "pr ref deleted against its old OID")
    eq(W.base, deletes[base_ref(1)], "base ref deleted against its old OID")
    eq(W.heads[1], deletes[reviewed_ref(1)], "reviewed ref deleted against its old OID")
  end)

  it("FR-103: the reviewed ref of a PR gone from the index is kept while max_prs hides open PRs", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG, { max_prs = 1 })
    fetch_pr(session:objects(), 1, W.heads[1], W.base)
    r:query({ "update-ref", reviewed_ref(1), W.heads[1] })

    serve_index({ { 2 }, { 3 } }) -- 2 open, 1 shown: PR 1 may only be hidden
    refresh(session)

    local after = lookout_refs(r)
    eq(W.heads[1], after[reviewed_ref(1)], "reviewed ref kept while the index hides open PRs")
    eq({}, { after[pr_ref(1)], after[base_ref(1)] }, "pr and base refs of a PR not in the index are pruned")
  end)

  it("FR-103: a pinned PR keeps its pr and base refs until unpin and the next refresh", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    local objects = session:objects()
    fetch_pr(objects, 1, W.heads[1], W.base)
    objects:pin(L.need.pr(1))

    serve_index({ { 2 }, { 3 } })
    refresh(session)
    local pinned = lookout_refs(r)
    eq({ W.heads[1], W.base }, { pinned[pr_ref(1)], pinned[base_ref(1)] }, "a pinned closed PR keeps its refs")
    truthy(objects:pinned(1), "PR 1 is pinned")

    objects:unpin(L.need.pr(1))
    truthy(not objects:pinned(1), "PR 1 is unpinned")
    eq({ W.heads[1], W.base }, { lookout_refs(r)[pr_ref(1)], lookout_refs(r)[base_ref(1)] }, "unpin alone deletes nothing")
    refresh(session)
    local after = lookout_refs(r)
    eq({}, { after[pr_ref(1)], after[base_ref(1)] }, "the refresh after unpin prunes them")
  end)

  it("FR-103: an unpinned refs/lookout/commit/<sha> is CAS-deleted by the next refresh", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    r:query({ "fetch", "-q", r.origin, ("%s:%s"):format(W.extra, commit_ref(W.extra)) })
    eq(W.extra, lookout_refs(r)[commit_ref(W.extra)])

    world.git_log()
    refresh(session)

    eq(nil, lookout_refs(r)[commit_ref(W.extra)], "the commit ref after the refresh")
    eq(W.extra, cas_deletes()[commit_ref(W.extra)], "commit ref deleted against its old OID")
  end)

  it("FR-103: a refresh whose index query fails with no good index answers fetch_failed from github, leaves LC-2 failing and writes no refs/lookout ref", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    serve_failing_index()
    world.git_log()

    local e = refresh_error(session)

    eq({ "fetch_failed", "github" }, { e.kind, e.from }, "the refresh's error")
    truthy(gh.count(INDEX_OP) > 0, "the refresh queried the index")
    local state = session:index_state()
    eq("failing", state.kind, "LC-2 after a failed index query with no good index")
    eq("fetch_failed", state.error and state.error.kind, "LC-2 state's error")
    eq({}, fetches(), "no git fetch without an index")
    eq({}, lookout_refs(r), "no refs/lookout ref written")
  end)

  it("FR-103: a refresh whose index query fails after a good one answers fetch_failed from github, keeps the last good index as stale and leaves refs/lookout unchanged", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    r:query({ "fetch", "-q", r.origin, ("%s:%s"):format(W.extra, commit_ref(W.extra)) }) -- an ok refresh would prune it
    local before = lookout_refs(r)
    eq(W.extra, before[commit_ref(W.extra)])
    serve_failing_index()
    world.git_log()

    local e = refresh_error(session)

    eq({ "fetch_failed", "github" }, { e.kind, e.from }, "the refresh's error")
    local state = session:index_state()
    eq("stale", state.kind, "LC-2 after a failed index query following a good one")
    eq("fetch_failed", state.error and state.error.kind, "LC-2 state's error")
    eq(W.heads, index_heads(session), "the stale state keeps the last good index")
    eq(before, lookout_refs(r), "refs/lookout unchanged, the unpinned commit ref included")
    eq({}, fetches(), "no git fetch")
    eq({}, cas_deletes(), "no ref deleted")
  end)

  it("FR-103: a refresh whose changed-head git fetch fails answers fetch_failed from remote, leaves LC-2 stale and refs/lookout unchanged", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    local before = lookout_refs(r)
    local moved = r:pr_head(2, { files = { [FILE] = pr_text(2, "force-pushed") } })
    serve_index({ { 1 }, { 2, moved }, { 3 } })
    world.git_log()

    local e = with_origin_offline(r, function()
      return refresh_error(session)
    end)

    eq({ "fetch_failed", "remote" }, { e.kind, e.from }, "the refresh's error")
    truthy(has_refspec(all_refspecs(), moved, pr_ref(2)), "the refresh tried to fetch PR 2's moved head: " .. vim.inspect(fetches()))
    local state = session:index_state()
    eq("stale", state.kind, "LC-2 after the failed changed-head fetch")
    eq("fetch_failed", state.error and state.error.kind, "LC-2 state's error")
    eq(before, lookout_refs(r), "refs/lookout unchanged: PR 2's ref still at its old head")
  end)
end)

describe("CT-15 object fetching", function()
  it("FR-074: a read via objects:reads(need.pr(n)) whose commit is missing fetches the recorded head and base once, and its one retry answers", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    local objects = session:objects()
    fetch_pr(objects, 1, W.heads[1], W.base)
    lose_locally(r, { pr_ref(1) })
    assert_missing(r, W.heads[1])
    world.git_log()

    local shown = value_of(answer(function(cb)
      objects:reads(L.need.pr(1)).show(W.heads[1], FILE, cb)
    end, "show"), "objects:reads(need.pr(1)).show")

    truthy(has_text(shown, "PR 1 head"), "the retried read answers PR 1's file")
    local f = fetches()
    eq(1, #f, "one git fetch")
    eq(by_ref({ { oid = W.base, ref = base_ref(1) }, { oid = W.heads[1], ref = pr_ref(1) } }), by_ref(refspecs(f[1])), "the refetch's refspecs")
    eq(2, #world.git_calls("show"), "the read and its one re-run")
    eq(W.heads[1], lookout_refs(r)[pr_ref(1)])
  end)

  it("FR-074: hunk_cache:hunks whose PR commit is missing refetches the recorded head once and answers", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    lose_locally(r, { pr_ref(1) })
    assert_missing(r, W.heads[1])
    world.git_log()

    local cache = L.HunkCache.new(session)
    local hunks = value_of(answer(function(cb)
      cache:hunks(summary_of(session, 1), FILE, cb)
    end, "hunk_cache:hunks"), "hunk_cache:hunks")

    eq(W.base, hunks.merge_base)
    eq(FILE, hunks.diff.path)
    truthy(#hunks.diff.hunks > 0, "PR 1's hunks")
    local f = fetches()
    eq(1, #f, "one git fetch")
    truthy(has_refspec(refspecs(f[1]), W.heads[1], pr_ref(1)), "the refetch fetched PR 1's recorded head: " .. vim.inspect(f[1].argv))
  end)

  it("FR-074: a read via need.oids({ sha }) whose commit is missing fetches <sha>:refs/lookout/commit/<sha> once", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    local objects = session:objects()
    assert_missing(r, W.extra)
    local need = value_of(L.need.oids({ W.extra }), "need.oids")
    world.git_log()

    local shown = value_of(answer(function(cb)
      objects:reads(need).show(W.extra, EXTRA_FILE, cb)
    end, "show"), "objects:reads(need.oids).show")

    truthy(has_text(shown, "extra commit"), "the retried read answers the commit's file")
    local f = fetches()
    eq(1, #f, "one git fetch")
    eq({ { oid = W.extra, ref = commit_ref(W.extra) } }, refspecs(f[1]), "the refetch's refspecs")
    eq(W.extra, lookout_refs(r)[commit_ref(W.extra)])
  end)

  it("FR-074: NFR-003 three reads of the same missing head via async.all share one git fetch and all answer", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    local objects = session:objects()
    fetch_pr(objects, 1, W.heads[1], W.base)
    lose_locally(r, { pr_ref(1) })
    assert_missing(r, W.heads[1])
    world.git_log()

    local results = run_flow(L, function()
      local reads = objects:reads(L.need.pr(1))
      local starts = {}
      for i = 1, 3 do
        starts[i] = function(cb)
          reads.show(W.heads[1], FILE, cb)
        end
      end
      return L.async.all(starts)
    end, "three reads", 2 * world.WAIT_MS)

    eq(3, #results)
    for i, res in ipairs(results) do
      truthy(has_text(value_of(res, ("read %d"):format(i)), "PR 1 head"), ("read %d answers PR 1's file"):format(i))
    end
    eq(1, #fetches(), "the three misses joined one git fetch")
  end)

  it("FR-074: a refresh's changed-head fetch and a read missing another PR's object run two fetches that never overlap", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    local objects = session:objects()
    fetch_pr(objects, 1, W.heads[1], W.base)
    lose_locally(r, { pr_ref(1) })
    assert_missing(r, W.heads[1])
    local moved = r:pr_head(2, { files = { [FILE] = pr_text(2, "force-pushed") } })
    serve_index({ { 1 }, { 2, moved }, { 3 } })
    world.git_log()
    world.slow_git({ fetch = 300 })

    local refreshed, read = recorder("the refresh"), recorder("the read")
    session:refresh("manual", refreshed.cb)
    objects:reads(L.need.pr(1)).show(W.heads[1], FILE, read.cb)
    vim.wait(3 * world.WAIT_MS, function()
      return refreshed.answered() and read.answered()
    end, 5)

    value_of(refreshed.one(), "the refresh")
    truthy(has_text(value_of(read.one(), "the read"), "PR 1 head"), "the read answers PR 1's file")
    local f = fetches()
    eq(2, #f, "two git fetches")
    truthy(f[1].end_ms <= f[2].start_ms, ("fetches overlap: %s"):format(vim.inspect(f)))
    local specs = all_refspecs()
    truthy(has_refspec(specs, moved, pr_ref(2)), "the refresh fetched PR 2's moved head")
    truthy(has_refspec(specs, W.heads[1], pr_ref(1)), "the read refetched PR 1's head")
  end)

  it("FR-074: a fetch_pr queued behind a 3-batch sync_heads (120 changed heads) starts right after the batch in flight", function()
    local L = lookout()
    local w = bench_world()
    local session = open_session(L, w.repo, BENCH_SLUG, { max_prs = 120 })
    local objects = session:objects()
    world.git_log()
    world.slow_git({ fetch = 400 })

    local refreshed, fetched = recorder("the refresh"), recorder("fetch_pr(150)")
    session:refresh("manual", refreshed.cb)
    vim.wait(world.WAIT_MS, function()
      return gh.count(INDEX_OP) >= 2
    end, 5)
    eq(2, gh.count(INDEX_OP), "both index pages were queried")
    vim.wait(150, function()
      return false
    end) -- the index parsed and the first batch's fetch started (each fetch sleeps 400 ms first)
    local late = w.model.prs[150] -- not among the 120 most recent
    objects:fetch_pr(late.number, { head = late.head_oid, base = late.base_oid }, fetched.cb)
    vim.wait(6 * world.WAIT_MS, function()
      return refreshed.answered() and fetched.answered()
    end, 5)

    value_of(refreshed.one(), "the refresh")
    value_of(fetched.one(), "fetch_pr(150)")
    local f = fetches()
    eq(4, #f, "three sync batches and one fetch_pr")
    local function is_fetch_pr(call)
      return has_refspec(refspecs(call), late.head_oid, pr_ref(150)) or has_refspec(refspecs(call), late.base_oid, base_ref(150))
    end
    truthy(not is_fetch_pr(f[1]), "a sync batch was in flight first")
    truthy(is_fetch_pr(f[2]), "fetch_pr ran right after the batch in flight: " .. vim.inspect(vim.tbl_map(function(c)
      return #refspecs(c)
    end, f)))
    truthy(f[1].end_ms <= f[2].start_ms and f[2].end_ms <= f[3].start_ms, "fetches never overlap")
    local synced = {}
    for _, i in ipairs({ 1, 3, 4 }) do
      local specs = refspecs(f[i])
      truthy(#specs <= 50, ("batch of %d refspecs"):format(#specs))
      for _, s in ipairs(specs) do
        local n = tonumber(s.ref:match("^refs/lookout/pr/(%d+)$"))
        truthy(n and w.model.prs[n].head_oid == s.oid, "a sync refspec is a PR head: " .. vim.inspect(s))
        synced[n] = true
      end
    end
    eq(120, vim.tbl_count(synced), "every changed head synced once")
  end)

  it("FR-074: a failed refetch answers object_missing{sha, pr}; one notice the first time, none for a second missing PR; other PRs' hunks answer", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    refresh(session)
    local objects = session:objects()
    lose_locally(r, { pr_ref(1), pr_ref(2) })
    lose_in_origin(r, 1)
    lose_in_origin(r, 2)
    world.git_log()

    local first = answer(function(cb)
      objects:reads(L.need.pr(1)).show(W.heads[1], FILE, cb)
    end, "show PR 1")
    eq(false, first.ok)
    eq({ kind = "object_missing", sha = W.heads[1], pr = 1 }, first.error)
    eq(1, #fetches(), "one refetch before object_missing")
    eq(1, #world.notifications(), "one notice the first time")

    local second = answer(function(cb)
      objects:reads(L.need.pr(2)).show(W.heads[2], FILE, cb)
    end, "show PR 2")
    eq(false, second.ok)
    eq({ kind = "object_missing", sha = W.heads[2], pr = 2 }, second.error)
    eq(1, #world.notifications(), "no notice for a second missing PR")

    local hunks = value_of(answer(function(cb)
      L.HunkCache.new(session):hunks(summary_of(session, 3), FILE, cb)
    end, "hunk_cache:hunks(3)"), "hunk_cache:hunks for PR 3")
    eq(W.base, hunks.merge_base)
    truthy(#hunks.diff.hunks > 0, "PR 3's hunks")
  end)

  it("FR-074: a refetch that does not restore the commit answers object_missing{sha, pr}", function()
    local L = lookout()
    local r = behavior_world()
    local session = open_session(L, r, SLUG)
    local objects = session:objects()
    fetch_pr(objects, 1, W.heads[1], W.base)
    assert_missing(r, W.extra) -- PR 1's refetch does not bring it
    world.git_log()

    local res = answer(function(cb)
      objects:reads(L.need.pr(1)).show(W.extra, EXTRA_FILE, cb)
    end, "show")

    eq(false, res.ok)
    eq({ kind = "object_missing", sha = W.extra, pr = 1 }, res.error)
    eq(1, #fetches(), "one refetch before object_missing")
    eq(1, #world.notifications(), "one notice")
  end)
end)

describe("CT-15 budget share (AD-16)", function()
  it("FR-103: NFR-005 the Session's refresh of 200 open PRs (two index pages, parse, changed-head fetch) answers within 1.8 s", function()
    local L = lookout()
    local w, session
    local wrong = {}
    assert_within({
      label = "session:refresh(manual) of 200 open PRs",
      budget_ms = 1800,
      before = function()
        w = bench_world() -- a fresh clone without PR objects: every head is a changed head
        session = open_session(L, w.repo, BENCH_SLUG)
      end,
      dispatch = function(done)
        session:refresh("manual", function(res)
          if not res.ok then
            wrong[#wrong + 1] = vim.inspect(res.error)
          end
          done()
        end)
      end,
    }, wrong)

    local state = session:index_state()
    eq("fresh", state.kind)
    eq({ 200, 200, 200 }, { #state.index.prs, state.index.total_open, state.index.shown })
    local heads = 0
    for ref, oid in pairs(lookout_refs(w.repo)) do
      local n = tonumber(ref:match("^refs/lookout/pr/(%d+)$"))
      if n then
        eq(w.model.prs[n].head_oid, oid)
        heads = heads + 1
      end
    end
    eq(200, heads, "every head fetched")
  end)

  it("FR-074: NFR-002 hunk_cache:hunks for the 5 touching PRs of the 2,000-line file, on a cache miss, answers within 250 ms", function()
    local L = lookout()
    local w = bench_world()
    local session = open_session(L, w.repo, BENCH_SLUG)
    refresh(session, 3 * world.WAIT_MS)
    local cache
    local wrong = {}
    assert_within({
      label = "hunk_cache:hunks x5, cache miss",
      budget_ms = 250,
      before = function()
        cache = L.HunkCache.new(session) -- an empty cache: every call misses
      end,
      dispatch = hunks_dispatch(L, w, session, function()
        return cache
      end, wrong),
    }, wrong)
  end)

  it("FR-074: NFR-002 the same calls on a cache hit answer within 5 ms", function()
    local L = lookout()
    local w = bench_world()
    local session = open_session(L, w.repo, BENCH_SLUG)
    refresh(session, 3 * world.WAIT_MS)
    local cache = L.HunkCache.new(session) -- the warm-ups fill it
    local wrong = {}
    assert_within({
      label = "hunk_cache:hunks x5, cache hit",
      budget_ms = 5,
      dispatch = hunks_dispatch(L, w, session, function()
        return cache
      end, wrong),
    }, wrong)
  end)

  it("FR-074: NFR-005 the review panel's reads of the 25-file benchmark PR answer within 350 ms", function()
    local L = lookout()
    local w = bench_world()
    local session, session_ports = open_session(L, w.repo, BENCH_SLUG)
    local objects = session:objects()
    local pr = w.model.prs[bench.WIDE_PR]
    fetch_pr(objects, pr.number, pr.head_oid, pr.base_oid) -- refs at their OIDs before the samples
    local paths = vim.tbl_map(function(f)
      return f.path
    end, pr.files)
    world.git_log()
    local wrong = {}
    assert_within({
      label = "gh.pr, fetch_pr, diff_files + check_attr + log",
      budget_ms = 350,
      dispatch = function(done)
        L.async.run(function()
          local detail = L.async.await(function(cb)
            session_ports.gh.pr(pr.number, cb)
          end)
          if not detail.ok or detail.value.core.head_oid ~= pr.head_oid then
            wrong[#wrong + 1] = "gh.pr: " .. vim.inspect(detail.ok and detail.value.core.head_oid or detail.error)
            return done()
          end
          local core = detail.value.core
          local fetched = L.async.await(function(cb)
            objects:fetch_pr(core.number, { head = core.head_oid, base = core.base_oid }, cb)
          end)
          if not fetched.ok then
            wrong[#wrong + 1] = "fetch_pr: " .. vim.inspect(fetched.error)
            return done()
          end
          local reads = objects:reads(L.need.pr(core.number))
          local answers = L.async.all({
            function(cb)
              reads.diff_files(core.base_oid, core.head_oid, cb)
            end,
            function(cb)
              reads.check_attr(core.head_oid, paths, cb)
            end,
            function(cb)
              reads.log(core.base_oid .. ".." .. core.head_oid, {}, cb)
            end,
          })
          for i, res in ipairs(answers) do
            if not res.ok then
              wrong[#wrong + 1] = ({ "diff_files", "check_attr", "log" })[i] .. ": " .. vim.inspect(res.error)
            end
          end
          if answers[1].ok and not has_text(answers[1].value, "src/mod24.lua") then
            wrong[#wrong + 1] = "diff_files lacks src/mod24.lua"
          end
          done()
        end, function(msg)
          wrong[#wrong + 1] = msg
          done()
        end)
      end,
    }, wrong)
    eq({}, fetches(), "fetch_pr with refs at their OIDs runs no git fetch")
  end)

  it("FR-074: NFR-005 the first file's base and head reads answer within 200 ms", function()
    local L = lookout()
    local w = bench_world()
    local session = open_session(L, w.repo, BENCH_SLUG)
    local objects = session:objects()
    local pr = w.model.prs[bench.WIDE_PR]
    fetch_pr(objects, pr.number, pr.head_oid, pr.base_oid)
    local reads = objects:reads(L.need.pr(pr.number))
    local wrong = {}
    assert_within({
      label = "show base and head of src/big.lua",
      budget_ms = 200,
      dispatch = function(done)
        L.async.run(function()
          local answers = L.async.all({
            function(cb)
              reads.show(pr.base_oid, bench.BIG, cb)
            end,
            function(cb)
              reads.show(pr.head_oid, bench.BIG, cb)
            end,
          })
          if not (answers[1].ok and has_text(answers[1].value, "benchmark line 2000")) then
            wrong[#wrong + 1] = "base show: " .. vim.inspect(answers[1].ok and "content mismatch" or answers[1].error)
          end
          if not (answers[2].ok and has_text(answers[2].value, ("pr%d_new1"):format(pr.number))) then
            wrong[#wrong + 1] = "head show: " .. vim.inspect(answers[2].ok and "content mismatch" or answers[2].error)
          end
          done()
        end, function(msg)
          wrong[#wrong + 1] = msg
          done()
        end)
      end,
    }, wrong)
  end)
end)
