-- orchestrator/history (US9, US11; FR-060 to FR-062, FR-104; AD-14, AD-22): blame to PR with the
-- commit->PR cache, blame_commit from a vim-fugitive blame line's commit (AS-075), the published
-- catch-up since the last look, and done's CAS move of the last-look
-- ref. Driven through History.new(objects, ports) over in-memory port fakes (an ObjectStore whose reads
-- answer from a table, a LocalGitPort, gh, the commit-prs cache, the start picker, the default branch and
-- the config), then over the real git adapter and
-- ObjectStore in a temp repository for the last-look CAS, recent merges, real blobs and blame.

local MODULE = "lookout.orchestrator.history"

local history_core = require("lookout.core.history")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local DEFAULT = "main"
local HEAD = sha(100)
local GITHUB_DOWN = { kind = "fetch_failed", from = "github", op = "LookoutCommitPrs", detail = "HTTP 502" }

local function actor(login)
  return { kind = "user", login = login }
end

local function merged_pr(n, base, at)
  return { number = n, title = "PR " .. n, author = actor("carol"), base_ref = base or DEFAULT, state = { kind = "merged", at = at or 1000 } }
end

local function open_pr(n)
  return { number = n, title = "PR " .. n, author = actor("dave"), base_ref = DEFAULT, state = { kind = "open" } }
end

---`git blame --porcelain` for one line of `commit`.
local function porcelain(commit, summary)
  return {
    commit .. " 3 3 1",
    "author Carol",
    "author-mail <carol@example.com>",
    "summary " .. summary,
    "filename src/user.lua",
    "\tlocal x = 1",
  }
end

local function hunk(old_count, new_count)
  local old_lines, new_lines = {}, {}
  for i = 1, old_count do
    old_lines[i] = "old " .. i
  end
  for i = 1, new_count do
    new_lines[i] = "new " .. i
  end
  return { old_start = 1, old_count = old_count, new_start = 1, new_count = new_count, old_lines = old_lines, new_lines = new_lines }
end

local function file_diff(path, status, hunks, old_path)
  return { path = path, old_path = old_path, status = status, binary = false, hunks = hunks or {} }
end

---One record of git's raw diff: the head side's blob (nil for a deleted file).
local function change(path, status, blob, previous_path)
  return { path = path, previous_path = previous_path, status = status, blob = blob }
end

---@class history_spec.World
---@field revs table<string, lookout.Result>       resolve_rev answers by rev
---@field refs table<string, string>               refs and their values
---@field blame table<string, lookout.Result>      blame_line answers by "<path>:<line>"
---@field logs table<string, lookout.Result>       log answers by range
---@field diffs table<string, lookout.Result>      diff answers by "<base>..<head>"
---@field changes table<string, lookout.Result>    diff_files answers by "<base>..<head>"
---@field attrs table<string, table>               check_attr marks by commit
---@field prs table<string, lookout.Result>        gh.commit_prs answers by commit
---@field cache table<string, lookout.PrRef[]>     the commit-prs cache
---@field calls table<string, any[][]>             every port call, by name
---@field held { cb: fun(r: lookout.Result), answer: lookout.Result }[]
---@field hold table<string, true>                 port names whose answers wait for release()
---@field fail table<string, lookout.Result>       a failing answer per port name
---@field choices { merges: lookout.RecentMerge[], on_choice: fun(m: lookout.RecentMerge?) }[]
---@field notified { msg: string, level: integer }[]
---@field needs lookout.ObjectNeed[]

