-- Session (AD-1, AD-13, AD-18, AD-23; FR-008, FR-072, FR-073, FR-076, FR-103): repository facts and the
-- repository choice, LC-2 driven by index_machine, single-flight refresh, the changed-head sync and the
-- prune it drives, and the `refreshed` event. Driven through Session.for_dir over fake late-bound
-- SessionPorts: an in-memory GitPort (refs, fetches that land at once), a fake gh, a settable clock and
-- recording notify, background and log ports. The real ObjectStore runs over the fake GitPort. The
-- temp-repository runs through the real adapters are CT-15's and CT-16's.

local MODULE = "lookout.orchestrator.session"

local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local ORIGIN = { name = "origin", url = "https://github.com/o/r.git" }
local ORIGIN_REPO = { host = "github.com", owner = "o", name = "r" }

local REFS = require("support.refs").of("o/r")
local pr_ref, base_ref = REFS.pr, REFS.base

---A PrSummary of PR n at `head`.
local function summary(n, head)
  return {
    number = n,
    title = "PR " .. n,
    author = { kind = "user", login = "alice" },
    is_draft = false,
    head_ref = "feature/" .. n,
    head_oid = head,
    base_ref = "main",
    updated_at = 0,
    review_requested = false,
    viewer_is_author = false,
    files = {},
    files_truncated = false,
  }
end

