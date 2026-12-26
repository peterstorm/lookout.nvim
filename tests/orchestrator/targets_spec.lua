-- Targets (AD-25, AD-8, FR-020 to FR-023, FR-074): targets:resolve turns a TargetRequest into its
-- ReviewTarget. Driven through Targets.new over the real ObjectStore, which runs over an in-memory fake
-- GitPort (the same table serves as the LocalGitPort, as shell/ports.lua's local_git(git) is a subset),
-- a fake gh, a recording catch_up and a session port answering the default branch and the open PRs.
-- Every fake answers synchronously, so each resolve has answered by the time it returns.

local MODULE = "lookout.orchestrator.targets"

local patch = require("support.patch")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local FACTS = {
  toplevel = "/repo",
  common_dir = "/repo/.git",
  head = { kind = "branch", name = "main", oid = sha(1) },
  remotes = {},
  remote_heads = {},
  github = { reason = "origin", repo = { host = "github.com", owner = "o", name = "r" }, fetch = { kind = "remote", remote = "origin" } },
  default_branch = "main",
}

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

---A fake GitPort over an in-memory repository: local refs, objects and commits, the objects origin
---serves, and the revisions resolve_rev knows. `fail[method]` makes that method answer its error.
local function fake_git()
  local g = {
    head = { kind = "branch", name = "main", oid = sha(1) }, ---@type lookout.HeadState
    refs = {}, ---@type table<string, string>
    objects = {}, ---@type table<string, true>
    origin = {}, ---@type table<string, true>
    commits = {}, ---@type table<string, { parents: string[], subject: string, body: string?, author: string, at: integer }>
    revs = {}, ---@type table<string, string>  what resolve_rev resolves
    bases = {}, ---@type table<string, string>  "<a>..<b>" -> what merge_base answers
    merge_bases = {}, ---@type string[][]  every merge_base asked, as { a, b }
    fetches = {}, ---@type string[][]  each fetch's "<oid>:<ref>" specs
    resolved = {}, ---@type string[]  every revision resolve_rev was asked
    logs = {}, ---@type { range: string, opts: lookout.LogOpts }[]
    fail = {}, ---@type table<string, lookout.Error>
  }

  function g.facts(cb)
    if g.fail.facts then
      return cb(err(g.fail.facts))
    end
    cb(ok({ toplevel = "/repo", common_dir = "/repo/.git", head = g.head, remotes = {}, remote_heads = {} }))
  end

  function g.read_ref(ref, cb)
    cb(ok(g.refs[ref]))
  end

  function g.fetch(_, specs, cb)
    g.fetches[#g.fetches + 1] = vim.tbl_map(function(s)
      return s.oid .. ":" .. s.ref
    end, specs)
    if g.fail.fetch then
      return cb(err(g.fail.fetch))
    end
    for _, s in ipairs(specs) do
      if not g.origin[s.oid] then
        return cb(err({ kind = "fetch_failed", from = "remote", op = "fetch", detail = "upload-pack: not our ref " .. s.oid }))
      end
    end
    for _, s in ipairs(specs) do
      g.objects[s.oid] = true
      g.refs[s.ref] = s.oid
    end
    cb(ok(nil))
  end

  function g.delete_ref(ref, old, cb)
    if g.fail.delete_ref or g.refs[ref] ~= old then
      return cb(err(g.fail.delete_ref or { kind = "local_failed", op = "delete_ref", detail = "cannot lock ref " .. ref }))
    end
    g.refs[ref] = nil
    cb(ok(nil))
  end

  function g.list_refs(prefix, cb)
    local entries = {}
    for ref, oid in pairs(g.refs) do
      if vim.startswith(ref, prefix) then
        entries[#entries + 1] = { ref = ref, oid = oid }
      end
    end
    cb(ok(entries))
  end

  function g.resolve_rev(rev, cb)
    g.resolved[#g.resolved + 1] = rev
    if g.revs[rev] then
      return cb(ok(g.revs[rev]))
    end
    cb(err({ kind = "local_failed", op = "resolve_rev", detail = rev .. " names no commit" }))
  end

  function g.log(range, opts, cb)
    g.logs[#g.logs + 1] = { range = range, opts = opts }
    if not g.objects[range] then
      return cb(err({ kind = "object_missing", sha = range }))
    end
    local c = g.commits[range]
    cb(ok({ { sha = range, parents = c.parents, subject = c.subject, body = c.body or "", author = c.author, at = c.at } }))
  end

  function g.merge_base(a, b, cb)
    g.merge_bases[#g.merge_bases + 1] = { a, b }
    if g.fail.merge_base then
      return cb(err(g.fail.merge_base))
    end
    for _, oid in ipairs({ a, b }) do
      if not g.objects[oid] then
        return cb(err({ kind = "object_missing", sha = oid }))
      end
    end
    cb(ok(g.bases[a .. ".." .. b]))
  end

  ---A commit origin serves, local unless `opts.remote_only`.
  function g.commit(oid, c, opts)
    g.commits[oid] = c
    g.origin[oid] = true
    if not (opts and opts.remote_only) then
      g.objects[oid] = true
    end
  end

  return g
end

local OPEN = { kind = "open" }
local MERGED = { kind = "merged", merged_by = { kind = "user", login = "bob" }, merged_at = 1700000000 }
local CLOSED = { kind = "closed", closed_by = { kind = "unknown" }, closed_at = 1700000500 }

---PR n as gh_parse answers LookoutPrDetail: head sha(200 + n), base sha(100 + n).
local function detail(n, state)
  return {
    core = {
      number = n,
      id = "PR_" .. n,
      title = "PR " .. n,
      body = "",
      author = { kind = "user", login = "alice" },
      url = "https://github.com/o/r/pull/" .. n,
      is_draft = false,
      base_ref = "main",
      base_oid = sha(100 + n),
      head_ref = "topic-" .. n,
      head_oid = sha(200 + n),
      viewer_is_author = false,
      checks = "none",
      updated_at = 1700000000,
    },
    state = state,
  }
end

---An open PR as the session's index lists it.
local function summary(n, head_ref, updated_at)
  return {
    number = n,
    title = "PR " .. n,
    author = { kind = "user", login = "alice" },
    is_draft = false,
    head_ref = head_ref,
    head_oid = sha(200 + n),
    base_ref = "main",
    updated_at = updated_at or 1700000000,
    review_requested = false,
    viewer_is_author = false,
    files = {},
    files_truncated = false,
  }
end

---A world: the fake git (origin serving every PR's head and base), the real ObjectStore over it, a gh
---answering `prs` (pr_not_found otherwise, or `gh_fail` when set), a catch_up answering
---`catch_up_answer` or a catch-up of the asked branch, and a session whose default branch is
---`default_branch` and whose index lists `open_prs`. The catch_up raises `catch_up_defect` when set.
local function world()
  local w = {
    git = fake_git(),
    default_branch = "main",
    open_prs = {}, ---@type lookout.PrSummary[]
    prs = {}, ---@type table<integer, lookout.PrDetail>
    asked = {}, ---@type integer[]  PR numbers gh.pr was asked
    catch_ups = {}, ---@type lookout.CatchUpRequest[]
    backgrounds = {}, ---@type lookout.Error[]
  }
  w.objects = require("lookout.orchestrator.object_store").new(FACTS, {
    git = w.git,
    background = function(e)
      w.backgrounds[#w.backgrounds + 1] = e
    end,
    log = function() end,
  })
  w.gh = {
    pr = function(n, cb)
      w.asked[#w.asked + 1] = n
      if w.gh_fail then
        return cb(err(w.gh_fail))
      end
      local d = w.prs[n]
      cb(d and ok(d) or err({ kind = "pr_not_found", number = n }))
    end,
    viewer = function(cb)
      cb(ok("viewer"))
    end,
  }
  local function catch_up(request, cb)
    w.catch_ups[#w.catch_ups + 1] = request
    if w.catch_up_defect then
      error(w.catch_up_defect)
    end
    cb(w.catch_up_answer or ok({ kind = "since_last_look", branch = request.branch, from = request.from or sha(9), to = sha(10), groups = {} }))
  end
  w.session = {
    default_branch = function()
      return w.default_branch
    end,
    open_prs = function()
      return w.open_prs
    end,
  }
  w.targets = require(MODULE).new(w.objects, { gh = w.gh, git = w.git, session = w.session, catch_up = catch_up, config = {} })

  ---Serves PR n from gh and its head and base from origin.
  function w.pr(n, state)
    w.prs[n] = detail(n, state)
    w.git.origin[sha(100 + n)], w.git.origin[sha(200 + n)] = true, true
    return w.prs[n]
  end

  ---A topic branch's commits: head sha(60) on root sha(1), the tip of w.default_branch (as set when
  ---called) at sha(1), and their merge base sha(1). `opts.remote_only` leaves the head on origin only.
  ---@param opts { remote_only: boolean? }?
  function w.topic_branch(opts)
    opts = opts or {}
    w.git.commit(sha(60), { parents = { sha(1) }, subject = "Start topic", author = "Ada", at = 2 }, { remote_only = opts.remote_only })
    w.git.commit(sha(1), { parents = {}, subject = "Init", author = "Ada", at = 1 })
    w.git.revs["refs/heads/" .. w.default_branch] = sha(1)
    w.git.bases[sha(60) .. ".." .. sha(1)] = sha(1)
  end

  ---targets:resolve's one answer.
  function w.resolve(request)
    local got = {}
    w.targets:resolve(request, function(r)
      got[#got + 1] = r
    end)
    eq(1, #got, "answers exactly once")
    return got[1]
  end

  return w
end

-- PR requests ----------------------------------------------------------------------------------------

describe("resolve a PR", function()
  it("answers an open PR as an open_pr snapshot of its PrCore, its head and base fetched and the PR pinned", function()
    local w = world()
    local d = w.pr(142, OPEN)
    w.git.refs[reviewed_ref(142)] = sha(7)
    local r = w.resolve({ kind = "pr", number = 142 })
    eq(ok({ kind = "open_pr", pr = d.core, mode = { kind = "snapshot" } }), r)
    eq({ 142 }, w.asked, "one PR-detail read")
    eq(sha(342), w.git.refs[pr_ref(142)], "the head fetched to refs/lookout/pr/142")
    eq(sha(242), w.git.refs[base_ref(142)], "the base fetched to refs/lookout/base/142")
    eq(true, w.objects:pinned(142), "pinned for the review")
    eq(sha(7), w.git.refs[reviewed_ref(142)], "an open PR keeps its reviewed ref")
  end)

  it("answers a merged PR as merged_pr naming who merged it and when, and drops its reviewed ref", function()
    local w = world()
    local d = w.pr(7, MERGED)
    w.git.refs[reviewed_ref(7)] = sha(5)
    local r = w.resolve({ kind = "pr", number = 7 })
    eq(ok({ kind = "merged_pr", pr = d.core, merged_by = MERGED.merged_by, merged_at = MERGED.merged_at }), r)
    eq(nil, w.git.refs[reviewed_ref(7)], "refs/lookout/reviewed/7 dropped")
    eq(sha(207), w.git.refs[pr_ref(7)], "the head fetched")
    eq(true, w.objects:pinned(7))
  end)

  it("answers a PR closed without merging as closed_pr with its closer and time, and drops its reviewed ref", function()
    local w = world()
    local d = w.pr(9, CLOSED)
    w.git.refs[reviewed_ref(9)] = sha(5)
    local r = w.resolve({ kind = "pr", number = 9 })
    eq(ok({ kind = "closed_pr", pr = d.core, closed_by = CLOSED.closed_by, closed_at = CLOSED.closed_at }), r)
    eq(nil, w.git.refs[reviewed_ref(9)], "refs/lookout/reviewed/9 dropped")
    eq(true, w.objects:pinned(9))
  end)

  it("the target's variant follows the PR's state, it is always pinned, and only a merged or closed PR loses its reviewed ref", function()
    local STATES = { OPEN, MERGED, CLOSED }
    local KIND = { open = "open_pr", merged = "merged_pr", closed = "closed_pr" }
    property(function(rand)
      return { n = rand(1, 99999), state = STATES[rand(1, 3)], reviewed = rand(0, 1) == 1 }
    end, function(case)
      local w = world()
      local d = w.pr(case.n, case.state)
      if case.reviewed then
        w.git.refs[reviewed_ref(case.n)] = sha(3)
      end
      local r = w.resolve({ kind = "pr", number = case.n })
      truthy(r.ok, vim.inspect(r))
      eq(KIND[case.state.kind], r.value.kind)
      eq(d.core, r.value.pr)
      eq(true, w.objects:pinned(case.n))
      local kept = case.reviewed and case.state.kind == "open"
      eq(kept and sha(3) or nil, w.git.refs[reviewed_ref(case.n)])
    end)
  end)

  it("fetches nothing when the PR's refs already hold its head and base", function()
    local w = world()
    w.pr(142, OPEN)
    w.git.refs[pr_ref(142)], w.git.refs[base_ref(142)] = sha(342), sha(242)
    truthy(w.resolve({ kind = "pr", number = 142 }).ok)
    eq({}, w.git.fetches)
  end)

  it("answers pr_not_found for a PR GitHub does not know, fetching and pinning nothing", function()
    local w = world()
    eq(err({ kind = "pr_not_found", number = 999 }), w.resolve({ kind = "pr", number = 999 }))
    eq({}, w.git.fetches)
    eq(false, w.objects:pinned(999))
  end)

  it("answers a failed PR-detail read as it is, fetching and pinning nothing", function()
    local w = world()
    w.gh_fail = { kind = "fetch_failed", from = "github", op = "pr", detail = "timed out" }
    eq(err(w.gh_fail), w.resolve({ kind = "pr", number = 142 }))
    eq({}, w.git.fetches)
    eq(false, w.objects:pinned(142))
  end)

  it("answers a failed fetch of the PR's objects and leaves the PR unpinned", function()
    local w = world()
    w.pr(142, OPEN)
    w.git.fail.fetch = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "connection reset" }
    eq(err(w.git.fail.fetch), w.resolve({ kind = "pr", number = 142 }))
    eq(false, w.objects:pinned(142))
    eq({}, w.backgrounds, "a user action's failure is answered, not passed to background")
  end)

  it("answers a merged or closed PR's failed fetch and leaves it unpinned; its reviewed ref is dropped all the same", function()
    for _, state in ipairs({ MERGED, CLOSED }) do
      local w = world()
      w.pr(7, state)
      w.git.refs[reviewed_ref(7)] = sha(5)
      w.git.fail.fetch = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "connection reset" }
      eq(err(w.git.fail.fetch), w.resolve({ kind = "pr", number = 7 }), state.kind)
      eq(false, w.objects:pinned(7), state.kind .. ": unpinned")
      eq(nil, w.git.refs[reviewed_ref(7)], state.kind .. ": a merged or closed PR never reads its reviewed ref again")
      eq({}, w.backgrounds, state.kind .. ": a user action's failure is answered, not passed to background")
    end
  end)

  it("still answers a merged PR when dropping its reviewed ref fails; the ObjectStore noticed that failure once", function()
    local w = world()
    local d = w.pr(7, MERGED)
    w.git.refs[reviewed_ref(7)] = sha(5)
    w.git.fail.delete_ref = { kind = "local_failed", op = "delete_ref", detail = "cannot lock ref" }
    eq(ok({ kind = "merged_pr", pr = d.core, merged_by = MERGED.merged_by, merged_at = MERGED.merged_at }), w.resolve({ kind = "pr", number = 7 }))
    eq({ w.git.fail.delete_ref }, w.backgrounds)
  end)
end)

-- Commit requests ------------------------------------------------------------------------------------

describe("resolve a commit", function()
  local SUBJECT = "Add extra module"

  it("answers a full SHA as that commit's target with its first parent, subject and author, resolving nothing", function()
    local w = world()
    w.git.commit(sha(50), { parents = { sha(49), sha(48) }, subject = SUBJECT, author = "Ada", at = 1 })
    local r = w.resolve({ kind = "commit", rev = { kind = "full", sha = sha(50) } })
    eq(ok({ kind = "commit", sha = sha(50), parent = sha(49), subject = SUBJECT, message = SUBJECT, author = "Ada" }), r)
    eq({}, w.git.resolved, "a full SHA is not resolved")
    eq({ { range = sha(50), opts = { max_count = 1 } } }, w.git.logs, "one read of the commit itself")
  end)

  it("resolves a short revision through git.resolve_rev before reading the commit", function()
    local w = world()
    w.git.commit(sha(50), { parents = { sha(49) }, subject = SUBJECT, author = "Ada", at = 1 })
    w.git.revs["0000abc"] = sha(50)
    local r = w.resolve({ kind = "commit", rev = { kind = "short", rev = "0000abc" } })
    eq(ok({ kind = "commit", sha = sha(50), parent = sha(49), subject = SUBJECT, message = SUBJECT, author = "Ada" }), r)
    eq({ "0000abc" }, w.git.resolved)
  end)

  it("answers the whole message as the subject, a blank line and the body, without the body's trailing newline", function()
    local w = world()
    w.git.commit(sha(50), { parents = { sha(49) }, subject = SUBJECT, body = "Splits util in two.\n\nCloses #3.\n", author = "Ada", at = 1 })
    local r = w.resolve({ kind = "commit", rev = { kind = "full", sha = sha(50) } })
    truthy(r.ok, vim.inspect(r))
    eq(SUBJECT, r.value.subject)
    eq(SUBJECT .. "\n\nSplits util in two.\n\nCloses #3.", r.value.message)
  end)

  it("a commit's message is its subject when the body is empty or blank, and always begins with the subject", function()
    local BODIES = { "", "\n", "\n\n", "x", "x\n", "line one\nline two\n", "  indented\n" }
    property(function(rand)
      return { body = BODIES[rand(1, #BODIES)] }
    end, function(case)
      local w = world()
      w.git.commit(sha(50), { parents = {}, subject = SUBJECT, body = case.body, author = "Ada", at = 1 })
      local r = w.resolve({ kind = "commit", rev = { kind = "full", sha = sha(50) } })
      truthy(r.ok, vim.inspect(r))
      local trimmed = case.body:gsub("%s+$", "")
      eq(trimmed == "" and SUBJECT or SUBJECT .. "\n\n" .. trimmed, r.value.message)
      eq(SUBJECT, r.value.message:sub(1, #SUBJECT))
    end)
  end)

  it("answers a root commit with no parent", function()
    local w = world()
    w.git.commit(sha(50), { parents = {}, subject = SUBJECT, author = "Ada", at = 1 })
    eq(ok({ kind = "commit", sha = sha(50), subject = SUBJECT, message = SUBJECT, author = "Ada" }), w.resolve({ kind = "commit", rev = { kind = "full", sha = sha(50) } }))
  end)

  it("answers resolve_rev's local_failed for a revision naming no commit, reading nothing", function()
    local w = world()
    local r = w.resolve({ kind = "commit", rev = { kind = "short", rev = "0badc0de1" } })
    eq(err({ kind = "local_failed", op = "resolve_rev", detail = "0badc0de1 names no commit" }), r)
    eq({}, w.git.logs)
  end)

  it("fetches a commit the repository lacks once, by OID into refs/lookout/commit, and answers it", function()
    local w = world()
    w.git.commit(sha(50), { parents = { sha(49) }, subject = SUBJECT, author = "Ada", at = 1 }, { remote_only = true })
    local r = w.resolve({ kind = "commit", rev = { kind = "full", sha = sha(50) } })
    eq(ok({ kind = "commit", sha = sha(50), parent = sha(49), subject = SUBJECT, message = SUBJECT, author = "Ada" }), r)
    eq({ { sha(50) .. ":" .. commit_ref(sha(50)) } }, w.git.fetches)
  end)

  it("answers local_failed{op = review.commit} naming the SHA when git's log of it holds no commit, raising nothing", function()
    local w = world()
    w.git.commit(sha(50), { parents = { sha(49) }, subject = SUBJECT, author = "Ada", at = 1 })
    function w.git.log(range, opts, cb)
      w.git.logs[#w.git.logs + 1] = { range = range, opts = opts }
      cb(ok({}))
    end
    local r = w.resolve({ kind = "commit", rev = { kind = "full", sha = sha(50) } })
    eq(false, r.ok, vim.inspect(r))
    eq("local_failed", r.error.kind)
    eq("review.commit", r.error.op)
    truthy(r.error.detail:find(sha(50), 1, true), "the detail names the commit: " .. r.error.detail)
    eq(1, #w.git.logs, "one read of the commit itself")
  end)

  it("answers object_missing for a commit neither the repository nor origin has, after one refetch", function()
    local w = world()
    local r = w.resolve({ kind = "commit", rev = { kind = "full", sha = sha(50) } })
    eq(err({ kind = "object_missing", sha = sha(50) }), r)
    eq(1, #w.git.fetches, "one refetch (FR-074)")
  end)
end)

-- Catch-up requests ----------------------------------------------------------------------------------

describe("resolve a catch-up", function()
  it("asks catch_up for the current branch from its stored last-look point and answers its target", function()
    local w = world()
    w.catch_up_answer = ok({ kind = "since_last_look", branch = "main", from = sha(3), to = sha(4), groups = {} })
    eq(w.catch_up_answer, w.resolve({ kind = "since" }))
    eq({ { branch = "main" } }, w.catch_ups)
  end)

  it("starts the catch-up at a full SHA as given", function()
    local w = world()
    truthy(w.resolve({ kind = "since", rev = { kind = "full", sha = sha(3) } }).ok)
    eq({ { branch = "main", from = sha(3) } }, w.catch_ups)
    eq({}, w.git.resolved)
  end)

  it("starts the catch-up at a short revision resolved through git.resolve_rev", function()
    local w = world()
    w.git.revs["v1.0"] = sha(3)
    truthy(w.resolve({ kind = "since", rev = { kind = "short", rev = "v1.0" } }).ok)
    eq({ { branch = "main", from = sha(3) } }, w.catch_ups)
    eq({ "v1.0" }, w.git.resolved)
  end)

  it("answers resolve_rev's local_failed for a start naming no commit, asking no catch-up", function()
    local w = world()
    eq(err({ kind = "local_failed", op = "resolve_rev", detail = "nope names no commit" }), w.resolve({ kind = "since", rev = { kind = "short", rev = "nope" } }))
    eq({}, w.catch_ups)
  end)

  it("answers catch_up's failure as it is", function()
    local w = world()
    w.catch_up_answer = err({ kind = "local_failed", op = "catch_up.start", detail = "no start point chosen" })
    eq(w.catch_up_answer, w.resolve({ kind = "since" }))
  end)

  it("answers local_failed naming the detached HEAD, asking no catch-up: a catch-up is of a branch", function()
    local w = world()
    w.git.head = { kind = "detached", oid = sha(1) }
    local r = w.resolve({ kind = "since" })
    eq(false, r.ok)
    eq("local_failed", r.error.kind)
    eq("review.since", r.error.op)
    truthy(r.error.detail:find("detached", 1, true), r.error.detail)
    truthy(r.error.detail:find(sha(1):sub(1, 7), 1, true), r.error.detail)
    eq({}, w.catch_ups)
  end)

  it("answers local_failed naming a branch with no commit yet, asking no catch-up", function()
    local w = world()
    w.git.head = { kind = "unborn", name = "fresh" }
    local r = w.resolve({ kind = "since" })
    eq(false, r.ok)
    eq("review.since", r.error.op)
    truthy(r.error.detail:find("fresh", 1, true), r.error.detail)
    eq({}, w.catch_ups)
  end)

  it("answers a failed read of the repository's facts as it is", function()
    local w = world()
    w.git.fail.facts = { kind = "local_failed", op = "facts", detail = "git exited 128" }
    eq(err(w.git.fail.facts), w.resolve({ kind = "since" }))
    eq({}, w.catch_ups)
  end)
end)

-- The default request (FR-021) ----------------------------------------------------------------------

describe("resolve the default", function()
  it("on the head branch of an open PR, resolves that PR as a PR request: read, fetched and pinned", function()
    local w = world()
    w.git.head = { kind = "branch", name = "topic-142", oid = sha(342) }
    w.open_prs = { summary(142, "topic-142") }
    local d = w.pr(142, OPEN)
    eq(ok({ kind = "open_pr", pr = d.core, mode = { kind = "snapshot" } }), w.resolve({ kind = "default" }))
    eq({ 142 }, w.asked)
    eq(true, w.objects:pinned(142))
    eq({}, w.catch_ups)
  end)

  it("with several open PRs on the current branch, resolves the most recently updated", function()
    local w = world()
    w.git.head = { kind = "branch", name = "shared", oid = sha(1) }
    w.open_prs = { summary(5, "shared", 100), summary(6, "shared", 300), summary(7, "other", 900) }
    w.pr(6, OPEN)
    truthy(w.resolve({ kind = "default" }).ok)
    eq({ 6 }, w.asked)
  end)

  it("answers the PR's failure as a PR request does, leaving it unpinned", function()
    local w = world()
    w.git.head = { kind = "branch", name = "topic-142", oid = sha(342) }
    w.open_prs = { summary(142, "topic-142") }
    eq(err({ kind = "pr_not_found", number = 142 }), w.resolve({ kind = "default" }))
    eq(false, w.objects:pinned(142))
  end)

  it("on the default branch with no PR of its own, answers catch_up's target for that branch from its last-look point", function()
    local w = world()
    w.open_prs = { summary(9, "elsewhere") }
    w.catch_up_answer = ok({ kind = "since_last_look", branch = "main", from = sha(3), to = sha(4), groups = {} })
    eq(w.catch_up_answer, w.resolve({ kind = "default" }))
    eq({ { branch = "main" } }, w.catch_ups)
    eq({}, w.asked, "no PR-detail read")
  end)

  it("on another branch without a PR, answers a branch review from its merge base with the default branch, rooted at the working tree", function()
    local w = world()
    local head = { kind = "branch", name = "topic", oid = sha(60) }
    w.git.head = head
    w.topic_branch()
    local r = w.resolve({ kind = "default" })
    eq(ok({ kind = "branch", head = head, base_branch = "main", merge_base = sha(1), root = "/repo" }), r)
    eq({ "refs/heads/main" }, w.git.resolved, "the default branch's tip, by its full ref name")
    eq({ { sha(60), sha(1) } }, w.git.merge_bases)
    eq({}, w.asked)
    eq({}, w.catch_ups)
  end)

  it("with HEAD detached, answers a branch review of the detached HEAD from its merge base", function()
    local w = world()
    local head = { kind = "detached", oid = sha(60) }
    w.git.head = head
    w.git.commit(sha(60), { parents = { sha(1) }, subject = "Start topic", author = "Ada", at = 2 })
    w.git.commit(sha(2), { parents = { sha(1) }, subject = "Trunk", author = "Ada", at = 2 })
    w.default_branch = "trunk"
    w.git.revs["refs/heads/trunk"] = sha(2)
    w.git.bases[sha(60) .. ".." .. sha(2)] = sha(1)
    eq(ok({ kind = "branch", head = head, base_branch = "trunk", merge_base = sha(1), root = "/repo" }), w.resolve({ kind = "default" }))
  end)

  it("fetches the branch's commits once by OID when the merge base read misses one, then answers", function()
    local w = world()
    local head = { kind = "branch", name = "topic", oid = sha(60) }
    w.git.head = head
    w.topic_branch({ remote_only = true })
    eq(ok({ kind = "branch", head = head, base_branch = "main", merge_base = sha(1), root = "/repo" }), w.resolve({ kind = "default" }))
    eq(1, #w.git.fetches, "one refetch (FR-074)")
  end)

  it("answers resolve_rev's local_failed when the default branch names no local commit, reading no merge base", function()
    local w = world()
    w.git.head = { kind = "branch", name = "topic", oid = sha(60) }
    local r = w.resolve({ kind = "default" })
    eq(err({ kind = "local_failed", op = "resolve_rev", detail = "refs/heads/main names no commit" }), r)
    eq({}, w.git.merge_bases)
  end)

  it("answers a failed merge base read as it is", function()
    local w = world()
    w.git.head = { kind = "branch", name = "topic", oid = sha(60) }
    w.git.revs["refs/heads/main"] = sha(1)
    w.git.fail.merge_base = { kind = "local_failed", op = "merge_base", detail = "no merge base" }
    eq(err(w.git.fail.merge_base), w.resolve({ kind = "default" }))
  end)

  it("answers local_failed{op = review.default} naming a branch with no commit yet, reading and asking nothing", function()
    local w = world()
    w.git.head = { kind = "unborn", name = "fresh" }
    w.open_prs = { summary(3, "fresh") }
    local r = w.resolve({ kind = "default" })
    eq(false, r.ok)
    eq("local_failed", r.error.kind)
    eq("review.default", r.error.op)
    truthy(r.error.detail:find("fresh", 1, true), r.error.detail)
    eq({}, w.asked)
    eq({}, w.catch_ups)
    eq({}, w.git.resolved)
  end)

  it("answers a failed read of the repository's facts as it is", function()
    local w = world()
    w.git.fail.facts = { kind = "local_failed", op = "facts", detail = "git exited 128" }
    eq(err(w.git.fail.facts), w.resolve({ kind = "default" }))
    eq({}, w.asked)
    eq({}, w.catch_ups)
  end)

  it("resolves to the target core/target.choose_default names, from git's HEAD, the session's default branch and its open PRs", function()
    local target = require("lookout.core.target")
    local BRANCHES = { "main", "trunk", "topic", "feature/x" }
    property(function(rand)
      local heads = {
        { kind = "branch", name = BRANCHES[rand(1, #BRANCHES)], oid = sha(60) },
        { kind = "detached", oid = sha(60) },
        { kind = "unborn", name = BRANCHES[rand(1, #BRANCHES)] },
      }
      local prs = {}
      for i = 1, rand(0, 3) do
        prs[i] = summary(10 + i, BRANCHES[rand(1, #BRANCHES)], rand(1, 5))
      end
      return { head = heads[rand(1, 3)], default_branch = BRANCHES[rand(1, 2)], prs = prs }
    end, function(case)
      local w = world()
      w.git.head, w.default_branch, w.open_prs = case.head, case.default_branch, case.prs
      for _, p in ipairs(case.prs) do
        w.pr(p.number, OPEN)
      end
      w.topic_branch()
      local want = target.choose_default(case.head, case.default_branch, case.prs)
      local r = w.resolve({ kind = "default" })
      if want.kind == "open_pr" then
        truthy(r.ok, vim.inspect(r))
        eq("open_pr", r.value.kind)
        eq(want.number, r.value.pr.number)
        eq({ want.number }, w.asked)
      elseif want.kind == "since_last_look" then
        eq({ { branch = want.branch } }, w.catch_ups)
        eq(want.branch, r.value.branch)
      elseif want.kind == "branch" then
        eq(ok({ kind = "branch", head = want.head, base_branch = case.default_branch, merge_base = sha(1), root = "/repo" }), r)
      else
        eq("review.default", r.error.op)
      end
      if want.kind ~= "open_pr" then
        eq({}, w.asked)
      end
    end)
  end)
end)

---Runs `fn` and answers every defect it handed to async.surface.
---@param fn fun()
---@return string[]
local function surfaced_by(fn)
  local surfaced = {}
  patch.with_patched(patch.field(require("lookout.async"), "surface", function(msg)
    surfaced[#surfaced + 1] = msg
  end), fn)
  return surfaced
end

---Fails unless `surfaced` is one error naming `defect`, with a traceback.
---@param surfaced string[]
---@param defect string
---@param what string
local function surfaced_once(surfaced, defect, what)
  eq(1, #surfaced, what .. ": surfaced " .. vim.inspect(surfaced))
  truthy(surfaced[1]:find(defect, 1, true), what .. ": " .. surfaced[1])
  truthy(surfaced[1]:find("stack traceback", 1, true), what .. ": " .. surfaced[1])
end

---Fails unless `got` is one local_failed{op} whose detail is one line naming `defect`.
---@param got lookout.Result[]
---@param op string
---@param defect string
---@param what string
local function answered_defect(got, op, defect, what)
  eq(1, #got, what .. ": answers " .. vim.inspect(got))
  local e = results.error_of(got[1], what, "local_failed")
  eq(op, e.op, what)
  truthy(e.detail:find(defect, 1, true), what .. ": " .. e.detail)
  eq(nil, e.detail:find("\n", 1, true), what .. ": the detail is the error's first line")
end

---Each request, and every port its resolution calls: `git` methods, and `w`'s other ports by name.
---@type { what: string, request: lookout.TargetRequest, arrange: fun(w: table), ports: string[] }[]
local RESOLUTIONS = {
  {
    what = "an open PR",
    request = { kind = "pr", number = 7 },
    arrange = function(w)
      w.pr(7, OPEN)
    end,
    ports = { "gh.pr", "objects.pin", "objects.fetch_pr" },
  },
  {
    what = "a merged PR",
    request = { kind = "pr", number = 7 },
    arrange = function(w)
      w.pr(7, MERGED)
    end,
    ports = { "gh.pr", "objects.pin", "objects.fetch_pr", "objects.drop_reviewed" },
  },
  {
    what = "a commit",
    request = { kind = "commit", rev = { kind = "short", rev = "abc1234" } },
    arrange = function(w)
      w.git.revs.abc1234 = sha(50)
      w.git.commit(sha(50), { parents = { sha(49) }, subject = "Split util", author = "Ada", at = 1 })
    end,
    ports = { "git.resolve_rev", "objects.reads" },
  },
  {
    what = "a catch-up",
    request = { kind = "since", rev = { kind = "short", rev = "abc1234" } },
    arrange = function(w)
      w.git.revs.abc1234 = sha(50)
    end,
    ports = { "git.facts", "git.resolve_rev", "catch_up" },
  },
  {
    what = "the default, a branch review",
    request = { kind = "default" },
    arrange = function(w)
      w.git.head = { kind = "branch", name = "topic", oid = sha(60) }
      w.topic_branch()
    end,
    ports = { "git.facts", "session.default_branch", "session.open_prs", "git.resolve_rev", "objects.reads" },
  },
  {
    what = "the default, an open PR",
    request = { kind = "default" },
    arrange = function(w)
      w.git.head = { kind = "branch", name = "topic", oid = sha(207) }
      w.pr(7, OPEN)
      w.open_prs = { summary(7, "topic") }
    end,
    ports = { "gh.pr", "objects.fetch_pr" },
  },
  {
    what = "the default, a catch-up",
    request = { kind = "default" },
    arrange = function() end,
    ports = { "catch_up" },
  },
}

---Makes the port named "<holder>.<method>" (or "catch_up") raise.
local function break_port(w, name)
  local holder, method = name:match("^(%w+)%.([%w_]+)$")
  if holder then
    w[holder][method] = function()
      error(name .. " exploded")
    end
  else
    w.catch_up_defect = name .. " exploded"
  end
end

describe("a defect", function()
  it("raised in any port before the answer answers local_failed{targets.resolve} once, surfaces once and leaves no PR pinned", function()
    for _, c in ipairs(RESOLUTIONS) do
      for _, port in ipairs(c.ports) do
        local what = c.what .. " / " .. port
        local w = world()
        c.arrange(w)
        break_port(w, port)
        local got = {}
        surfaced_once(surfaced_by(function()
          w.targets:resolve(c.request, function(r)
            got[#got + 1] = r
          end)
        end), port .. " exploded", what)
        answered_defect(got, "targets.resolve", port .. " exploded", what)
        eq(false, w.objects:pinned(7), what .. ": the PR is unpinned")
      end
    end
  end)

  it("raised once a held port answered answers the caller all the same, the PR unpinned", function()
    local w = world()
    w.pr(7, OPEN)
    local answer_fetch
    w.objects.fetch_pr = function(_, _, _, cb)
      answer_fetch = cb
    end
    local got = {}
    w.targets:resolve({ kind = "pr", number = 7 }, function(r)
      got[#got + 1] = r
    end)
    eq({ {}, true }, { got, w.objects:pinned(7) }, "pinned while its objects are fetched")
    surfaced_once(surfaced_by(function()
      answer_fetch(nil) -- no Result: reading it raises in the flow
    end), "nil value", "the fetch")
    answered_defect(got, "targets.resolve", "nil value", "the fetch")
    eq(false, w.objects:pinned(7))
  end)

  it("a resolution that pins twice raises, its first pin released: it holds one pin", function()
    local w = world()
    w.pr(7, OPEN)
    local need = require("lookout.core.object_need")
    local need_pr = need.pr
    ---No request pins twice, so the resolution's own `pin`, a local of the function asking for the PR's
    ---need, is called once more, for PR 8, just before that function pins PR 7.
    local function pinning_first(n)
      local i = 1
      repeat
        local name, value = debug.getlocal(2, i)
        if name == "pin" then
          value(need_pr(8))
        end
        i = i + 1
      until name == nil
      return need_pr(n)
    end
    local got = {}
    surfaced_once(surfaced_by(function()
      patch.with_patched(patch.field(need, "pr", pinning_first), function()
        w.targets:resolve({ kind = "pr", number = 7 }, function(r)
          got[#got + 1] = r
        end)
      end)
    end), "pinned twice", "a second pin")
    answered_defect(got, "targets.resolve", "pinned twice", "a second pin")
    eq({ false, false }, { w.objects:pinned(7), w.objects:pinned(8) }, "nothing stays pinned")
  end)

  it("raised by the caller on its answer surfaces once and answers nothing more; the PR it was given stays pinned", function()
    for _, c in ipairs(RESOLUTIONS) do
      local w = world()
      c.arrange(w)
      local got = {}
      surfaced_once(surfaced_by(function()
        w.targets:resolve(c.request, function(r)
          got[#got + 1] = r
          error("caller defect")
        end)
      end), "caller defect", c.what)
      eq(1, #got, c.what .. ": answers")
      eq(true, got[1].ok, c.what .. ": " .. vim.inspect(got[1]))
      eq(got[1].value.pr ~= nil, w.objects:pinned(7), c.what .. ": pinned")
    end
  end)
end)

describe("resolve", function()
  it("raises for a value that is not a TargetRequest: the caller's defect", function()
    local w = world()
    local good, e = pcall(w.targets.resolve, w.targets, { kind = "bogus" }, function() end)
    eq(false, good)
    truthy(tostring(e):find("bogus", 1, true), tostring(e))
  end)
end)