---@return history_spec.World
local function world()
  local w = {
    revs = { HEAD = ok(HEAD), ["refs/heads/main"] = ok(HEAD) },
    refs = {},
    blame = {},
    logs = {},
    diffs = {},
    changes = {},
    attrs = {},
    prs = {},
    cache = {},
    calls = {},
    held = {},
    hold = {},
    fail = {},
    choices = {},
    notified = {},
    needs = {},
  }

  ---Records the call, then answers `cb` with the failure set for `name`, or `value`, now or (held) on release.
  local function answer(name, args, cb, value)
    w.calls[name] = w.calls[name] or {}
    table.insert(w.calls[name], args)
    local r = w.fail[name] or value
    if w.hold[name] then
      w.held[#w.held + 1] = { cb = cb, answer = r }
      return
    end
    cb(r)
  end

  function w.release()
    local held = w.held
    w.held = {}
    for _, h in ipairs(held) do
      h.cb(h.answer)
    end
  end

  local function missing(what)
    return err({ kind = "local_failed", op = "fake", detail = "the fake world has no " .. what })
  end

  w.git = {
    resolve_rev = function(rev, cb)
      answer("resolve_rev", { rev }, cb, w.revs[rev] or missing("rev " .. rev))
    end,
    read_ref = function(ref, cb)
      answer("read_ref", { ref }, cb, ok(w.refs[ref]))
    end,
    update_ref = function(ref, new, old, cb)
      local now = w.refs[ref]
      if w.fail.update_ref or now ~= old then
        return answer("update_ref", { ref, new, old }, cb, ok({ moved = false, now = now }))
      end
      w.refs[ref] = new
      answer("update_ref", { ref, new, old }, cb, ok({ moved = true }))
    end,
    hash_object = function(text, cb)
      answer("hash_object", { text }, cb, missing("hash_object: a catch-up's blob is git's raw diff id"))
    end,
  }

  local reads = {
    blame_line = function(rev, path, line, with_contents, cb)
      answer("blame_line", { rev, path, line, with_contents }, cb, w.blame[path .. ":" .. line] or missing("blame"))
    end,
    log = function(range, opts, cb)
      answer("log", { range, opts }, cb, w.logs[range] or missing("log " .. range))
    end,
    diff = function(base, head, paths, context, cb)
      answer("diff", { base, head, paths, context }, cb, w.diffs[base .. ".." .. head] or missing("diff"))
    end,
    diff_files = function(base, head, cb)
      answer("diff_files", { base, head }, cb, w.changes[base .. ".." .. head] or missing("diff_files"))
    end,
    check_attr = function(source, paths, cb)
      answer("check_attr", { source, paths }, cb, ok(w.attrs[source] or {}))
    end,
    show = function(rev, path, cb)
      answer("show", { rev, path }, cb, missing("show: a catch-up reads no file content"))
    end,
  }
  w.objects = {
    reads = function(_, need)
      w.needs[#w.needs + 1] = need
      return reads
    end,
  }

  w.gh = {
    commit_prs = function(commit, cb)
      answer("commit_prs", { commit }, cb, w.prs[commit] or ok({}))
    end,
  }
  w.store = {
    commit_prs_get = function(commit, cb)
      answer("commit_prs_get", { commit }, cb, ok(w.cache[commit]))
    end,
    commit_prs_put = function(commit, prs, cb)
      if not w.fail.commit_prs_put then
        w.cache[commit] = history_core.join_prs(w.cache[commit] or {}, prs)
      end
      answer("commit_prs_put", { commit, prs }, cb, ok(nil))
    end,
  }
  w.ports = {
    git = w.git,
    gh = w.gh,
    store = w.store,
    start_picker = {
      choose = function(merges, on_choice)
        w.choices[#w.choices + 1] = { merges = merges, on_choice = on_choice }
      end,
    },
    notify = function(msg, level)
      w.notified[#w.notified + 1] = { msg = msg, level = level }
    end,
    now = function()
      return 2000
    end,
    default_branch = function()
      w.calls.default_branch = (w.calls.default_branch or 0) + 1
      return w.default_branch
    end,
    config = { generated = { lockfiles = { "package-lock.json" } } },
  }
  w.default_branch = DEFAULT
  return w
end

---History.new over the world's ports: two arguments; the default branch and the lockfiles come from them.
local function new_history(w)
  return require(MODULE).new(w.objects, w.ports)
end

local function count(w, name)
  return #(w.calls[name] or {})
end

local collector = require("orchestrator.support.answers").collect

---A buffer snapshot of src/user.lua (`no_path`: a buffer that is not a file of the repository).
local function snapshot(opts)
  opts = opts or {}
  return {
    bufnr = opts.bufnr or 1,
    path = not opts.no_path and (opts.path or "src/user.lua") or nil,
    lines = opts.lines or { "a", "b", "c" },
    changedtick = 3,
  }
end

---What `h:blame` answers, collected.
local function blame(h, snap, line)
  local got, cb = collector()
  h:blame(snap, line, cb)
  return got
end

---Runs `fn` with vim.schedule collecting instead of scheduling: the errors the scheduled functions raise.
local function surfaced(fn)
  local real, scheduled = vim.schedule, {}
  vim.schedule = function(f)
    scheduled[#scheduled + 1] = f
  end
  local fine, why = xpcall(fn, debug.traceback)
  vim.schedule = real
  truthy(fine, why)
  return vim.tbl_map(function(f)
    local returned, e = pcall(f)
    eq(false, returned, "only a defect is scheduled")
    return tostring(e)
  end, scheduled)
end

-- Blame to PR (US9, FR-060, FR-104) ------------------------------------------------------------------------

describe("blame", function()
  it("blames HEAD with the buffer's lines through need.oids({ head }) and answers the PR merged into the default branch", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.prs[commit] = ok({ merged_pr(120) })
    local got = blame(new_history(w), snapshot({ lines = { "one", "two", "three (unsaved)" } }), 3)
    eq({ ok({ kind = "pr", pr = merged_pr(120), commit = commit }) }, got)
    eq({ { "HEAD" } }, w.calls.resolve_rev)
    eq({ { kind = "oids", oids = { HEAD } } }, w.needs)
    eq({ { HEAD, "src/user.lua", 3, { "one", "two", "three (unsaved)" } } }, w.calls.blame_line)
    eq({ { commit } }, w.calls.commit_prs)
  end)

  it("FR-060: chooses the PR merged into the given default branch, not one merged into another branch", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.prs[commit] = ok({ merged_pr(125, "trunk", 900), merged_pr(120, "main", 500) })
    w.default_branch = "trunk"
    local got = blame(new_history(w), snapshot(), 3)
    eq(125, got[1].value.pr.number)
  end)

  it("FR-060: asks its port for the default branch at each blame, so a Session fact changed since new is honored", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.prs[commit] = ok({ merged_pr(125, "trunk", 900), merged_pr(120, "main", 500) })
    local h = new_history(w)
    eq(120, blame(h, snapshot(), 3)[1].value.pr.number)
    w.default_branch = "trunk"
    eq(125, blame(h, snapshot(), 3)[1].value.pr.number)
  end)

  it("answers the commit itself when no PR merged into the default branch holds it (a direct push)", function()
    local w = world()
    local commit = sha(8)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Trim the old module"))
    local got = blame(new_history(w), snapshot(), 3)
    eq({ ok({ kind = "commit", commit = commit, summary = "Trim the old module", git_author = "Carol" }) }, got)
  end)

  it("answers uncommitted for a line no commit has yet, asking GitHub and the cache nothing", function()
    local w = world()
    w.blame["src/user.lua:3"] = ok(porcelain(("0"):rep(40), "Not Committed Yet"))
    local got = blame(new_history(w), snapshot(), 3)
    eq({ ok({ kind = "uncommitted" }) }, got)
    eq(0, count(w, "commit_prs"))
    eq(0, count(w, "commit_prs_get"))
  end)

  it("FR-104: caches the commit's PRs once a merged PR is found, so another line of the commit asks GitHub nothing", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.blame["src/user.lua:7"] = ok(porcelain(commit, "Add login form"))
    local prs = { merged_pr(120), merged_pr(125, "release/1.x", 5000) }
    w.prs[commit] = ok(prs)
    local h = new_history(w)
    local first = blame(h, snapshot(), 3)
    local second = blame(h, snapshot(), 7)
    eq(1, count(w, "commit_prs"))
    eq({ { commit, prs } }, w.calls.commit_prs_put)
    eq(first, second)
    eq(120, second[1].value.pr.number)
  end)

  it("FR-104: a cached answer is used while GitHub fails", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.cache[commit] = { merged_pr(120) }
    w.fail.commit_prs = err(GITHUB_DOWN)
    local got = blame(new_history(w), snapshot(), 3)
    eq({ ok({ kind = "pr", pr = merged_pr(120), commit = commit }) }, got)
    eq(0, count(w, "commit_prs"))
  end)

  it("caches no answer without a merged PR (GitHub's {} for a commit it does not know yet): the next blame asks again", function()
    local w = world()
    local commit = sha(9)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Not pushed yet"))
    local h = new_history(w)
    eq("commit", blame(h, snapshot(), 3)[1].value.kind)
    eq(0, count(w, "commit_prs_put"))
    w.prs[commit] = ok({ merged_pr(140) })
    local later = blame(h, snapshot(), 3)
    eq(2, count(w, "commit_prs"))
    eq({ ok({ kind = "pr", pr = merged_pr(140), commit = commit }) }, later)
  end)

  it("caches no answer whose only PR is still open: it may merge later", function()
    local w = world()
    local commit = sha(9)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "In review"))
    w.prs[commit] = ok({ open_pr(150) })
    eq("commit", blame(new_history(w), snapshot(), 3)[1].value.kind)
    eq(0, count(w, "commit_prs_put"))
  end)

  it("answers GitHub's failure when the commit's PRs are not cached", function()
    local w = world()
    w.blame["src/user.lua:3"] = ok(porcelain(sha(7), "Add login form"))
    w.fail.commit_prs = err(GITHUB_DOWN)
    eq({ err(GITHUB_DOWN) }, blame(new_history(w), snapshot(), 3))
  end)

  it("warns about a cache it cannot read and asks GitHub instead", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.prs[commit] = ok({ merged_pr(120) })
    w.fail.commit_prs_get = err({ kind = "local_failed", op = "commit_prs.get", detail = "commit-prs.json: not JSON" })
    local got = blame(new_history(w), snapshot(), 3)
    eq(120, got[1].value.pr.number)
    eq(1, #w.notified)
    eq(vim.log.levels.WARN, w.notified[1].level)
    truthy(w.notified[1].msg:find("commit-prs.json", 1, true), w.notified[1].msg)
  end)

  it("warns about a cache write that fails and still answers", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.prs[commit] = ok({ merged_pr(120) })
    w.fail.commit_prs_put = err({ kind = "local_failed", op = "commit_prs.put", detail = "disk full" })
    local got = blame(new_history(w), snapshot(), 3)
    eq(120, got[1].value.pr.number)
    eq(1, #w.notified)
    truthy(w.notified[1].msg:find("disk full", 1, true), w.notified[1].msg)
  end)

  it("a buffer that is not a file of the repository answers local_failed{op = 'blame'} and runs no git", function()
    local w = world()
    local got = blame(new_history(w), snapshot({ bufnr = 4, no_path = true }), 1)
    eq(1, #got)
    eq("local_failed", got[1].error.kind)
    eq("blame", got[1].error.op)
    eq(0, count(w, "resolve_rev"))
  end)

  it("answers a HEAD that does not resolve as is", function()
    local w = world()
    local unborn = err({ kind = "local_failed", op = "resolve_rev", detail = "HEAD names no commit" })
    w.revs.HEAD = unborn
    eq({ unborn }, blame(new_history(w), snapshot(), 3))
  end)

  it("answers a blame read failure as is", function()
    local w = world()
    local missing = err({ kind = "object_missing", sha = HEAD })
    w.blame["src/user.lua:3"] = missing
    eq({ missing }, blame(new_history(w), snapshot(), 3))
  end)

  it("answers output that is not blame porcelain as local_failed{op = 'blame'}", function()
    local w = world()
    w.blame["src/user.lua:3"] = ok({ "fatal: something else" })
    local got = blame(new_history(w), snapshot(), 3)
    eq("local_failed", got[1].error.kind)
    eq("blame", got[1].error.op)
  end)

  it("returns before GitHub answers, and answers once it does", function()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.prs[commit] = ok({ merged_pr(120) })
    w.hold.commit_prs = true
    local got = blame(new_history(w), snapshot(), 3)
    eq(0, #got)
    w.release()
    eq(1, #got)
  end)
end)

describe("blame stale work (NFR-006)", function()
  local function held_world()
    local w = world()
    local commit = sha(7)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.blame["src/user.lua:4"] = ok(porcelain(commit, "Add login form"))
    w.prs[commit] = ok({ merged_pr(120) })
    return w
  end

  it("a blame whose buffer is left before GitHub answers is discarded, never answered", function()
    local w = held_world()
    w.hold.commit_prs = true
    local h = new_history(w)
    local got = blame(h, snapshot({ bufnr = 5 }), 3)
    h:buf_leave(5)
    w.release()
    eq(0, #got)
    eq(0, count(w, "commit_prs_put"))
  end)

  it("a second blame of the same buffer discards the first", function()
    local w = held_world()
    w.hold.blame_line = true
    local h = new_history(w)
    local first = blame(h, snapshot({ bufnr = 5 }), 3)
    local second = blame(h, snapshot({ bufnr = 5 }), 4)
    w.release()
    eq(0, #first)
    eq(1, #second)
  end)

  it("leaving another buffer leaves this buffer's blame to answer", function()
    local w = held_world()
    w.hold.commit_prs = true
    local h = new_history(w)
    local got = blame(h, snapshot({ bufnr = 5 }), 3)
    h:buf_leave(6)
    w.release()
    eq(1, #got)
  end)
end)

describe("blame at each of its awaits", function()
  local PORTS = { "resolve_rev", "blame_line", "commit_prs_get", "commit_prs", "commit_prs_put" }

  ---How many calls each port took.
  local function counts(w)
    local out = {}
    for _, name in ipairs(PORTS) do
      out[name] = count(w, name)
    end
    return out
  end

  for _, held in ipairs(PORTS) do
    it(("FR-031: a blame left while %s is out ends there: no further port is asked and nobody is answered"):format(held), function()
      for _, left in ipairs({ false, true }) do
        local w = world()
        w.blame["src/user.lua:3"] = ok(porcelain(sha(7), "Add login form"))
        w.prs[sha(7)] = ok({ merged_pr(120) })
        w.hold[held] = true
        local h = new_history(w)
        local got = blame(h, snapshot({ bufnr = 5 }), 3)
        local before = counts(w)
        eq(1, before[held])
        if left then
          h:buf_leave(5)
        end
        w.release()
        eq(left and 0 or 1, #got, left and "left" or "control: not left")
        eq(left and before or { resolve_rev = 1, blame_line = 1, commit_prs_get = 1, commit_prs = 1, commit_prs_put = 1 }, counts(w))
      end
    end)
  end
end)

-- Blame from a commit fugitive's blame names (AS-075) ---------------------------------------------------

describe("blame_commit", function()
  local COMMIT = sha(7)
  local ABBREV = COMMIT:sub(1, 8)

  ---A world where fugitive's abbreviation resolves to COMMIT, whose log names its subject and author.
  local function commit_world()
    local w = world()
    w.revs[ABBREV] = ok(COMMIT)
    w.logs[COMMIT] = ok({ { sha = COMMIT, parents = { sha(6) }, subject = "Add login form", author = "Carol", at = 100 } })
    return w
  end

  ---What `h:blame_commit` answers for the blame buffer `bufnr`, collected.
  local function blame_commit(h, bufnr, rev)
    local got, cb = collector()
    h:blame_commit(bufnr, rev, cb)
    return got
  end

  it("AS-075: resolves fugitive's abbreviation, reads the commit through need.oids({ commit }) and answers the PR merged into the default branch", function()
    local w = commit_world()
    w.prs[COMMIT] = ok({ merged_pr(125, "release/1.x", 900), merged_pr(120) })
    local got = blame_commit(new_history(w), 9, ABBREV)
    eq({ ok({ kind = "pr", pr = merged_pr(120), commit = COMMIT }) }, got)
    eq({ { ABBREV } }, w.calls.resolve_rev)
    eq({ { kind = "oids", oids = { COMMIT } } }, w.needs)
    eq({ { COMMIT, { max_count = 1 } } }, w.calls.log)
    eq({ { COMMIT } }, w.calls.commit_prs)
    eq(0, count(w, "blame_line"))
  end)

  it("AS-075: answers the commit itself, with its subject and author, when no PR merged into the default branch holds it", function()
    local w = commit_world()
    w.prs[COMMIT] = ok({ open_pr(150) })
    eq({ ok({ kind = "commit", commit = COMMIT, summary = "Add login form", git_author = "Carol" }) }, blame_commit(new_history(w), 9, ABBREV))
    eq(0, count(w, "commit_prs_put"))
  end)

  it("FR-104: shares blame's commit-prs cache: a commit a blame cached asks GitHub nothing", function()
    local w = commit_world()
    w.blame["src/user.lua:3"] = ok(porcelain(COMMIT, "Add login form"))
    w.prs[COMMIT] = ok({ merged_pr(120) })
    local h = new_history(w)
    blame(h, snapshot(), 3)
    eq({ ok({ kind = "pr", pr = merged_pr(120), commit = COMMIT }) }, blame_commit(h, 9, ABBREV))
    eq(1, count(w, "commit_prs"))
  end)

  it("answers an abbreviation that names no commit as is, reading nothing more", function()
    local w = commit_world()
    local unknown = err({ kind = "local_failed", op = "resolve_rev", detail = "deadbeef names no commit" })
    w.revs.deadbeef = unknown
    eq({ unknown }, blame_commit(new_history(w), 9, "deadbeef"))
    eq(0, count(w, "log"))
    eq(0, count(w, "commit_prs"))
  end)

  it("answers a log read failure as is", function()
    local w = commit_world()
    local missing = err({ kind = "object_missing", sha = COMMIT })
    w.logs[COMMIT] = missing
    eq({ missing }, blame_commit(new_history(w), 9, ABBREV))
  end)

  it("answers local_failed{op = 'blame'} naming the commit when its log lists no commit", function()
    local w = commit_world()
    w.logs[COMMIT] = ok({})
    local got = blame_commit(new_history(w), 9, ABBREV)
    eq("local_failed", got[1].error.kind)
    eq("blame", got[1].error.op)
    truthy(got[1].error.detail:find(COMMIT, 1, true), got[1].error.detail)
  end)

  it("NFR-006: a blame_commit whose blame buffer is left before GitHub answers is discarded, never answered", function()
    local w = commit_world()
    w.prs[COMMIT] = ok({ merged_pr(120) })
    w.hold.commit_prs = true
    local h = new_history(w)
    local got = blame_commit(h, 9, ABBREV)
    h:buf_leave(9)
    w.release()
    eq(0, #got)
    eq(0, count(w, "commit_prs_put"))
  end)

  it("NFR-006: a second blame of the same blame buffer discards the first", function()
    local w = commit_world()
    w.hold.log = true
    local h = new_history(w)
    local first = blame_commit(h, 9, ABBREV)
    local second = blame_commit(h, 9, ABBREV)
    w.release()
    eq(0, #first)
    eq(1, #second)
  end)
end)

-- The cached list of a commit asked about for two branches (FR-104) ----------------------------------------

describe("a commit cached for another branch", function()
  it("FR-104: gains the PR merged into the branch asked about now, which then answers without GitHub", function()
    local w = world()
    local commit = sha(7)
    local backport, landed = merged_pr(125, "release/1.x", 900), merged_pr(120, "main", 500)
    w.blame["src/user.lua:3"] = ok(porcelain(commit, "Add login form"))
    w.cache[commit] = { backport }
    w.prs[commit] = ok({ landed })
    local h = new_history(w)
    eq(120, blame(h, snapshot(), 3)[1].value.pr.number)
    eq({ backport, landed }, w.cache[commit])
    w.fail.commit_prs = err(GITHUB_DOWN)
    eq(120, blame(h, snapshot(), 3)[1].value.pr.number, "answered from the cache while GitHub fails")
    eq(1, count(w, "commit_prs"))
  end)
end)

-- Catch-up since the last look (US11, FR-061, FR-062) -----------------------------------------------------

local FROM, MERGE, DIRECT = sha(10), sha(11), sha(12)
local PR_COMMIT = sha(20)
---The blobs git's raw diff names at each commit.
local USER_BLOB, LOCK_BLOB, NEW_BLOB = sha(201), sha(202), sha(203)

---main's first-parent history FROM <- MERGE (#120, merging PR_COMMIT) <- DIRECT, the branch's head.
---The raw diff lists its files in another order than the -U0 diff: they are joined by path.
local function catch_up_world()
  local w = world()
  w.revs["refs/heads/main"] = ok(DIRECT)
  w.logs[FROM .. ".." .. DIRECT] = ok({
    { sha = DIRECT, parents = { MERGE }, subject = "Trim the old module", author = "Erin", at = 300 },
    { sha = MERGE, parents = { FROM, PR_COMMIT }, subject = "Merge pull request #120 from lookout/login", author = "Bob", at = 200 },
  })
  w.diffs[FROM .. ".." .. MERGE] = ok({ file_diff("src/user.lua", "M", { hunk(1, 2), hunk(0, 1) }) })
  w.diffs[MERGE .. ".." .. DIRECT] = ok({
    file_diff("src/old.lua", "D", { hunk(4, 0) }),
    file_diff("package-lock.json", "M", { hunk(1, 1) }),
    file_diff("src/new.lua", "R", { hunk(1, 1) }, "src/older.lua"),
  })
  w.changes[FROM .. ".." .. MERGE] = ok({ change("src/user.lua", "M", USER_BLOB) })
  w.changes[MERGE .. ".." .. DIRECT] = ok({
    change("src/new.lua", "R", NEW_BLOB, "src/older.lua"),
    change("src/old.lua", "D"),
    change("package-lock.json", "M", LOCK_BLOB),
  })
  w.attrs[DIRECT] = { ["src/new.lua"] = true }
  w.prs[MERGE] = ok({ merged_pr(120, "main", 200) })
  return w
end

---What `h.catch_up` answers, collected.
local function catch_up(h, request)
  local got, cb = collector()
  h.catch_up(request, cb)
  return got
end

local EXPECTED_GROUPS = {
  {
    kind = "pr",
    pr = merged_pr(120, "main", 200),
    commit = MERGE,
    files = {
      { path = "src/user.lua", status = "M", additions = 3, deletions = 1, blob = USER_BLOB, generated = false, threads = 0 },
    },
  },
  {
    kind = "direct",
    commit = DIRECT,
    subject = "Trim the old module",
    files = {
      { path = "package-lock.json", status = "M", additions = 1, deletions = 1, blob = LOCK_BLOB, generated = true, threads = 0 },
      { path = "src/new.lua", old_path = "src/older.lua", status = "R", additions = 1, deletions = 1, blob = NEW_BLOB, generated = true, threads = 0 },
      { path = "src/old.lua", status = "D", additions = 0, deletions = 4, generated = false, threads = 0 },
    },
  },
}

---The calls of a port, sorted by their argument `at` (parallel work has no fixed order).
local function sorted_calls(w, name, at)
  local calls = vim.deepcopy(w.calls[name] or {})
  table.sort(calls, function(a, b)
    return a[at] < b[at]
  end)
  return calls
end

describe("catch_up", function()
  it("AS-060: from the last-look ref, the first-parent log from..head through need.oids({ from }), grouped oldest first by merged PR", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local got = catch_up(new_history(w), { branch = "main" })
    eq({ ok({ kind = "since_last_look", branch = "main", from = FROM, to = DIRECT, groups = EXPECTED_GROUPS }) }, got)
    eq({ { "refs/heads/main" } }, w.calls.resolve_rev)
    eq({ { "refs/lookout/last-look/main" } }, w.calls.read_ref)
    eq({ { FROM .. ".." .. DIRECT, { first_parent = true } } }, w.calls.log)
    truthy(#w.needs >= 1, "reads through the ObjectStore")
    for _, need in ipairs(w.needs) do
      eq({ kind = "oids", oids = { FROM } }, need)
    end
    eq({ { FROM, MERGE, {}, 0 }, { MERGE, DIRECT, {}, 0 } }, sorted_calls(w, "diff", 2))
    eq(0, #w.choices)
  end)

  it("files: -U0 hunk counts, the rename's old path, no blob for a deletion, git's raw diff blob joined by path, check-attr marks before lockfile names", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local got = catch_up(new_history(w), { branch = "main" })
    eq(EXPECTED_GROUPS[2].files, got[1].value.groups[2].files)
    eq({ { FROM, MERGE }, { MERGE, DIRECT } }, sorted_calls(w, "diff_files", 2))
    eq(0, count(w, "show"), "reads no file content")
    eq(0, count(w, "hash_object"), "hashes nothing: git's raw diff names the blob")
  end)

  it("a copy the raw diff finds (the -U0 diff shows an addition) takes its blob by path", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.diffs[FROM .. ".." .. MERGE] = ok({ file_diff("src/user_copy.lua", "A", { hunk(0, 2) }) })
    w.changes[FROM .. ".." .. MERGE] = ok({ change("src/user_copy.lua", "C", USER_BLOB, "src/user.lua") })
    local got = catch_up(new_history(w), { branch = "main" })
    eq({ { path = "src/user_copy.lua", status = "A", additions = 2, deletions = 0, blob = USER_BLOB, generated = false, threads = 0 } }, got[1].value.groups[1].files)
  end)

  it("a commit that changes no file has a group with no files and asks check-attr nothing (it takes no empty path list)", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.diffs[MERGE .. ".." .. DIRECT] = ok({})
    w.changes[MERGE .. ".." .. DIRECT] = ok({})
    local got = catch_up(new_history(w), { branch = "main" })
    eq({ kind = "direct", commit = DIRECT, subject = "Trim the old module", files = {} }, got[1].value.groups[2])
    eq({ MERGE }, vim.tbl_map(function(c)
      return c[1]
    end, w.calls.check_attr))
  end)

  it("a changed file git's raw diff names no blob for answers local_failed{op = 'catch_up'} naming it and its commit", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.changes[MERGE .. ".." .. DIRECT] = ok({ change("src/new.lua", "R", NEW_BLOB, "src/older.lua"), change("src/old.lua", "D") })
    local got = catch_up(new_history(w), { branch = "main" })
    eq(1, #got)
    eq("local_failed", got[1].error.kind)
    eq("catch_up", got[1].error.op)
    truthy(got[1].error.detail:find("package-lock.json", 1, true), got[1].error.detail)
    truthy(got[1].error.detail:find(DIRECT, 1, true), got[1].error.detail)
  end)

  it("takes the lockfile names from its config port's generated.lockfiles", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.ports.config = { generated = { lockfiles = { "user.lua" } } }
    local got = catch_up(new_history(w), { branch = "main" })
    eq("src/user.lua", got[1].value.groups[1].files[1].path)
    eq(true, got[1].value.groups[1].files[1].generated, "named like a configured lockfile")
    eq("package-lock.json", got[1].value.groups[2].files[1].path)
    eq(false, got[1].value.groups[2].files[1].generated, "a lockfile name no longer configured")
  end)

  it("AS-063: a request's from wins over the stored last-look point, which it never reads", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = MERGE
    local got = catch_up(new_history(w), { branch = "main", from = FROM })
    eq(FROM, got[1].value.from)
    eq(EXPECTED_GROUPS, got[1].value.groups)
    eq(0, count(w, "read_ref"))
  end)

  it("FR-062: without a last-look point offers the recent merges, newest first, and starts at the chosen merge's first parent", function()
    local w = catch_up_world()
    local OLDER, OLDER_PARENT = sha(5), sha(4)
    w.logs[DIRECT] = ok({
      { sha = DIRECT, parents = { MERGE }, subject = "Trim the old module", author = "Erin", at = 300 },
      { sha = MERGE, parents = { FROM, PR_COMMIT }, subject = "Merge pull request #120 from lookout/login", author = "Bob", at = 200 },
      { sha = FROM, parents = { OLDER }, subject = "base", author = "Ann", at = 150 },
      { sha = OLDER, parents = { OLDER_PARENT, sha(3) }, subject = "Merge pull request #100 from lookout/old", author = "Bob", at = 100 },
    })
    local got = catch_up(new_history(w), { branch = "main" })
    eq(0, #got, "waits for the choice")
    eq(1, #w.choices)
    eq({
      { merge = MERGE, from = FROM, subject = "Merge pull request #120 from lookout/login", at = 200 },
      { merge = OLDER, from = OLDER_PARENT, subject = "Merge pull request #100 from lookout/old", at = 100 },
    }, w.choices[1].merges)
    local scan = w.calls.log[1]
    eq(DIRECT, scan[1])
    eq(true, scan[2].first_parent)
    truthy(type(scan[2].max_count) == "number" and scan[2].max_count >= 1, "the scan is bounded")
    eq({ kind = "oids", oids = { DIRECT } }, w.needs[1])
    w.choices[1].on_choice(w.choices[1].merges[1])
    eq(1, #got)
    eq(FROM, got[1].value.from)
    eq(EXPECTED_GROUPS, got[1].value.groups)
  end)

  it("FR-062: a dismissed start choice answers local_failed{op = 'catch_up.start'}", function()
    local w = catch_up_world()
    w.logs[DIRECT] = ok({ { sha = MERGE, parents = { FROM, PR_COMMIT }, subject = "Merge", author = "Bob", at = 200 } })
    local got = catch_up(new_history(w), { branch = "main" })
    w.choices[1].on_choice(nil)
    eq(1, #got)
    eq("local_failed", got[1].error.kind)
    eq("catch_up.start", got[1].error.op)
  end)

  it("a branch with no merge to start from answers local_failed{op = 'catch_up.start'} naming it, and offers no choice", function()
    local w = catch_up_world()
    w.logs[DIRECT] = ok({ { sha = DIRECT, parents = { FROM }, subject = "only", author = "Erin", at = 300 } })
    local got = catch_up(new_history(w), { branch = "main" })
    eq(0, #w.choices)
    eq("catch_up.start", got[1].error.op)
    truthy(got[1].error.detail:find("main", 1, true), got[1].error.detail)
  end)

  it("a catch-up already at its head has no groups", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = DIRECT
    w.logs[DIRECT .. ".." .. DIRECT] = ok({})
    local got = catch_up(new_history(w), { branch = "main" })
    eq({ ok({ kind = "since_last_look", branch = "main", from = DIRECT, to = DIRECT, groups = {} }) }, got)
  end)

  ---A world whose main has `n` direct pushes after its last-look point, each changing one file.
  local function long_world(n)
    local w = world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local log, parent = {}, FROM
    for i = 1, n do
      local commit = sha(300 + i)
      table.insert(log, 1, { sha = commit, parents = { parent }, subject = "push " .. i, author = "Erin", at = 300 + i })
      w.diffs[parent .. ".." .. commit] = ok({ file_diff("src/user.lua", "M", { hunk(1, 1) }) })
      w.changes[parent .. ".." .. commit] = ok({ change("src/user.lua", "M", USER_BLOB) })
      parent = commit
    end
    w.revs["refs/heads/main"] = ok(parent)
    w.logs[FROM .. ".." .. parent] = ok(log)
    return w
  end

  it("reads at most 8 commits at a time, however long the range, and answers them all in order", function()
    local w = long_world(20)
    w.hold.commit_prs, w.hold.diff = true, true
    local got = catch_up(new_history(w), { branch = "main" })
    local most, rounds = 0, 0
    while #w.held > 0 do
      most, rounds = math.max(most, #w.held), rounds + 1
      truthy(rounds < 100, "the catch-up ends")
      w.release()
    end
    eq(8, most, "reads in flight at once")
    eq(1, #got)
    local subjects = vim.tbl_map(function(g)
      return g.subject
    end, got[1].value.groups)
    eq(20, #subjects)
    eq({ "push 1", "push 20" }, { subjects[1], subjects[20] })
  end)

  it("a commit that cannot be read ends the catch-up with its failure, and no further commit is started", function()
    local w = long_world(20)
    w.hold.commit_prs = true
    w.fail.commit_prs = err(GITHUB_DOWN)
    local got = catch_up(new_history(w), { branch = "main" })
    w.release()
    eq({ err(GITHUB_DOWN) }, got)
    eq({}, w.held)
    eq(8, count(w, "commit_prs"))
  end)

  it("FR-104: caches a merged PR GitHub names for a commit, and the next catch-up reads it from the cache", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local h = new_history(w)
    catch_up(h, { branch = "main" })
    eq(2, count(w, "commit_prs"))
    eq({ { MERGE, { merged_pr(120, "main", 200) } } }, w.calls.commit_prs_put)
    local again = catch_up(h, { branch = "main" })
    eq(EXPECTED_GROUPS, again[1].value.groups)
    eq(3, count(w, "commit_prs"), "only the direct push is asked again")
  end)

  it("warns once about a cache it cannot read, however many commits the catch-up covers", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.fail.commit_prs_get = err({ kind = "local_failed", op = "commit_prs.get", detail = "not JSON" })
    local got = catch_up(new_history(w), { branch = "main" })
    eq(EXPECTED_GROUPS, got[1].value.groups)
    eq(1, #w.notified)
  end)

  it("answers GitHub's failure", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.fail.commit_prs = err(GITHUB_DOWN)
    eq({ err(GITHUB_DOWN) }, catch_up(new_history(w), { branch = "main" }))
  end)

  it("answers a log read failure as is", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local missing = err({ kind = "object_missing", sha = FROM })
    w.logs[FROM .. ".." .. DIRECT] = missing
    eq({ missing }, catch_up(new_history(w), { branch = "main" }))
  end)

  it("answers a -U0 diff read failure as is", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local missing = err({ kind = "object_missing", sha = MERGE })
    w.diffs[FROM .. ".." .. MERGE] = missing
    eq({ missing }, catch_up(new_history(w), { branch = "main" }))
  end)

  it("answers a raw diff read failure as is", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local missing = err({ kind = "object_missing", sha = DIRECT })
    w.changes[MERGE .. ".." .. DIRECT] = missing
    eq({ missing }, catch_up(new_history(w), { branch = "main" }))
  end)

  it("a commit with no parent to compare with answers local_failed{op = 'catch_up'} naming it", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.logs[FROM .. ".." .. DIRECT] = ok({ { sha = DIRECT, parents = {}, subject = "Unrelated root", author = "Erin", at = 300 } })
    local got = catch_up(new_history(w), { branch = "main" })
    eq(1, #got)
    eq("local_failed", got[1].error.kind)
    eq("catch_up", got[1].error.op)
    truthy(got[1].error.detail:find(DIRECT, 1, true), got[1].error.detail)
    eq(0, count(w, "diff"), "nothing to diff against")
    eq(0, count(w, "diff_files"), "nothing to diff against")
  end)

  it("answers a check-attr failure as is", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    local missing = err({ kind = "object_missing", sha = MERGE })
    w.fail.check_attr = missing
    eq({ missing }, catch_up(new_history(w), { branch = "main" }))
  end)

  it("answers a branch that does not resolve as is", function()
    local w = catch_up_world()
    local none = err({ kind = "local_failed", op = "resolve_rev", detail = "refs/heads/gone names no commit" })
    w.revs["refs/heads/gone"] = none
    eq({ none }, catch_up(new_history(w), { branch = "gone" }))
  end)

  it("NFR-022: a catch-up overtaken by a newer one of the same branch still answers, as does the newer", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.hold.log = true
    local h = new_history(w)
    local first = catch_up(h, { branch = "main" })
    local second = catch_up(h, { branch = "main" })
    w.hold.log = nil
    w.release()
    eq({ ok({ kind = "since_last_look", branch = "main", from = FROM, to = DIRECT, groups = EXPECTED_GROUPS }) }, first)
    eq(first, second)
  end)

  it("NFR-022: a catch-up overtaken while the user still chooses its start point answers that choice", function()
    local w = catch_up_world()
    w.logs[DIRECT] = ok({ { sha = MERGE, parents = { FROM, PR_COMMIT }, subject = "Merge", author = "Bob", at = 200 } })
    local h = new_history(w)
    local first = catch_up(h, { branch = "main" })
    local second = catch_up(h, { branch = "main" })
    eq(2, #w.choices)
    w.choices[2].on_choice(w.choices[2].merges[1])
    w.choices[1].on_choice(nil)
    eq(1, #second)
    eq(FROM, second[1].value.from)
    eq(1, #first)
    eq("catch_up.start", first[1].error.op)
  end)

  it("NFR-022: a catch-up answers though a blame of a buffer is left while it runs", function()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    w.blame["src/user.lua:3"] = ok(porcelain(PR_COMMIT, "Add login form"))
    w.hold.log = true
    local h = new_history(w)
    local got = catch_up(h, { branch = "main" })
    local blamed = blame(h, snapshot({ bufnr = 1 }), 3)
    h:buf_leave(1)
    w.hold.log = nil
    w.release()
    eq(1, #got)
    eq(true, got[1].ok)
    eq(1, #blamed, "the blame had answered before the buffer was left")
  end)
end)

-- Defects ------------------------------------------------------------------------------------------------

describe("history defects", function()
  local function broken()
    error("it broke")
  end

  ---A world whose catch-up of main starts at its last-look point.
  local function looked_world()
    local w = catch_up_world()
    w.refs["refs/lookout/last-look/main"] = FROM
    return w
  end

  it("AS-027: a defect in a blame surfaces on the main loop, not in the port that answered it", function()
    local w = world()
    w.blame["src/user.lua:3"] = ok(porcelain(sha(7), "Add login form"))
    w.ports.default_branch = broken
    w.hold.blame_line = true
    local got = blame(new_history(w), snapshot(), 3)
    local raised = surfaced(w.release)
    eq({ 1, 0 }, { #raised, #got })
    truthy(raised[1]:find("it broke", 1, true), raised[1])
  end)

  it("AS-027: a defect in a catch-up answers its caller local_failed{op = 'catch_up'} once and surfaces", function()
    local w = catch_up_world()
    w.logs[DIRECT] = ok({ { sha = MERGE, parents = { FROM, PR_COMMIT }, subject = "Merge", author = "Bob", at = 200 } })
    w.ports.start_picker = { choose = broken }
    local got
    local raised = surfaced(function()
      got = catch_up(new_history(w), { branch = "main" })
    end)
    eq({ 1, 1 }, { #raised, #got })
    eq({ "local_failed", "catch_up" }, { got[1].error.kind, got[1].error.op })
    truthy(raised[1]:find("it broke", 1, true), raised[1])
  end)

  it("AS-027: a defect while a catch-up reads one of its commits still answers its caller, once", function()
    local w = looked_world()
    w.prs[DIRECT] = ok({ 7 }) -- choosing among them raises; the other commit reads well
    local got
    local raised = surfaced(function()
      got = catch_up(new_history(w), { branch = "main" })
    end)
    eq({ 1, 1 }, { #raised, #got })
    eq({ "local_failed", "catch_up" }, { got[1].error.kind, got[1].error.op })
  end)

  it("NFR-022: a catch-up and its reads of each commit are effect flows: none can end stale, so none takes a cleanup", function()
    local w = looked_world()
    local async = require("lookout.async")
    local taken = {}
    local function probed(holder, method)
      local port = holder[method]
      holder[method] = function(...)
        taken[method] = pcall(async.on_stale, function() end)
        return port(...)
      end
    end
    probed(w.ports.git, "resolve_rev") -- awaited by the catch-up itself
    probed(w.ports.gh, "commit_prs") -- awaited by the read of one commit
    local got = catch_up(new_history(w), { branch = "main" })
    eq({ 1, true }, { #got, got[1].ok })
    eq({ resolve_rev = false, commit_prs = false }, taken)
  end)

  it("a caller raising as it is answered: the raise surfaces, and it is not answered again", function()
    local w = looked_world()
    w.blame["src/user.lua:3"] = ok(porcelain(sha(7), "Add login form"))
    local h, answered = new_history(w), 0
    local function broken_caller()
      answered = answered + 1
      broken()
    end
    local raised = surfaced(function()
      h:blame(snapshot(), 3, broken_caller)
      h.catch_up({ branch = "main" }, broken_caller)
    end)
    eq({ 2, 2 }, { #raised, answered })
  end)
end)

-- The last-look point and done (FR-062, AD-14) -----------------------------------------------------------

describe("last_look and done", function()
  it("last_look answers never without the ref, and the ref's commit with it", function()
    local w = world()
    local h = new_history(w)
    local got, cb = collector()
    h:last_look("main", cb)
    w.refs["refs/lookout/last-look/main"] = sha(5)
    h:last_look("main", cb)
    eq({ ok({ kind = "never", branch = "main" }), ok({ kind = "at", branch = "main", sha = sha(5) }) }, got)
  end)

  it("AS-062: done moves refs/lookout/last-look/<branch> to the reviewed head by CAS from the value it read", function()
    local w = world()
    w.refs["refs/lookout/last-look/main"] = sha(5)
    local got, cb = collector()
    new_history(w):done({ branch = "main", to = sha(9) }, cb)
    eq({ ok({ moved = true }) }, got)
    eq({ { "refs/lookout/last-look/main", sha(9), sha(5) } }, w.calls.update_ref)
    eq(sha(9), w.refs["refs/lookout/last-look/main"])
  end)

  it("the first done creates the ref: a CAS from absent", function()
    local w = world()
    local got, cb = collector()
    new_history(w):done({ branch = "release/1.x", to = sha(9) }, cb)
    eq({ ok({ moved = true }) }, got)
    eq(1, count(w, "update_ref"))
    eq({ "refs/lookout/last-look/release/1.x", sha(9), nil }, w.calls.update_ref[1])
  end)

  it("answers not moved when another session moved the ref between the read and the update", function()
    local w = world()
    w.refs["refs/lookout/last-look/main"] = sha(5)
    local read = w.git.read_ref
    w.git.read_ref = function(ref, cb)
      read(ref, function(r)
        w.refs[ref] = sha(6) -- the other session's done lands here
        cb(r)
      end)
    end
    local got, cb = collector()
    new_history(w):done({ branch = "main", to = sha(9) }, cb)
    eq({ ok({ moved = false, now = sha(6) }) }, got)
    eq(sha(6), w.refs["refs/lookout/last-look/main"])
  end)

  it("answers a failed read of the ref as is and updates nothing", function()
    local w = world()
    local failed = err({ kind = "local_failed", op = "read_ref", detail = "boom" })
    w.git.read_ref = function(_, cb)
      cb(failed)
    end
    local got, cb = collector()
    new_history(w):done({ branch = "main", to = sha(9) }, cb)
    eq({ failed }, got)
    eq(0, count(w, "update_ref"))
  end)

  it("answers an update-ref failure other than not moved as is, the ref unchanged", function()
    local w = world()
    w.refs["refs/lookout/last-look/main"] = sha(5)
    local failed = err({ kind = "local_failed", op = "update_ref", detail = "cannot lock ref" })
    w.fail.update_ref = failed
    local got, cb = collector()
    new_history(w):done({ branch = "main", to = sha(9) }, cb)
    eq({ failed }, got)
    eq({ { "refs/lookout/last-look/main", sha(9), sha(5) } }, w.calls.update_ref)
    eq(sha(5), w.refs["refs/lookout/last-look/main"])
  end)
end)

-- Temp repository: the real git adapter and ObjectStore ---------------------------------------------------

describe("history in a temp repository", function()
  local support = require("support.world")
  local repo = require("support.repo")
  local WAIT = support.WAIT_MS * 4

  local FACTS = require("orchestrator.support.object_store").facts("/unused")

  ---main: initial, then #120 (src/user.lua on branch login, merged with a merge commit), then a direct push.
  local function build()
    local r = repo.new()
    r:checkout("login", { create = true })
    r:commit({ ["src/user.lua"] = "local user = {}\nreturn user\n" }, "Add login form")
    r:checkout("main")
    r:git({ "merge", "--no-ff", "-q", "-m", "Merge pull request #120 from lookout/login", "login" })
    local merge = r:rev("HEAD")
    local direct = r:commit({ ["src/old.lua"] = "-- trimmed\n" }, "Trim the old module")
    r:snapshot()
    return r, { merge = merge, direct = direct, initial = r:rev(merge .. "^1") }
  end

  local function real_history(r, w)
    local git = require("lookout.shell.git").new(r.dir, { fetch_ms = 10000, git_ms = 10000 }, function() end)
    local objects = require("lookout.orchestrator.object_store").new(FACTS, {
      git = git,
      shared = require("lookout.shell.ports").repo_share(),
      background = function() end,
      log = function() end,
    })
    w.ports.git = git
    return require(MODULE).new(objects, w.ports)
  end

  local function wait_answer(got, what)
    await(function()
      return #got > 0
    end, WAIT, what)
    return got[1]
  end

  it("a first catch-up offers main's merges and starts at the chosen one's first parent with git's blobs; done moves the ref by CAS; the next starts there", function()
    local r, c = build()
    local w = world()
    w.prs[c.merge] = ok({ merged_pr(120) })
    local h = real_history(r, w)

    local first = catch_up(h, { branch = "main" })
    await(function()
      return #w.choices == 1
    end, WAIT, "the start choice")
    eq({ c.merge }, vim.tbl_map(function(m)
      return m.merge
    end, w.choices[1].merges))
    eq(c.initial, w.choices[1].merges[1].from)
    w.choices[1].on_choice(w.choices[1].merges[1])
    local target = wait_answer(first, "the first catch-up")
    eq(true, target.ok, vim.inspect(target))
    eq({ c.initial, c.direct }, { target.value.from, target.value.to })
    eq({ "pr", "direct" }, vim.tbl_map(function(g)
      return g.kind
    end, target.value.groups))
    local user = target.value.groups[1].files[1]
    eq("src/user.lua", user.path)
    eq("A", user.status)
    eq(2, user.additions)
    eq(vim.trim(r:query({ "rev-parse", c.merge .. ":src/user.lua" })), user.blob, "the blob git stores")
    eq("src/old.lua", target.value.groups[2].files[1].path)

    local moved = {}
    h:done({ branch = "main", to = c.direct }, function(res)
      moved[#moved + 1] = res
    end)
    eq(ok({ moved = true }), wait_answer(moved, "done"))
    eq(c.direct, vim.trim(r:query({ "rev-parse", "refs/lookout/last-look/main" })))

    local later = r:commit({ ["src/later.lua"] = "x\n" }, "Later push")
    local second = wait_answer(catch_up(h, { branch = "main" }), "the second catch-up")
    eq(1, #w.choices, "no second start choice")
    eq({ c.direct, later }, { second.value.from, second.value.to })
    eq({ "Later push" }, vim.tbl_map(function(g)
      return g.subject
    end, second.value.groups))
  end)

  ---A catch-up from main's direct push over one more commit of `files`: each file's entry, by path.
  local function entries_after(files)
    local r, c = build()
    local pushed = r:commit(files, "Push files git stores byte for byte")
    local h = real_history(r, world())
    local target = wait_answer(catch_up(h, { branch = "main", from = c.direct }), "the catch-up")
    eq(true, target.ok, vim.inspect(target))
    eq(1, #target.value.groups)
    local by_path = {}
    for _, f in ipairs(target.value.groups[1].files) do
      by_path[f.path] = f
    end
    return by_path, function(p)
      return vim.trim(r:query({ "rev-parse", pushed .. ":" .. p }))
    end
  end

  for _, case in ipairs({
    { what = "a text file with no final newline", path = "src/no_eol.lua", content = "local x = 1\nreturn x" },
    { what = "a text file with CRLF line endings", path = "src/crlf.txt", content = "one\r\ntwo\r\n" },
    { what = "a binary file", path = "assets/logo.bin", content = "\137PNG\r\n\26\n\0\0\0\rIHDR\0\255" },
  }) do
    it(("a catch-up's FileEntry.blob is the blob git stores for %s"):format(case.what), function()
      local entries, stored = entries_after({ [case.path] = case.content })
      truthy(entries[case.path], vim.inspect(entries))
      eq(stored(case.path), entries[case.path].blob, "the blob git stores, so the viewed status is right")
    end)
  end

  it("blames HEAD with the buffer's lines: a committed line answers its direct-push commit, an unsaved edit answers uncommitted", function()
    local r, c = build()
    local w = world()
    local h = real_history(r, w)
    local committed = wait_answer(blame(h, snapshot({ path = "src/old.lua", lines = { "-- trimmed" } }), 1), "the committed line")
    eq(ok({ kind = "commit", commit = c.direct, summary = "Trim the old module", git_author = "Lookout Test" }), committed)
    local edited = wait_answer(blame(h, snapshot({ path = "src/old.lua", lines = { "-- edited, not saved" } }), 1), "the edited line")
    eq(ok({ kind = "uncommitted" }), edited)
  end)
end)