---A complete PrIndex of the given { n, head } pairs.
local function index_of(pairs_)
  local prs = vim.tbl_map(function(p)
    return summary(p[1], p[2])
  end, pairs_)
  return { prs = prs, total_open = #prs, shown = #prs }
end

local LOCAL_UNUSED = { "resolve_rev", "update_ref", "worktree_add", "worktree_remove", "worktree_list", "worktree_state", "hash_object" }

---The fake world: a GitPort over in-memory refs, a gh whose index answers `w.index` (held while
---`w.hold_index`), late binding recorded, a clock at `w.clock`, and every notice recorded.
local function fake_world(opts)
  opts = opts or {}
  local w = {
    head = { kind = "branch", name = "main", oid = sha(1) },
    remotes = { ORIGIN },
    remote_heads = { origin = "trunk" },
    fail = {}, ---@type table<string, lookout.Error>  git method -> its error
    refs = {}, ---@type table<string, string>
    fetches = {}, ---@type string[][]  each fetch's "<oid>:<ref>" specs
    fetch_sources = {}, ---@type string[]
    deletes = {}, ---@type { ref: string, old: string }[]
    facts_calls = 0,
    index = ok(index_of({})),
    hold_index = false,
    held = {}, ---@type fun(r: lookout.Result)[]
    index_calls = 0,
    max_asked = {}, ---@type integer[]
    parent = ok(nil),
    parent_calls = 0,
    bound = { dir = {}, repo = {}, gh_for = {} },
    clock = 1765411200,
    notified = {}, ---@type { msg: string, level: integer }[]
    backgrounds = {}, ---@type lookout.LoudError[]
    logged = {}, ---@type string[]
  }

  local git = {}
  function git.facts(cb)
    w.facts_calls = w.facts_calls + 1
    if w.fail.facts then
      return cb(err(w.fail.facts))
    end
    cb(ok({ toplevel = "/repo", common_dir = "/repo/.git", head = w.head, remotes = w.remotes, remote_heads = w.remote_heads }))
  end
  function git.list_refs(prefix, cb)
    local entries = {}
    for ref, oid in pairs(w.refs) do
      if vim.startswith(ref, prefix) then
        entries[#entries + 1] = { ref = ref, oid = oid }
      end
    end
    table.sort(entries, function(a, b)
      return a.ref < b.ref
    end)
    cb(ok(entries))
  end
  function git.read_ref(ref, cb)
    cb(ok(w.refs[ref]))
  end
  function git.fetch(source, specs, cb)
    w.fetch_sources[#w.fetch_sources + 1] = source
    w.fetches[#w.fetches + 1] = vim.tbl_map(function(s)
      return s.oid .. ":" .. s.ref
    end, specs)
    if w.fail.fetch then
      return cb(err(w.fail.fetch))
    end
    for _, s in ipairs(specs) do
      w.refs[s.ref] = s.oid
    end
    cb(ok(nil))
  end
  ---As `git update-ref -d <ref> <old>`: deletes only a ref still at `old`, else refuses to lock it.
  function git.delete_ref(ref, old, cb)
    w.deletes[#w.deletes + 1] = { ref = ref, old = old }
    if w.refs[ref] ~= old then
      return cb(err({ kind = "local_failed", op = "delete_ref", detail = "cannot lock ref " .. ref }))
    end
    w.refs[ref] = nil
    cb(ok(nil))
  end
  for _, m in ipairs(LOCAL_UNUSED) do
    git[m] = function()
      error("session_spec: git." .. m .. " is not used by the Session")
    end
  end

  local function release()
    local held = w.held
    w.held = {}
    for _, cb in ipairs(held) do
      cb(w.index)
    end
  end
  w.release = release

  local gh = {
    open_prs = function(max_prs, cb)
      w.index_calls = w.index_calls + 1
      w.max_asked[#w.max_asked + 1] = max_prs
      w.held[#w.held + 1] = cb
      if not w.hold_index then
        release()
      end
    end,
  }

  local config = require("lookout.core.config").parse(opts.config or {})
  assert(config.ok, vim.inspect(config))
  w.ports = {
    git = git,
    shared = require("lookout.shell.ports").repo_share(),
    gh = gh,
    now = function()
      return w.clock
    end,
    notify = function(msg, level)
      w.notified[#w.notified + 1] = { msg = msg, level = level }
    end,
    background = function(e)
      w.backgrounds[#w.backgrounds + 1] = e
    end,
    log = setmetatable({}, { -- a callable table, as shell/ports.lua's LogPort is
      __call = function(_, line)
        w.logged[#w.logged + 1] = line
      end,
    }),
    config = config.value,
    bind_dir = function(d)
      w.bound.dir[#w.bound.dir + 1] = d
    end,
    gh_for = function(r)
      w.bound.gh_for[#w.bound.gh_for + 1] = r
      return {
        fork_parent = function(cb)
          w.parent_calls = w.parent_calls + 1
          cb(w.parent)
        end,
      }
    end,
    bind_repo = function(r)
      w.bound.repo[#w.bound.repo + 1] = r
    end,
  }
  return w
end

---Waits until `got` holds `n` answers, then a little more for a late extra one; fails unless it holds
---exactly `n`, so each of `n` waiters answered once.
---@param got any[]
---@param n integer
---@param what string
local function settle(got, n, what)
  await(function()
    return #got >= n
  end, nil, what)
  vim.wait(20, function()
    return #got > n
  end, 5)
  eq(n, #got, what .. ": each answered once")
end

---Starts `start(cb)`, waits for its answer and a little more for a second one; returns the one answer.
---Fails when the call answered before it returned (NFR-001) or more than once.
local function answer_of(start, what)
  local got, returned = {}, false
  local early = false
  start(function(r)
    early = early or not returned
    got[#got + 1] = r
  end)
  returned = true
  settle(got, 1, what)
  eq(false, early, what .. " answers after it returns")
  return got[1]
end

---Session.for_dir over the world's ports; returns the Session and its answer.
local function open(w)
  local session
  local r = answer_of(function(cb)
    session = require(MODULE).for_dir("/repo", w.ports, cb)
  end, "Session.for_dir")
  truthy(session, "Session.for_dir returns the Session")
  return session, r
end

local function refresh(session, reason)
  return answer_of(function(cb)
    session:refresh(reason or "manual", cb)
  end, "session:refresh(" .. (reason or "manual") .. ")")
end

local function heads_of(state)
  local heads = {}
  for _, pr in ipairs(state.index and state.index.prs or {}) do
    heads[pr.number] = pr.head_oid
  end
  return heads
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

local GH_502 = { kind = "fetch_failed", from = "github", op = "LookoutOpenPrs", detail = "HTTP 502" }

describe("Session.for_dir", function()
  it("loads no lookout.shell module: an exempt orchestrator has no path to the screen (AD-22)", function()
    local saved = {}
    for name, mod in pairs(package.loaded) do
      if vim.startswith(name, "lookout.") then
        saved[name], package.loaded[name] = mod, nil
      end
    end
    local loaded, load_err = pcall(require, MODULE)
    local shell = vim.tbl_filter(function(name)
      return vim.startswith(name, "lookout.shell.")
    end, vim.tbl_keys(package.loaded))
    for name in pairs(package.loaded) do
      if vim.startswith(name, "lookout.") then
        package.loaded[name] = nil
      end
    end
    for name, mod in pairs(saved) do
      package.loaded[name] = mod
    end
    eq(true, loaded, load_err)
    eq({}, shell)
  end)

  it("keeps only the facts reader of ports.git: no other git method is called, none needs to exist", function()
    local w = fake_world()
    for _, m in ipairs(LOCAL_UNUSED) do
      w.ports.git[m] = nil
    end
    local session, r = open(w)
    eq(true, r.ok, vim.inspect(r))
    refresh(session, "manual")
    eq(2, w.facts_calls, "for_dir's choice and the refresh read the checkout's facts")
  end)

  it("binds the directory, chooses origin when it is no fork and answers RepoFacts with the default branch origin/HEAD names", function()
    local w = fake_world()
    local session, r = open(w)
    eq(true, r.ok, vim.inspect(r))
    eq(session, r.value, "it answers the Session it returned")
    eq({ "/repo" }, w.bound.dir)
    eq({ ORIGIN_REPO }, w.bound.gh_for, "the fork parent is asked of origin's repository")
    eq({ ORIGIN_REPO }, w.bound.repo, "gh is bound to the chosen repository")
    local facts = session:facts()
    eq({ reason = "origin", repo = ORIGIN_REPO, fetch = { kind = "remote", remote = "origin" } }, facts.github)
    eq("trunk", facts.default_branch)
    eq(w.head, facts.head)
    eq("/repo", facts.toplevel)
    eq({ kind = "empty" }, session:index_state(), "no index before the first refresh")
    eq(0, w.index_calls, "for_dir queries no index")
    truthy(session:objects(), "the ObjectStore is built")
  end)

  it("chooses the local remote of origin's fork parent, and the default branch that remote's HEAD names", function()
    local w = fake_world()
    w.remotes = { ORIGIN, { name = "upstream", url = "git@github.com:up/r.git" } }
    w.remote_heads = { origin = "trunk", upstream = "develop" }
    w.parent = ok({ owner = "up", name = "r" })
    local session = open(w)
    local up = { host = "github.com", owner = "up", name = "r" }
    eq({ reason = "fork_parent", repo = up, fetch = { kind = "remote", remote = "upstream" } }, session:facts().github)
    eq({ up }, w.bound.repo)
    eq("develop", session:facts().default_branch)
  end)

  it("with a repos override asks GitHub for no fork parent", function()
    local w = fake_world({ config = { repos = { ["/repo"] = "o/r" } } })
    local session = open(w)
    eq(0, w.parent_calls)
    eq("override", session:facts().github.reason)
    eq({ ORIGIN_REPO }, w.bound.repo)
  end)

  it("guesses main as the default branch when no remote-tracking HEAD names one, and says so once, in the log and to background", function()
    local w = fake_world()
    w.remote_heads = {}
    local session = open(w)
    eq("main", session:facts().default_branch)
    eq({ "local_failed", "default_branch" }, { w.backgrounds[1].kind, w.backgrounds[1].op })
    truthy(w.backgrounds[1].detail:find("lookout takes main", 1, true), w.backgrounds[1].detail)
    refresh(session, "manual")
    refresh(session, "focus")
    eq(1, #w.backgrounds, "a refresh reads the facts again and guesses again, unsaid")
    eq({ require("lookout.core.result").describe(w.backgrounds[1]) }, w.logged)
    eq({}, w.notified)
  end)

  it("says nothing of a default branch a remote-tracking HEAD names: the fetch remote's, or else origin's", function()
    for _, heads in ipairs({ { origin = "trunk", upstream = "develop" }, { origin = "trunk" } }) do
      local w = fake_world()
      w.remotes = { ORIGIN, { name = "upstream", url = "git@github.com:up/r.git" } }
      w.parent = ok({ owner = "up", name = "r" })
      w.remote_heads = heads
      eq(heads.upstream or heads.origin, open(w):facts().default_branch)
      eq({ {}, {} }, { w.backgrounds, w.logged })
    end
  end)

  it("raises on ports whose git has no facts reader, at the call: async.all would not see it missing", function()
    local w = fake_world()
    w.ports.git.facts = nil
    local good, e = pcall(require(MODULE).for_dir, "/repo", w.ports, function() end)
    eq(false, good)
    truthy(tostring(e):find("no facts reader", 1, true), tostring(e))
  end)

  it("outside a repository answers not_git_repo, switches LC-2 off and shows nothing; a manual refresh turns it back on", function()
    local w = fake_world()
    w.fail.facts = { kind = "not_git_repo", cwd = "/repo" }
    local session, r = open(w)
    eq(err({ kind = "not_git_repo", cwd = "/repo" }), r)
    eq({ kind = "off", reason = { kind = "not_git_repo", cwd = "/repo" } }, session:index_state())
    eq({}, w.notified)
    eq({}, w.backgrounds)

    eq(true, refresh(session, "focus").ok, "an automatic trigger answers the off state")
    eq("off", session:index_state().kind, "focus does not turn it back on")
    eq(0, w.index_calls)

    w.fail.facts = nil
    w.index = ok(index_of({ { 1, sha(11) } }))
    local again = refresh(session, "manual")
    eq(true, again.ok, vim.inspect(again))
    eq("fresh", session:index_state().kind)
    eq({ ORIGIN_REPO }, w.bound.repo, "the repository is chosen on the reset")
    eq("trunk", session:facts().default_branch)
  end)

  it("whose fork-parent read fails answers it, leaves LC-2 failing and passes it to background once; the next refresh reads the parent again", function()
    local w = fake_world()
    local failed = { kind = "fetch_failed", from = "github", op = "fork_parent", detail = "HTTP 502" }
    w.parent = err(failed)
    local session, r = open(w)
    eq(err(failed), r)
    eq("failing", session:index_state().kind)
    eq(failed, session:index_state().error)
    eq({ failed }, w.backgrounds)
    eq({}, w.notified)
    eq({}, w.bound.repo, "no repository is chosen in origin's place")
    eq(0, w.index_calls, "no repository-scoped read runs")

    w.parent = ok(nil)
    eq(true, refresh(session, "focus").ok)
    eq(2, w.parent_calls, "the refresh read the parent again")
    eq({ ORIGIN_REPO }, w.bound.repo)
    eq("fresh", session:index_state().kind)
  end)

  it("raises from facts() and objects() before it chose the repository, and after a choice that failed", function()
    local w = fake_world()
    local facts, held = w.ports.git.facts, nil
    w.ports.git.facts = function(cb)
      held = cb -- the choice waits on the checkout's facts
    end
    local answered
    local session = require(MODULE).for_dir("/repo", w.ports, function(r)
      answered = r
    end)
    for _, method in ipairs({ "facts", "objects" }) do
      local done, e = pcall(session[method], session)
      eq(false, done, method .. "() before the choice raises")
      truthy(tostring(e):find(method .. "() before for_dir chose the repository", 1, true), tostring(e))
    end
    facts(assert(held, "the choice reads the facts"))
    await(function()
      return answered ~= nil
    end, nil, "Session.for_dir")
    eq(true, answered.ok, vim.inspect(answered))
    truthy(session:facts(), "facts() once chosen")
    truthy(session:objects(), "objects() once chosen")

    local quiet = fake_world()
    quiet.fail.facts = { kind = "not_git_repo", cwd = "/repo" }
    local outside = open(quiet)
    for _, method in ipairs({ "facts", "objects" }) do
      eq(false, (pcall(outside[method], outside)), method .. "() after a failed choice raises")
    end
  end)

  it("answers choice() at any time without raising: pending while it chooses, then chosen with the facts facts() answers", function()
    local w = fake_world()
    local facts, held = w.ports.git.facts, nil
    w.ports.git.facts = function(cb)
      held = cb
    end
    local answered
    local session = require(MODULE).for_dir("/repo", w.ports, function(r)
      answered = r
    end)
    eq({ kind = "pending" }, session:choice())
    facts(assert(held, "the choice reads the facts"))
    await(function()
      return answered ~= nil
    end, nil, "Session.for_dir")
    eq({ kind = "chosen", facts = session:facts() }, session:choice())
  end)

  it("answers choice() failed with the error of a choice that failed, and chosen once a refresh chose again", function()
    local w = fake_world()
    local failed = { kind = "fetch_failed", from = "github", op = "fork_parent", detail = "HTTP 502" }
    w.parent = err(failed)
    local session = open(w)
    eq({ kind = "failed", error = failed }, session:choice())

    w.parent = ok(nil)
    eq(true, refresh(session, "focus").ok)
    eq("chosen", session:choice().kind)
    eq(ORIGIN_REPO, session:choice().facts.github.repo)

    local quiet = fake_world()
    quiet.fail.facts = { kind = "not_git_repo", cwd = "/repo" }
    eq({ kind = "failed", error = { kind = "not_git_repo", cwd = "/repo" } }, open(quiet):choice())
  end)

  it("answers choice() failed with local_failed{for_dir} after a choice that raised, never pending forever", function()
    local w = fake_world()
    w.ports.git.facts = function()
      error("facts exploded")
    end
    local session, r
    surfaced_once(surfaced_by(function()
      session, r = open(w)
    end), "facts exploded")
    eq(false, r.ok)
    local choice = session:choice()
    eq("failed", choice.kind)
    eq(r.error, choice.error)
    eq("local_failed", choice.error.kind)
  end)

  it("whose ObjectStore cannot be built has chosen nothing: choice() answers failed, facts() and objects() raise, and the next refresh chooses again", function()
    local w = fake_world()
    local object_store = require("lookout.orchestrator.object_store")
    local new = object_store.new
    object_store.new = function()
      object_store.new = new -- once: the refresh builds it
      error("store exploded")
    end
    local session, r
    local opened, e = pcall(surfaced_by, function()
      session, r = open(w)
    end)
    object_store.new = new
    truthy(opened, tostring(e))
    eq(false, r.ok)
    eq({ kind = "failed", error = r.error }, session:choice())
    for _, method in ipairs({ "facts", "objects" }) do
      eq(false, (pcall(session[method], session)), method .. "() raises")
    end

    eq(true, refresh(session, "focus").ok)
    eq({ kind = "chosen", facts = session:facts() }, session:choice())
    truthy(session:objects(), "objects() once chosen")
  end)

  it("defers triggers that arrive while it chooses and replays them through refresh after its answer: one index query, each answered once", function()
    local w = fake_world()
    w.index = ok(index_of({ { 1, sha(11) } }))
    local order, got = {}, {}
    local session = require(MODULE).for_dir("/repo", w.ports, function(r)
      order[#order + 1] = "for_dir"
      got.for_dir = r
    end)
    for _, reason in ipairs({ "manual", "focus" }) do
      session:refresh(reason, function(r)
        order[#order + 1] = reason
        got[reason] = r
      end)
    end
    eq({}, order, "nothing answers before the choice does")
    eq(0, w.index_calls, "no index query before the repository is chosen")
    eq(1, w.facts_calls, "only for_dir's choice reads the facts yet")
    settle(order, 3, "for_dir and the deferred triggers")
    eq({ "for_dir", "manual", "focus" }, order, "for_dir answers first, then each deferred trigger once")
    eq(true, got.for_dir.ok)
    eq(1, w.index_calls, "the second deferred trigger joined the first's refresh")
    eq(1, w.parent_calls, "the replayed refresh did not choose again")
    eq({ ORIGIN_REPO }, w.bound.repo)
    eq("fresh", session:index_state().kind)
    eq(ok(session:index_state()), got.manual)
    eq(ok(session:index_state()), got.focus)
  end)

  it("AS-028: whose choice raises answers local_failed{for_dir}, logs the traceback, surfaces it and passes it to background; a deferred trigger then chooses again", function()
    local w = fake_world()
    local facts = w.ports.git.facts
    local exploding = true
    w.ports.git.facts = function(cb)
      if exploding then
        exploding = false -- once: the deferred trigger's choice reads the facts
        error("facts exploded")
      end
      facts(cb)
    end
    local got = {}
    surfaced_once(surfaced_by(function()
      local session = require(MODULE).for_dir("/repo", w.ports, function(r)
        got.for_dir = r
      end)
      session:refresh("focus", function(r)
        got.focus = r
      end)
      await(function()
        return got.for_dir ~= nil and got.focus ~= nil
      end, nil, "for_dir and its deferred trigger")
    end), "facts exploded")
    local r = got.for_dir
    eq(false, r.ok)
    eq("local_failed", r.error.kind)
    eq("for_dir", r.error.op)
    truthy(r.error.detail:find("facts exploded", 1, true), r.error.detail)
    eq(nil, r.error.detail:find("\n", 1, true), "the detail is the error's first line")
    eq(1, #w.logged)
    truthy(w.logged[1]:find("facts exploded", 1, true), w.logged[1])
    truthy(w.logged[1]:find("stack traceback", 1, true), "the log keeps the traceback")
    eq({ r.error }, w.backgrounds, "an automatic failure goes to background")
    eq({}, w.notified)
    eq(true, got.focus.ok, vim.inspect(got.focus))
    eq("fresh", got.focus.value.kind, "the deferred focus trigger went")
    eq({ ORIGIN_REPO }, w.bound.repo, "and chose the repository the raise left unchosen")
    eq(1, w.facts_calls, "the raising read reached no facts; the deferred choice read them once")
  end)

  it("whose callback raises surfaces it once and still replays every deferred trigger, past one that raises", function()
    local w = fake_world()
    local answered, got = 0, {}
    local surfaced = surfaced_by(function()
      local session = require(MODULE).for_dir("/repo", w.ports, function()
        answered = answered + 1
        error("caller defect")
      end)
      session:refresh("focus", function()
        error("trigger defect")
      end)
      session:refresh("focus", function(r)
        got[#got + 1] = r
      end)
      settle(got, 1, "the second deferred trigger")
    end)
    eq(1, answered)
    eq(true, got[1].ok, vim.inspect(got[1]))
    eq(2, #surfaced, vim.inspect(surfaced))
    truthy(surfaced[1]:find("caller defect", 1, true), surfaced[1])
    truthy(surfaced[2]:find("trigger defect", 1, true), surfaced[2])
    eq({}, w.logged, "the choice itself met no defect")
  end)
end)

describe("session:refresh", function()
  it("returns at once and joins triggers while it runs: one index query, one answer each, one refreshed event", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) } }))
    w.hold_index = true
    local events = 0
    session:on_refreshed(function()
      events = events + 1
    end)
    local got = {}
    for _, reason in ipairs({ "manual", "focus", "enter" }) do
      session:refresh(reason, function(r)
        got[#got + 1] = r
      end)
    end
    eq({}, got, "nothing answers before the index does")
    eq(1, w.index_calls, "one index query for three triggers")
    w.release()
    settle(got, 3, "the three triggers")
    for _, r in ipairs(got) do
      eq(ok(session:index_state()), r)
    end
    eq(1, events, "refreshed once")
  end)

  it("passes max_prs to the index query and answers the fresh state", function()
    local w = fake_world({ config = { max_prs = 7 } })
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) } }))
    local r = refresh(session)
    eq({ 7 }, w.max_asked)
    eq(true, r.ok)
    eq("fresh", r.value.kind)
    eq(w.clock, r.value.at)
    eq(w.index.value, r.value.index)
  end)

  it("fetches every head on the first refresh and only the moved head on the next (FR-103)", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) }, { 2, sha(12) } }))
    refresh(session)
    eq({ { sha(11) .. ":" .. pr_ref(1), sha(12) .. ":" .. pr_ref(2) } }, w.fetches)
    eq({ "origin" }, w.fetch_sources, "fetched from the chosen remote")

    w.fetches = {}
    w.index = ok(index_of({ { 1, sha(11) }, { 2, sha(22) } }))
    refresh(session)
    eq({ { sha(22) .. ":" .. pr_ref(2) } }, w.fetches)
    eq({ [1] = sha(11), [2] = sha(22) }, heads_of(session:index_state()))
  end)

  it("with no moved head fetches nothing", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) } }))
    refresh(session)
    w.fetches = {}
    eq(true, refresh(session).ok)
    eq({}, w.fetches)
    eq(2, w.index_calls)
  end)

  it("prunes the refs of a PR no longer open before it answers", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) }, { 9, sha(19) } }))
    refresh(session)
    w.refs[base_ref(9)] = sha(5)
    w.index = ok(index_of({ { 1, sha(11) } }))
    refresh(session)
    eq(nil, w.refs[pr_ref(9)])
    eq(nil, w.refs[base_ref(9)])
    eq(sha(11), w.refs[pr_ref(1)])
  end)

  it("reads the checkout's facts again, so facts() follows HEAD", function()
    local w = fake_world()
    local session = open(w)
    w.head = { kind = "branch", name = "topic", oid = sha(2) }
    refresh(session)
    eq(w.head, session:facts().head)
    eq("origin", session:facts().github.reason, "the repository choice is kept")
  end)

  it("whose index query fails still takes the checkout's facts, so facts() follows HEAD while GitHub cannot be reached", function()
    local w = fake_world()
    local session = open(w)
    refresh(session)
    w.head = { kind = "branch", name = "topic", oid = sha(2) }
    w.index = err(GH_502)
    local seen
    session:on_refreshed(function(state)
      seen = { state = state.kind, head = session:facts().head }
    end)
    eq(err(GH_502), refresh(session))
    eq({ state = "stale", head = w.head }, seen, "a subscriber of that refresh already sees it")
    eq("origin", session:facts().github.reason, "the repository choice is kept")
  end)

  it("whose index query fails with no good index answers it and leaves LC-2 failing with no fetch; a manual one shows its line once", function()
    local w = fake_world()
    local session = open(w)
    w.index = err(GH_502)
    local r = refresh(session, "manual")
    eq(err(GH_502), r)
    local state = session:index_state()
    eq({ kind = "failing", tried_at = w.clock, error = GH_502 }, state)
    eq({}, w.fetches)
    eq({}, w.deletes)
    eq(1, #w.notified)
    eq(require("lookout.core.result").describe(GH_502), w.notified[1].msg)
    eq(vim.log.levels.ERROR, w.notified[1].level)
    eq({}, w.backgrounds, "a user action's failure is not a background notice")
  end)

  it("whose index query fails after a good one keeps the last good index as stale; an automatic one passes it to background", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) } }))
    refresh(session)
    local good_at = w.clock
    w.clock = w.clock + 60
    w.index = err(GH_502)
    eq(err(GH_502), refresh(session, "focus"))
    local state = session:index_state()
    eq("stale", state.kind)
    eq(good_at, state.at)
    eq(w.clock, state.tried_at)
    eq({ [1] = sha(11) }, heads_of(state))
    eq({ GH_502 }, w.backgrounds)
    eq({}, w.notified)
  end)

  it("whose changed-head fetch fails keeps the last good index as stale, says so on every manual refresh and retries that head on the next one", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) } }))
    refresh(session)
    w.index = ok(index_of({ { 1, sha(21) } }))
    local down = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "unreachable" }
    w.fail.fetch = down
    eq(err(down), refresh(session, "manual"))
    local state = session:index_state()
    eq("stale", state.kind)
    eq(down, state.error)
    eq({ [1] = sha(11) }, heads_of(state), "the last good index")
    local line = { msg = require("lookout.core.result").describe(down), level = vim.log.levels.ERROR }
    eq({ line }, w.notified)
    eq(err(down), refresh(session, "manual"))
    eq({ line, line }, w.notified, "each manual refresh says it, not the first alone")
    eq({}, w.backgrounds, "a user action's failure is not a background notice")
    eq(err(down), refresh(session, "focus"))
    eq({ down }, w.backgrounds, "an automatic one's is")
    eq({ line, line }, w.notified)
    eq({ line.msg, line.msg, line.msg }, w.logged, "logged once each")

    w.fail.fetch = nil
    w.fetches = {}
    eq(true, refresh(session).ok)
    eq({ { sha(21) .. ":" .. pr_ref(1) } }, w.fetches, "the head still to fetch")
    eq("fresh", session:index_state().kind)
  end)

  ---A Session over one good index whose PR 1 then moved, so its next refresh syncs that head.
  local function moved_head()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) } }))
    refresh(session)
    w.index = ok(index_of({ { 1, sha(21) } }))
    return w, session
  end

  ---Refreshes, fails unless `defect` surfaced once, and returns the refresh's answer.
  local function refresh_surfacing(session, reason, defect)
    local r
    surfaced_once(surfaced_by(function()
      r = refresh(session, reason)
    end), defect)
    return r
  end

  for _, case in ipairs({ { reason = "manual", shows = "notify at ERROR" }, { reason = "focus", shows = "background" } }) do
    it(("whose changed-head sync raises shows it once itself, a %s one through %s, and logs its traceback once"):format(case.reason, case.shows), function()
      local w, session = moved_head()
      w.ports.git.list_refs = function()
        error("list_refs exploded")
      end
      local r = refresh_surfacing(session, case.reason, "list_refs exploded")
      eq(false, r.ok)
      eq("local_failed", r.error.kind)
      eq("objects.sync_heads", r.error.op)
      eq("stale", session:index_state().kind)
      eq(1, #w.logged, vim.inspect(w.logged))
      truthy(w.logged[1]:find("list_refs exploded", 1, true), w.logged[1])
      truthy(w.logged[1]:find("stack traceback", 1, true), w.logged[1])
      if case.reason == "manual" then
        eq({ { msg = require("lookout.core.result").describe(r.error), level = vim.log.levels.ERROR } }, w.notified)
        eq({}, w.backgrounds)
      else
        eq({}, w.notified)
        eq({ r.error }, w.backgrounds)
      end
    end)
  end

  it("whose changed-head fetch raises tells it once in all: it surfaces, and neither the ObjectStore nor the Session shows it again", function()
    local w, session = moved_head()
    w.ports.git.fetch = function()
      error("fetch exploded")
    end
    local r = refresh_surfacing(session, "manual", "fetch exploded")
    eq(false, r.ok)
    eq(err(r.error), r, "a waiter gets a plain Result")
    eq("objects.fetch", r.error.op)
    eq({}, w.backgrounds)
    eq({}, w.notified)
    eq(1, #w.logged, vim.inspect(w.logged))
  end)

  it("whose prune raises answers the fresh index; the defect is logged once and surfaced", function()
    local w = fake_world()
    local session = open(w)
    w.ports.git.list_refs = function()
      error("list_refs exploded") -- only the prune lists refs: no head changed
    end
    eq(true, refresh_surfacing(session, "manual", "list_refs exploded").ok)
    eq("fresh", session:index_state().kind)
    eq(1, #w.logged, vim.inspect(w.logged))
    truthy(w.logged[1]:find("list_refs exploded", 1, true), w.logged[1])
    eq({}, w.notified)
    eq({}, w.backgrounds)
  end)

  it("whose index query fails quietly switches LC-2 off and shows nothing, even when manual (FR-073)", function()
    local w = fake_world()
    local session = open(w)
    w.index = err({ kind = "gh_missing" })
    eq(err({ kind = "gh_missing" }), refresh(session, "manual"))
    eq({ kind = "off", reason = { kind = "gh_missing" } }, session:index_state())
    eq({}, w.notified)
    eq({}, w.backgrounds)
  end)

  it("while rate limited answers a manual refresh rate_limited{reset_at} and shows it on every press, with no index query; automatic ones answer the state silently", function()
    local w = fake_world()
    local session = open(w)
    local limited = { kind = "rate_limited", reset_at = w.clock + 600 }
    w.index = err(limited)
    eq(err(limited), refresh(session, "manual"))
    eq(1, w.index_calls)

    eq(err(limited), refresh(session, "manual"))
    eq(err(limited), refresh(session, "manual"))
    eq(1, w.index_calls, "a gated refresh calls no gh")
    eq(3, #w.notified, "each manual press shows the line")
    eq(ok(session:index_state()), refresh(session, "focus"))
    eq(ok(session:index_state()), refresh(session, "enter"))
    eq(3, #w.notified)
    eq({}, w.backgrounds)
    eq(1, w.index_calls)

    w.clock = limited.reset_at
    w.index = ok(index_of({}))
    eq(true, refresh(session, "focus").ok)
    eq(2, w.index_calls, "the first trigger after the reset queries")
  end)

  it("on enter skips while the last attempt is inside the TTL and refreshes past it (NFR-004)", function()
    local w = fake_world({ config = { ttl_s = 120 } })
    local session = open(w)
    refresh(session, "manual")
    w.clock = w.clock + 119
    eq(ok(session:index_state()), refresh(session, "enter"))
    eq(1, w.index_calls)
    w.clock = w.clock + 1
    refresh(session, "enter")
    eq(2, w.index_calls)
  end)

  it("fires refreshed after a failed refresh too, and not after its unsubscribe or a skipped trigger", function()
    local w = fake_world({ config = { ttl_s = 120 } })
    local session = open(w)
    local seen = {}
    local unsubscribe = session:on_refreshed(function(state)
      seen[#seen + 1] = state.kind
    end)
    w.index = err(GH_502)
    refresh(session, "focus")
    eq({ "failing" }, seen)
    w.index = ok(index_of({}))
    refresh(session, "manual")
    eq({ "failing", "fresh" }, seen)
    refresh(session, "enter")
    eq({ "failing", "fresh" }, seen, "a skipped trigger is no refresh")
    unsubscribe()
    refresh(session, "manual")
    eq({ "failing", "fresh" }, seen)
  end)

  it("shows the failure of an automatic refresh a manual trigger joined with notify at ERROR, not background", function()
    local w = fake_world()
    local session = open(w)
    w.index = err(GH_502)
    w.hold_index = true
    local got = {}
    for _, reason in ipairs({ "focus", "manual" }) do
      session:refresh(reason, function(r)
        got[#got + 1] = r
      end)
    end
    eq(1, w.index_calls, "the manual trigger joined the automatic refresh")
    w.release()
    await(function()
      return #got == 2
    end, nil, "both triggers")
    eq({ err(GH_502), err(GH_502) }, got)
    eq(1, #w.notified, "shown once, as the manual trigger's")
    eq(require("lookout.core.result").describe(GH_502), w.notified[1].msg)
    eq(vim.log.levels.ERROR, w.notified[1].level)
    eq({}, w.backgrounds)
  end)

  it("whose prune fails answers the fresh index and leaves LC-2 fresh; the ObjectStore shows the failure, the Session nothing", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) }, { 9, sha(19) } }))
    refresh(session)
    local locked = { kind = "local_failed", op = "update-ref", detail = "packed-refs.lock exists" }
    w.ports.git.delete_ref = function(ref, old, cb)
      w.deletes[#w.deletes + 1] = { ref = ref, old = old }
      cb(err(locked))
    end
    local seen = {}
    session:on_refreshed(function(state)
      seen[#seen + 1] = state.kind
    end)
    w.clock = w.clock + 60
    w.index = ok(index_of({ { 1, sha(11) } }))
    local r = refresh(session, "manual")
    eq(true, r.ok, vim.inspect(r))
    eq({ kind = "fresh", at = w.clock, tried_at = w.clock, index = w.index.value }, r.value)
    eq(r.value, session:index_state())
    eq({ { ref = pr_ref(9), old = sha(19) } }, w.deletes, "the prune ran")
    eq(sha(19), w.refs[pr_ref(9)], "the ref the failed prune could not delete")
    eq({ locked }, w.backgrounds, "once, by the ObjectStore")
    eq({}, w.notified, "a manual refresh does not show the prune's failure again")
    eq({ "fresh" }, seen)
  end)

  it("AS-028: whose flow raises answers every waiter local_failed{refresh}, logs the traceback, surfaces it, shows it and clears the flight", function()
    local w = fake_world()
    local session = open(w)
    w.index = ok(index_of({ { 1, sha(11) } }))
    refresh(session)
    local before = session:index_state()
    local exploding = false
    w.ports.now = function()
      if exploding then
        error("clock exploded")
      end
      return w.clock
    end
    local events = 0
    session:on_refreshed(function()
      events = events + 1
    end)
    w.hold_index = true
    local got = {}
    for _, reason in ipairs({ "manual", "focus" }) do
      session:refresh(reason, function(r)
        got[#got + 1] = r
      end)
    end
    exploding = true -- the flow raises when it stamps the index, after the index answered
    surfaced_once(surfaced_by(function()
      w.release()
      settle(got, 2, "both waiters")
    end), "clock exploded")
    eq(got[1], got[2])
    local e = got[1].error
    eq(false, got[1].ok)
    eq("local_failed", e.kind)
    eq("refresh", e.op)
    truthy(e.detail:find("clock exploded", 1, true), e.detail)
    eq(nil, e.detail:find("\n", 1, true), "the detail is the error's first line")
    eq(1, #w.logged)
    truthy(w.logged[1]:find("clock exploded", 1, true), w.logged[1])
    truthy(w.logged[1]:find("stack traceback", 1, true), "the log keeps the traceback")
    eq(1, #w.notified, "a manual waiter: notify, once")
    eq(require("lookout.core.result").describe(e), w.notified[1].msg)
    eq(vim.log.levels.ERROR, w.notified[1].level)
    eq({}, w.backgrounds)
    eq(1, events, "refreshed still fires")
    eq(before, session:index_state(), "LC-2 is left as it was")

    exploding = false
    w.hold_index = false
    w.index = ok(index_of({ { 1, sha(21) } }))
    local again = refresh(session, "manual")
    eq(true, again.ok, vim.inspect(again))
    eq(3, w.index_calls, "the next refresh goes instead of joining the flight that raised")
    eq({ [1] = sha(21) }, heads_of(session:index_state()))
  end)

  it("whose index query fails with an error outside the closed set logs the illegal LC-2 step with its event and cause, and answers local_failed{refresh}", function()
    local w = fake_world()
    local session = open(w)
    local before = session:index_state()
    w.index = err({ kind = "bogus" })
    local r
    surfaced_once(surfaced_by(function()
      r = refresh(session, "focus")
    end), "LC-2 has no fail from empty")
    eq(false, r.ok)
    eq("local_failed", r.error.kind)
    eq("refresh", r.error.op)
    eq(1, #w.logged)
    local line = w.logged[1]
    truthy(line:find("LC-2 has no fail from empty: error kind outside the closed set: bogus", 1, true), line)
    truthy(line:find("stack traceback", 1, true), "the log keeps the traceback")
    eq({ r.error }, w.backgrounds, "an automatic refresh's failure goes to background")
    eq(before, session:index_state(), "LC-2 is left as it was")
  end)

  it("answers every waiter past a notify, a subscriber and a waiter that raise, surfaces each defect, and the next refresh goes", function()
    local w = fake_world()
    local session = open(w)
    w.index = err(GH_502)
    w.hold_index = true
    w.ports.notify = function()
      error("notify defect")
    end
    local seen, got = {}, {}
    session:on_refreshed(function()
      error("subscriber defect")
    end)
    session:on_refreshed(function(state)
      seen[#seen + 1] = state.kind
    end)
    session:refresh("manual", function()
      error("waiter defect")
    end)
    session:refresh("manual", function(r)
      got[#got + 1] = r
    end)
    local surfaced = surfaced_by(function()
      w.release()
      settle(got, 1, "the second waiter")
    end)
    eq({ err(GH_502) }, got)
    eq({ "failing" }, seen)
    eq(3, #surfaced, vim.inspect(surfaced))
    for i, defect in ipairs({ "notify defect", "subscriber defect", "waiter defect" }) do
      truthy(surfaced[i]:find(defect, 1, true), surfaced[i])
    end
    w.index, w.hold_index = ok(index_of({})), false
    surfaced_once(surfaced_by(function()
      eq(true, refresh(session, "focus").ok)
    end), "subscriber defect")
    eq(2, w.index_calls)
  end)

  it("a gated manual refresh whose notify raises is still answered, and the defect surfaces", function()
    local w = fake_world()
    local session = open(w)
    local limited = { kind = "rate_limited", reset_at = w.clock + 600 }
    w.index = err(limited)
    refresh(session, "focus")
    w.ports.notify = function()
      error("notify defect")
    end
    surfaced_once(surfaced_by(function()
      eq(err(limited), refresh(session, "manual"))
    end), "notify defect")
  end)
end)
