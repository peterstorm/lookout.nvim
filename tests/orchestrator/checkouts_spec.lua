-- Checkouts (AD-14, FR-106): private detached worktrees at <common>/lookout/worktrees/<repo-key>-<n>.
--   create(pr, head)      answers { root }: the PR's checkout, added detached at `head` when it has none;
--                         an existing one is answered as it stands (its edits and commits kept), and one
--                         whose directory is gone is removed and added again, at the user's own commits
--                         when it stood on some that no ref holds: a ref of its own holds them meanwhile,
--                         so an attempt that fails loses none and the next one stands there
--   cleanup_closed()      on refreshed: clean checkouts of PRs the last good index does not hold open are removed, unless their
--                         HEAD holds commits no ref does; those and dirty ones are kept
--                         (kept lists them, and why), those of pinned PRs (an open review tab) skipped, those
--                         whose directory is gone removed without asking whether they are clean
--   release(n)            Review:close: removed if the last index shows n closed, nothing in it would be
--                         lost and no tab pins it
-- First over in-memory ports, then over the real adapter in a temp repository (git's own worktrees, and
-- the user's checkout unchanged: support.repo's after-each snapshot check).

local repo = require("support.repo")
require("support.world") -- the real git behind the shim, a hermetic HOME; fresh lookout modules per case

local MODULE = "lookout.orchestrator.checkouts"
local GITHUB = { host = "github.com", owner = "lookout", name = "demo" }

local patch = require("support.patch")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local HEAD, OLDER = sha(0xaaa), sha(0xbbb)

local answers = require("orchestrator.support.answers")
local answer, call = answers.answer, answers.call

---A fresh LC-2 state whose index lists `open` (PR numbers).
local function fresh(open)
  local prs = vim.tbl_map(function(n)
    return { number = n, head_oid = HEAD }
  end, open)
  return { kind = "fresh", index = { prs = prs, total_open = #prs, shown = #prs }, at = 1, tried_at = 1 }
end

-- In-memory ports ------------------------------------------------------------------------------------

local COMMON = "/home/u/demo/.git"
local KEY = require("lookout.core.repo").repo_key(GITHUB)
local ROOT = COMMON .. "/lookout/worktrees/"
local FOREIGN = ROOT .. "github.com_other_repo-12345678-1" -- another repository's private checkout

---The private checkout directory of PR `n`.
local function dir_of(n)
  return ("%s%s-%d"):format(ROOT, KEY, n)
end

---What `kept` lists for a checkout with uncommitted changes.
local function uncommitted(dir)
  return { kind = "uncommitted", dir = dir }
end

---A LocalGitPort over a table of worktrees (dir -> { head, clean, gone }) and one of refs, answering on the next loop turn
---and recording every call. As git does, it lists a `gone` one (its directory deleted) prunable, cannot tell
---whether it is clean, removes it all the same and adds none where one is listed. `loose[oid]`: a commit no ref holds. `fail[op]` makes that op
---answer an error (a table without `kind`: per directory). With `held` a list, answers wait there instead,
---in order, for the test to give them.
local function fake_git()
  local g = { trees = {}, refs = {}, loose = {}, calls = {}, fail = {} }

  local function failure(op, dir)
    local f = g.fail[op]
    if type(f) == "table" and f.kind == nil then
      return f[dir]
    end
    return f
  end

  local function later(cb, r)
    if g.held then
      g.held[#g.held + 1] = function()
        cb(r)
      end
      return
    end
    vim.schedule(function()
      cb(r)
    end)
  end

  function g.worktree_list(cb)
    g.calls[#g.calls + 1] = { "worktree_list" }
    if g.fail.worktree_list then
      return later(cb, err(g.fail.worktree_list))
    end
    local entries = { { dir = "/home/u/demo", head = OLDER, prunable = false } } -- the user's own checkout
    for dir, t in pairs(g.trees) do
      entries[#entries + 1] = { dir = dir, head = t.head, prunable = t.gone == true }
    end
    table.sort(entries, function(a, b)
      return a.dir < b.dir
    end)
    later(cb, ok(entries))
  end

  function g.worktree_add(dir, oid, cb)
    g.calls[#g.calls + 1] = { "worktree_add", dir, oid }
    local f = failure("worktree_add", dir)
    if f then
      return later(cb, err(f))
    elseif g.trees[dir] then
      return later(cb, err({ kind = "worktree_failed", detail = dir .. " is already registered" }))
    end
    g.trees[dir] = { head = oid, clean = true }
    later(cb, ok(nil))
  end

  function g.worktree_remove(dir, cb)
    g.calls[#g.calls + 1] = { "worktree_remove", dir }
    local f = failure("worktree_remove", dir)
    if f then
      return later(cb, err(f))
    elseif not (g.trees[dir] and (g.trees[dir].clean or g.trees[dir].ignored or g.trees[dir].gone)) then
      return later(cb, err({ kind = "worktree_failed", detail = dir .. " is dirty or not listed" }))
    end
    g.trees[dir] = nil
    later(cb, ok(nil))
  end

  function g.worktree_state(dir, cb)
    g.calls[#g.calls + 1] = { "worktree_state", dir }
    local f = failure("worktree_state", dir)
    if f then
      return later(cb, err(f))
    elseif g.trees[dir].gone then
      return later(cb, err({ kind = "local_failed", op = "worktree_state", detail = "cannot change to " .. dir }))
    end
    local tree = g.trees[dir]
    later(cb, ok(tree.ignored and "ignored" or tree.clean and "clean" or "changed"))
  end

  function g.on_a_ref(oid, cb)
    g.calls[#g.calls + 1] = { "on_a_ref", oid }
    if g.fail.on_a_ref then
      return later(cb, err(g.fail.on_a_ref))
    end
    later(cb, ok(not g.loose[oid]))
  end

  function g.read_ref(ref, cb)
    g.calls[#g.calls + 1] = { "read_ref", ref }
    local f = failure("read_ref", ref)
    if f then
      return later(cb, err(f))
    end
    later(cb, ok(g.refs[ref]))
  end

  function g.update_ref(ref, new, old, cb)
    g.calls[#g.calls + 1] = { "update_ref", ref, new }
    if g.fail.update_ref then
      return later(cb, err(g.fail.update_ref))
    end
    if g.lost_race then
      return later(cb, ok({ moved = false, now = g.lost_race }))
    end
    eq(g.refs[ref], old, "the ref's value as read")
    g.refs[ref] = new
    later(cb, ok({ moved = true }))
  end

  function g.delete_ref(ref, old, cb)
    g.calls[#g.calls + 1] = { "delete_ref", ref }
    if g.fail.delete_ref then
      return later(cb, err(g.fail.delete_ref))
    end
    eq(g.refs[ref], old, "the ref's value as read")
    g.refs[ref] = nil
    later(cb, ok(nil))
  end

  return g
end

---A Session over a fixed repository choice, an LC-2 state (`s.state`, replaceable) and a set of pinned
---PRs (`pins`, mutable).
local function fake_session(state, pins, common)
  local objects = {}
  function objects:pinned(n)
    return pins[n] == true
  end
  local s = { state = state }
  function s:facts()
    return { common_dir = common or COMMON, github = { reason = "origin", repo = GITHUB, fetch = { kind = "remote", remote = "origin" } } }
  end
  function s:objects()
    return objects
  end
  function s:index_state()
    return s.state
  end
  return s
end

---Checkouts over the fakes, and the background notices it made. It never notifies directly.
---What it logged is the third answer. `turns`: the lane another worktree's Checkouts share with it (default: its own). `unsaved[dir]`: a file under it has
---unsaved edits in Neovim.
local function checkouts_over(git, session, turns, unsaved)
  local notices, logged = {}, {}
  local c = require(MODULE).new(session, {
    git = git,
    turns = turns or require("lookout.async").lane(),
    notify = function(msg)
      error("checkouts notified: " .. msg)
    end,
    background = function(e)
      notices[#notices + 1] = e
    end,
    log = function(line)
      logged[#logged + 1] = line
    end,
    unsaved_under = function(dir)
      return unsaved ~= nil and unsaved[dir] == true
    end,
    config = {},
  })
  return c, notices, logged
end

---The calls of `op` the fake git saw, in order.
local function calls_of(git, op)
  return vim.tbl_filter(function(c)
    return c[1] == op
  end, git.calls)
end

describe("checkouts:create", function()
  it("adds a detached checkout of the head under <common>/lookout/worktrees/<repo-key>-<n> and answers its root", function()
    local git = fake_git()
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq({ { "worktree_add", dir_of(142), HEAD } }, calls_of(git, "worktree_add"), "worktree_add")
    eq({ head = HEAD, clean = true }, git.trees[dir_of(142)], "the checkout")
    eq({}, notices, "background notices")
  end)

  it("answers the PR's existing checkout as it stands, at any head, adding nothing and removing nothing", function()
    for _, at in ipairs({ HEAD, OLDER }) do
      local git = fake_git()
      git.trees[dir_of(142)] = { head = at, clean = false }
      local checkouts = checkouts_over(git, fake_session(fresh({ 142 }), {}))
      eq(ok({ root = dir_of(142) }), answer(function(cb)
        checkouts:create(142, HEAD, cb)
      end, "create at " .. at))
      eq({}, calls_of(git, "worktree_add"), "worktree_add")
      eq({}, calls_of(git, "worktree_remove"), "worktree_remove")
      eq({ head = at, clean = false }, git.trees[dir_of(142)], "the checkout, untouched")
    end
  end)

  it("removes the entry of a checkout whose directory is gone and adds it again at the head; a removal that fails is answered, nothing added", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = OLDER, gone = true }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
    local failure = { kind = "worktree_failed", detail = "fatal: cannot remove" }
    git.fail.worktree_remove = failure
    eq(err(failure), call(checkouts, "create", 142, HEAD))
    eq({}, calls_of(git, "worktree_add"), "worktree_add")

    git.fail.worktree_remove = nil
    eq(ok({ root = dir_of(142) }), answer(function(cb)
      checkouts:create(142, HEAD, cb)
    end, "create once it can be removed"))
    eq({ head = HEAD, clean = true }, git.trees[dir_of(142)], "a new checkout at the head")
    eq({}, notices, "background notices")
  end)

  it("keeps PRs and repositories apart: another PR's checkout and a foreign one are not this PR's", function()
    local git = fake_git()
    git.trees[dir_of(14)] = { head = OLDER, clean = true }
    git.trees[dir_of(1420)] = { head = OLDER, clean = true }
    git.trees[ROOT .. "github.com_other_repo-12345678-142"] = { head = OLDER, clean = true }
    local checkouts = checkouts_over(git, fake_session(fresh({ 142 }), {}))
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq({ { "worktree_add", dir_of(142), HEAD } }, calls_of(git, "worktree_add"), "worktree_add")
  end)

  it("answers a failed add as is, notifying nothing: worktree_failed to Review, object_missing to read_objects' refetch", function()
    for _, failure in ipairs({
      { kind = "worktree_failed", detail = "fatal: could not create leading directories" },
      { kind = "object_missing", sha = HEAD },
    }) do
      local git = fake_git()
      git.fail.worktree_add = failure
      local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
      eq(err(failure), call(checkouts, "create", 142, HEAD))
      eq({}, notices, "background notices")
      eq({}, checkouts:kept(), "kept dirty")
    end
  end)

  it("answers a failed worktree list as is, adding nothing", function()
    local git = fake_git()
    local failure = { kind = "local_failed", op = "worktree_list", detail = "git exited 128" }
    git.fail.worktree_list = failure
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
    eq(err(failure), call(checkouts, "create", 142, HEAD))
    eq({}, calls_of(git, "worktree_add"), "worktree_add")
    eq({}, notices, "background notices")
  end)

  it("raises on a value that is not a PR number (the caller's defect)", function()
    local checkouts = checkouts_over(fake_git(), fake_session(fresh({}), {}))
    for _, bad in ipairs({ 0, -1, 1.5, "142" }) do
      truthy(not pcall(checkouts.create, checkouts, bad, HEAD, function() end), "create(" .. vim.inspect(bad) .. ")")
      truthy(not pcall(checkouts.release, checkouts, bad, function() end), "release(" .. vim.inspect(bad) .. ")")
    end
  end)
end)

describe("checkouts:cleanup_closed", function()
  it("removes clean checkouts of closed PRs, keeps open PRs' and dirty ones, skips pinned PRs, leaves foreign ones", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = true } -- closed, clean: removed
    git.trees[dir_of(2)] = { head = OLDER, clean = false } -- closed, dirty: kept, listed
    git.trees[dir_of(3)] = { head = OLDER, clean = true } -- open: kept
    git.trees[dir_of(4)] = { head = OLDER, clean = false } -- open, dirty: kept, not listed
    git.trees[dir_of(5)] = { head = OLDER, clean = true } -- closed, pinned by a tab: skipped
    git.trees[FOREIGN] = { head = OLDER, clean = true }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 3, 4 }), { [5] = true }))
    eq(ok(nil), call(checkouts, "cleanup_closed"))
    eq({ { "worktree_remove", dir_of(1) } }, calls_of(git, "worktree_remove"), "worktree_remove")
    local probed = vim.tbl_map(function(c)
      return c[2]
    end, calls_of(git, "worktree_state"))
    table.sort(probed)
    eq({ dir_of(1), dir_of(2) }, probed, "worktree_state probes only unpinned checkouts of closed PRs")
    eq({ uncommitted(dir_of(2)) }, checkouts:kept(), "kept dirty")
    eq(nil, git.trees[dir_of(1)], "the clean closed checkout is gone")
    for _, n in ipairs({ 2, 3, 4, 5 }) do
      truthy(git.trees[dir_of(n)] ~= nil, "checkout " .. n .. " stays")
    end
    truthy(git.trees[FOREIGN] ~= nil, "another repository's checkout stays")
    eq({}, notices, "background notices")
  end)

  it("property: removes exactly the clean, unpinned checkouts of closed PRs and lists exactly the dirty ones", function()
    property(function(rand)
      local prs = {}
      for n = 1, rand(0, 8) do
        prs[n] = { open = rand(0, 1) == 1, pinned = rand(0, 1) == 1, clean = rand(0, 1) == 1 }
      end
      return prs
    end, function(prs)
      local git, open, pins = fake_git(), {}, {}
      for n, p in pairs(prs) do
        git.trees[dir_of(n)] = { head = OLDER, clean = p.clean }
        open[n], pins[n] = p.open or nil, p.pinned or nil
      end
      local checkouts, notices = checkouts_over(git, fake_session(fresh(vim.tbl_keys(open)), pins))
      eq(ok(nil), call(checkouts, "cleanup_closed"))
      local removals, dirty = 0, {}
      for n, p in pairs(prs) do
        local closed_unpinned = not p.open and not p.pinned
        local removed = closed_unpinned and p.clean
        removals = removals + (removed and 1 or 0)
        if closed_unpinned and not p.clean then
          dirty[#dirty + 1] = uncommitted(dir_of(n))
        end
        eq(not removed, git.trees[dir_of(n)] ~= nil, "#" .. n .. " present")
      end
      table.sort(dirty, function(a, b)
        return a.dir < b.dir
      end)
      eq(dirty, checkouts:kept(), "kept dirty")
      eq(removals, #calls_of(git, "worktree_remove"), "removals")
      eq({}, notices, "background notices")
    end)
  end)

  it("removes a closed PR's checkout whose directory is gone without asking whether it is clean, as release does", function()
    for _, run in ipairs({
      function(checkouts)
        return call(checkouts, "cleanup_closed")
      end,
      function(checkouts)
        return call(checkouts, "release", 1)
      end,
    }) do
      local git = fake_git()
      git.trees[dir_of(1)] = { head = OLDER, gone = true }
      local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
      eq(ok(nil), run(checkouts))
      eq({}, calls_of(git, "worktree_state"), "worktree_state")
      eq(nil, git.trees[dir_of(1)], "the entry is removed")
      eq({}, checkouts:kept(), "kept dirty")
      eq({}, notices, "background notices")
    end
  end)

  it("lists a dirty checkout only until a later cleanup finds it clean (then removes it) or its PR open again", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = false }
    git.trees[dir_of(2)] = { head = OLDER, clean = false }
    local session = fake_session(fresh({}), {})
    local checkouts = checkouts_over(git, session)
    local function cleanup(open)
      session.state = fresh(open)
      return call(checkouts, "cleanup_closed")
    end
    eq(ok(nil), cleanup({}))
    eq({ uncommitted(dir_of(1)), uncommitted(dir_of(2)) }, checkouts:kept(), "both kept")

    git.trees[dir_of(1)].clean = true -- the user committed or discarded the edits
    eq(ok(nil), cleanup({ 2 })) -- #2 reopened
    eq(nil, git.trees[dir_of(1)], "#1 removed once clean")
    eq({}, checkouts:kept(), "nothing kept dirty: #1 removed, #2 open")
  end)

  it("keeps and lists a checkout holding only files git ignores, by a cleanup and by a release: its removal would delete them", function()
    for op, args in pairs({ cleanup_closed = {}, release = { 142 } }) do
      local git = fake_git()
      git.trees[dir_of(142)] = { head = HEAD, ignored = true }
      local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
      eq(ok(nil), call(checkouts, op, unpack(args)), op)
      eq({ {}, { { kind = "ignored", dir = dir_of(142) } }, {} }, { calls_of(git, "worktree_remove"), checkouts:kept(), notices }, op)
      git.trees[dir_of(142)] = { head = HEAD, clean = true } -- the user moved them away
      eq(ok(nil), call(checkouts, op, unpack(args)), op)
      eq({ nil, {} }, { git.trees[dir_of(142)], checkouts:kept() }, op)
    end
  end)

  it("keeps listing a dirty checkout while a tab pins its PR", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = false }
    local pins = {}
    local checkouts = checkouts_over(git, fake_session(fresh({}), pins))
    eq(ok(nil), answer(function(cb)
      checkouts:cleanup_closed(cb)
    end, "first cleanup"))
    pins[1] = true
    eq(ok(nil), answer(function(cb)
      checkouts:cleanup_closed(cb)
    end, "cleanup while pinned"))
    eq({ uncommitted(dir_of(1)) }, checkouts:kept(), "still kept dirty")
  end)

  it("removes nothing and asks git nothing while no index is good: no PR is known closed", function()
    local failed = { kind = "fetch_failed", detail = "x" }
    for _, state in ipairs({ { kind = "empty" }, { kind = "failing", tried_at = 1, error = failed }, { kind = "off", error = failed } }) do
      local git = fake_git()
      git.trees[dir_of(1)] = { head = OLDER, clean = true }
      local checkouts, notices = checkouts_over(git, fake_session(state, {}))
      eq(ok(nil), call(checkouts, "cleanup_closed"), state.kind)
      eq({ {}, {} }, { git.calls, notices }, state.kind)
    end
  end)

  it("goes by the index as its turn comes, not as it was asked: a PR reopened meanwhile keeps its checkout", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = true }
    git.held = {}
    local session = fake_session(fresh({}), {})
    local checkouts = checkouts_over(git, session)
    local answered = {}
    checkouts:create(2, HEAD, function(r)
      answered[1] = r
    end)
    checkouts:cleanup_closed(function(r)
      answered[2] = r
    end)
    session.state = fresh({ 1, 2 })
    while #git.held > 0 do
      table.remove(git.held, 1)()
    end
    eq({ ok({ root = dir_of(2) }), ok(nil) }, answered)
    truthy(git.trees[dir_of(1)] ~= nil, "#1's checkout stays")
  end)

  it("passes every failure to background, carries on with the other checkouts, and answers the first", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = true }
    git.trees[dir_of(2)] = { head = OLDER, clean = true }
    git.trees[dir_of(3)] = { head = OLDER, clean = true }
    local probe = { kind = "local_failed", op = "worktree_state", detail = "git exited 128" }
    local remove = { kind = "worktree_failed", detail = "fatal: cannot remove" }
    git.fail.worktree_state = { [dir_of(1)] = probe }
    git.fail.worktree_remove = { [dir_of(2)] = remove }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    eq(err(probe), call(checkouts, "cleanup_closed"))
    eq({ probe, remove }, notices, "background notices, in checkout order")
    eq(nil, git.trees[dir_of(3)], "#3 removed all the same")
    eq({}, checkouts:kept(), "nothing known dirty")
  end)

  it("keeps listing a kept-dirty checkout whose later probe or removal fails", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = false }
    git.trees[dir_of(2)] = { head = OLDER, clean = false }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    local function cleanup()
      return call(checkouts, "cleanup_closed")
    end
    eq(ok(nil), cleanup())
    eq({ uncommitted(dir_of(1)), uncommitted(dir_of(2)) }, checkouts:kept(), "both kept")

    local probe = { kind = "local_failed", op = "worktree_state", detail = "git exited 128" }
    local remove = { kind = "worktree_failed", detail = "fatal: cannot remove" }
    git.fail.worktree_state = { [dir_of(1)] = probe }
    git.trees[dir_of(2)].clean = true
    git.fail.worktree_remove = { [dir_of(2)] = remove }
    eq(err(probe), cleanup())
    eq({ probe, remove }, notices, "background notices, in checkout order")
    truthy(git.trees[dir_of(2)] ~= nil, "#2 stays: its removal failed")
    eq({ uncommitted(dir_of(1)), uncommitted(dir_of(2)) }, checkouts:kept(), "both still listed: neither was removed")
  end)

  it("passes a failed worktree list to background and answers it, removing nothing", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = true }
    local failure = { kind = "local_failed", op = "worktree_list", detail = "git exited 128" }
    git.fail.worktree_list = failure
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    eq(err(failure), call(checkouts, "cleanup_closed"))
    eq({ failure }, notices, "background notices")
    eq({}, calls_of(git, "worktree_remove"), "worktree_remove")
  end)
end)

describe("checkouts:release", function()
  it("removes the checkout when the last index shows the PR closed, it is clean and no tab pins it", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = true }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 7 }), {}))
    eq(ok(nil), call(checkouts, "release", 142))
    eq({ { "worktree_remove", dir_of(142) } }, calls_of(git, "worktree_remove"), "worktree_remove")
    eq({}, notices, "background notices")
  end)

  it("keeps it while the PR is open, another tab pins it, or no index was read yet", function()
    local fetch_failed = { kind = "fetch_failed", detail = "x" }
    for name, case in pairs({
      open = { state = fresh({ 142 }), pins = {} },
      pinned = { state = fresh({}), pins = { [142] = true } },
      ["a stale index lists it"] = { state = vim.tbl_extend("force", fresh({ 142 }), { kind = "stale", error = fetch_failed }), pins = {} },
      ["no index yet"] = { state = { kind = "empty" }, pins = {} },
      failing = { state = { kind = "failing", tried_at = 1, error = fetch_failed }, pins = {} },
    }) do
      local git = fake_git()
      git.trees[dir_of(142)] = { head = HEAD, clean = true }
      local checkouts, notices = checkouts_over(git, fake_session(case.state, case.pins))
      eq(ok(nil), answer(function(cb)
        checkouts:release(142, cb)
      end, "release, " .. name))
      eq({}, calls_of(git, "worktree_remove"), name .. ": worktree_remove")
      truthy(git.trees[dir_of(142)] ~= nil, name .. ": the checkout stays")
      eq({}, notices, name .. ": background notices")
    end
  end)

  it("keeps a dirty checkout of a closed PR and lists it", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = false }
    local checkouts = checkouts_over(git, fake_session(fresh({}), {}))
    eq(ok(nil), call(checkouts, "release", 142))
    eq({}, calls_of(git, "worktree_remove"), "worktree_remove")
    eq({ uncommitted(dir_of(142)) }, checkouts:kept(), "kept dirty")
  end)

  it("answers ok when the PR has no checkout, probing nothing", function()
    local git = fake_git()
    local checkouts = checkouts_over(git, fake_session(fresh({}), {}))
    eq(ok(nil), call(checkouts, "release", 142))
    eq({}, calls_of(git, "worktree_state"), "worktree_state")
  end)

  it("passes a failure to background and answers it", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = true }
    local failure = { kind = "worktree_failed", detail = "fatal: cannot remove" }
    git.fail.worktree_remove = failure
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    eq(err(failure), call(checkouts, "release", 142))
    eq({ failure }, notices, "background notices")
  end)

  it("delists a kept-dirty checkout once a later release finds it clean and removes it", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = false }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    local function release()
      return call(checkouts, "release", 142)
    end
    eq(ok(nil), release())
    eq({ uncommitted(dir_of(142)) }, checkouts:kept(), "kept dirty")
    git.trees[dir_of(142)].clean = true -- the user committed or discarded the edits
    eq(ok(nil), release())
    eq(nil, git.trees[dir_of(142)], "removed once clean")
    eq({}, checkouts:kept(), "no longer listed")
    eq({}, notices, "background notices")
  end)

  it("keeps listing a kept-dirty checkout when a later release's probe fails, passing the failure to background", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = false }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    eq(ok(nil), call(checkouts, "release", 142))
    local probe = { kind = "local_failed", op = "worktree_state", detail = "git exited 128" }
    git.fail.worktree_state = probe
    eq(err(probe), answer(function(cb)
      checkouts:release(142, cb)
    end, "release, probe failing"))
    eq({ probe }, notices, "background notices")
    eq({}, calls_of(git, "worktree_remove"), "worktree_remove")
    eq({ uncommitted(dir_of(142)) }, checkouts:kept(), "still listed")
  end)
end)

describe("a private checkout with unsaved edits in Neovim", function()
  it("is kept and listed when its PR closed, by a cleanup and by a release; removed once they are written off", function()
    for op, args in pairs({ cleanup_closed = {}, release = { 142 } }) do
      local git = fake_git()
      git.trees[dir_of(142)] = { head = HEAD, clean = true }
      git.trees[dir_of(151)] = { head = HEAD, clean = true }
      local unsaved = { [dir_of(142)] = true }
      local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}), nil, unsaved)
      eq(ok(nil), call(checkouts, op, unpack(args)), op)
      truthy(git.trees[dir_of(142)] ~= nil, op .. ": the file can still be written")
      eq({ { kind = "unsaved", dir = dir_of(142) } }, checkouts:kept(), op)
      unsaved[dir_of(142)] = nil
      eq(ok(nil), call(checkouts, op, unpack(args)), op)
      eq(nil, git.trees[dir_of(142)], op .. ": removed")
      eq({}, checkouts:kept(), op)
      eq({}, notices, op)
    end
  end)

  it("is asked last, right before the removal: an edit made while git was looking counts", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = true }
    local unsaved = {}
    local on_a_ref = git.on_a_ref
    function git.on_a_ref(oid, cb)
      on_a_ref(oid, function(r)
        unsaved[dir_of(142)] = true
        cb(r)
      end)
    end
    local checkouts = checkouts_over(git, fake_session(fresh({}), {}), nil, unsaved)
    eq(ok(nil), call(checkouts, "cleanup_closed"))
    eq({}, calls_of(git, "worktree_remove"))
  end)

  it("whose directory is gone is let go: there is nowhere to write them", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, gone = true }
    local checkouts = checkouts_over(git, fake_session(fresh({}), {}), nil, { [dir_of(142)] = true })
    eq(ok(nil), call(checkouts, "cleanup_closed"))
    eq({}, git.trees)
  end)
end)

describe("a private checkout whose HEAD holds commits no ref does", function()
  local MINE = sha(0xccc)
  local CHECKOUT_REF = require("support.refs").of(GITHUB).checkout(142)
  local RESCUED_REF = require("support.refs").of(GITHUB).rescued(142)

  ---#142's clean checkout standing on MINE, and Checkouts over it; `state` as fake_session takes it.
  local function world_at_mine(tree, state)
    local git = fake_git()
    git.trees[dir_of(142)] = vim.tbl_extend("force", { head = MINE, clean = true }, tree or {})
    git.loose[MINE] = true
    local session = fake_session(state or fresh({}), {})
    local checkouts, notices = checkouts_over(git, session)
    return git, checkouts, notices, session
  end

  local KEPT = { { kind = "commits", dir = dir_of(142), head = MINE } }

  it("is kept and listed when its PR closed, by a cleanup and by a release, its directory gone or not; removed once a ref holds them", function()
    for _, gone in ipairs({ false, true }) do
      for op, run in pairs({
        cleanup_closed = function(checkouts)
          return call(checkouts, "cleanup_closed")
        end,
        release = function(checkouts)
          return call(checkouts, "release", 142)
        end,
      }) do
        local what = op .. (gone and ", directory gone" or "")
        local git, checkouts, notices = world_at_mine({ gone = gone })
        eq(ok(nil), run(checkouts), what)
        eq({}, calls_of(git, "worktree_remove"), what .. ": worktree_remove")
        eq(KEPT, checkouts:kept(), what)
        git.loose[MINE] = nil -- the user made a branch there
        eq(ok(nil), run(checkouts), what)
        eq(nil, git.trees[dir_of(142)], what .. ": removed")
        eq({}, checkouts:kept(), what .. ": no longer listed")
        eq({}, notices, what)
      end
    end
  end)

  it("is kept when git cannot tell, the failure answered; a HEAD git no longer has holds none", function()
    local git, checkouts, notices = world_at_mine()
    git.fail.on_a_ref = { kind = "local_failed", op = "on_a_ref", detail = "git exited 128" }
    eq(err(git.fail.on_a_ref), call(checkouts, "cleanup_closed"))
    eq({ git.fail.on_a_ref }, notices)
    truthy(git.trees[dir_of(142)] ~= nil, "not removed on a guess")
    git.fail.on_a_ref = { kind = "object_missing", sha = MINE }
    eq(ok(nil), call(checkouts, "cleanup_closed"))
    eq(nil, git.trees[dir_of(142)], "nothing left to keep")
  end)

  it("whose directory is gone is made again at those commits, not at the PR's head", function()
    local git, checkouts = world_at_mine({ gone = true }, fresh({ 142 }))
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq({ head = MINE, clean = true }, git.trees[dir_of(142)])
    eq(nil, git.refs[CHECKOUT_REF], "it does not stand at the PR's head")
    eq(nil, git.refs[RESCUED_REF], "the new checkout holds them")
    local order = vim.tbl_map(function(c)
      return c[1]
    end, git.calls)
    eq({ "worktree_list", "on_a_ref", "read_ref", "update_ref", "worktree_remove", "worktree_add", "read_ref", "delete_ref" }, order, "held before git lets go")
  end)

  it("whose directory is gone keeps them when it cannot be made again: the answer names them, and the next create stands there", function()
    for what, failure in pairs({
      ["git refuses"] = { kind = "worktree_failed", detail = "fatal: No space left on device" },
      ["git takes too long"] = { kind = "local_failed", op = "worktree_add", detail = "timed out after 10000 ms" },
    }) do
      local git, checkouts, notices, session = world_at_mine({ gone = true }, fresh({ 142 }))
      git.fail.worktree_add = failure
      for attempt = 1, 2 do
        local e = results.error_of(call(checkouts, "create", 142, HEAD), what, "worktree_failed")
        for _, part in ipairs({ failure.detail, MINE, RESCUED_REF, ":Review worktree" }) do
          truthy(e.detail:find(part, 1, true), ("%s, attempt %d: %s in %s"):format(what, attempt, part, e.detail))
        end
        eq(nil, git.trees[dir_of(142)], what .. ": git lists no checkout any more")
        eq(MINE, git.refs[RESCUED_REF], what)
      end
      session.state = fresh({})
      eq(ok(nil), call(checkouts, "cleanup_closed"))
      eq(MINE, git.refs[RESCUED_REF], what .. ": a refresh leaves them, the PR closed too")
      git.fail.worktree_add = nil
      eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
      eq({ head = MINE, clean = true }, git.trees[dir_of(142)], what)
      eq(nil, git.refs[RESCUED_REF], what .. ": let go once the checkout stands there")
      eq({}, notices, what)
    end
  end)

  it("whose directory is gone is not removed from git's list while no ref could be put on them", function()
    local refused = { kind = "local_failed", op = "update_ref", detail = "cannot lock ref" }
    for what, spoil in pairs({
      ["the write fails"] = function(git)
        git.fail.update_ref = refused
      end,
      ["another process moved the ref"] = function(git)
        git.lost_race = OLDER
      end,
      ["the ref cannot be read"] = function(git)
        git.fail.read_ref = { kind = "local_failed", op = "read_ref", detail = "git exited 128" }
      end,
    }) do
      local git, checkouts = world_at_mine({ gone = true }, fresh({ 142 }))
      spoil(git)
      results.error_of(call(checkouts, "create", 142, HEAD), what, "local_failed")
      eq({}, calls_of(git, "worktree_remove"), what)
      eq(MINE, git.trees[dir_of(142)].head, what .. ": git still lists it")
    end
  end)

  it("the rescued ref goes once a checkout stands on its commit, one an add that failed had made too; not while it stands elsewhere", function()
    for head, left in pairs({ [MINE] = "gone", [OLDER] = MINE }) do
      local git = fake_git()
      git.trees[dir_of(142)] = { head = head, clean = true }
      git.refs[RESCUED_REF] = MINE
      local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
      eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
      eq({ left, {} }, { git.refs[RESCUED_REF] or "gone", notices }, head)
      git.refs[RESCUED_REF] = MINE
      git.fail.read_ref = { kind = "local_failed", op = "read_ref", detail = "git exited 128" }
      eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD), "the checkout is there all the same")
      eq(MINE, git.refs[RESCUED_REF])
      truthy(vim.tbl_contains(notices, git.fail.read_ref) or vim.deep_equal(notices[#notices], git.fail.read_ref), vim.inspect(notices))
    end
  end)

  it("a rescued commit another ref holds by now is not gone back to; one that cannot be let go is a background notice", function()
    local git = fake_git()
    git.refs[RESCUED_REF] = MINE -- since then the user made a branch there
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq(HEAD, git.trees[dir_of(142)].head)
    eq({}, notices)

    git.trees[dir_of(142)], git.loose[MINE], git.refs[RESCUED_REF] = nil, true, MINE
    git.fail.delete_ref = { kind = "local_failed", op = "delete_ref", detail = "cannot lock ref" }
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq(MINE, git.trees[dir_of(142)].head)
    eq({ git.fail.delete_ref }, notices)
  end)

  it("the PR's own head is remembered while the PR is open, so the checkout still goes once the PR closed and its refs are pruned", function()
    local git = fake_git()
    local session = fake_session(fresh({ 142 }), {})
    local checkouts, notices = checkouts_over(git, session)
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq(HEAD, git.refs[CHECKOUT_REF], "at create")
    git.trees[dir_of(142)].head = MINE -- the user committed, then pushed to the PR
    session.state.index.prs[1].head_oid = MINE
    eq(ok(nil), call(checkouts, "cleanup_closed"))
    eq(MINE, git.refs[CHECKOUT_REF], "moved with the PR on a refresh")
    git.trees[dir_of(142)].head = OLDER -- and work of their own is not the PR's
    eq(ok(nil), call(checkouts, "cleanup_closed"))
    eq(MINE, git.refs[CHECKOUT_REF], "left where the PR was")
    session.state = fresh({})
    eq(ok(nil), call(checkouts, "cleanup_closed"))
    eq({ nil, nil }, { git.trees[dir_of(142)], git.refs[CHECKOUT_REF] }, "the ref goes with the checkout")
    eq({}, notices)
  end)

  it("a ref that cannot be written is a background notice, and the checkout is answered all the same", function()
    local git = fake_git()
    git.fail.update_ref = { kind = "local_failed", op = "update_ref", detail = "cannot lock ref" }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq({ git.fail.update_ref }, notices)
  end)

  it("a checkout ref another process moved meanwhile is no notice: it is only a memory", function()
    local git = fake_git()
    git.lost_race = OLDER
    local checkouts, notices = checkouts_over(git, fake_session(fresh({ 142 }), {}))
    eq(ok({ root = dir_of(142) }), call(checkouts, "create", 142, HEAD))
    eq({}, notices)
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

describe("checkouts serialize their work", function()
  it("runs one operation at a time, in call order, so a create never races a cleanup's removal", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = true }
    local checkouts = checkouts_over(git, fake_session(fresh({}), {}))
    local order = {}
    checkouts:cleanup_closed(function(r)
      order[#order + 1] = { "cleanup", r }
    end)
    checkouts:create(142, HEAD, function(r)
      order[#order + 1] = { "create", r }
    end)
    await(function()
      return #order == 2
    end, nil, "both answered")
    eq({ { "cleanup", ok(nil) }, { "create", ok({ root = dir_of(142) }) } }, order, "answers")
    eq({
      "worktree_list", "worktree_state", "on_a_ref", "worktree_remove", "read_ref",
      "worktree_list", "read_ref", "worktree_add", "read_ref", "update_ref",
    }, vim.tbl_map(function(c)
      return c[1]
    end, git.calls), "git calls")
    eq({ head = HEAD, clean = true }, git.trees[dir_of(142)], "the checkout, added again after the removal")
  end)

  ---Each operation, and every git method it calls for PR 142's clean checkout ("create": its missing one).
  local OPERATIONS = {
    create = {
      ports = { "worktree_list", "read_ref", "worktree_add", "update_ref" },
      start = function(checkouts, cb)
        checkouts:create(142, HEAD, cb)
      end,
    },
    cleanup_closed = {
      ports = { "worktree_list", "worktree_state", "on_a_ref", "worktree_remove", "read_ref" },
      start = function(checkouts, cb)
        checkouts:cleanup_closed(cb)
      end,
    },
    release = {
      ports = { "worktree_list", "worktree_state", "on_a_ref", "worktree_remove", "read_ref" },
      start = function(checkouts, cb)
        checkouts:release(142, cb)
      end,
    },
  }

  ---A fake git for `op`, answering when the test says so, and Checkouts over it with no PR open.
  local function held_world(op)
    local git = fake_git()
    git.held = {}
    if op ~= "create" then
      git.trees[dir_of(142)] = { head = HEAD, clean = true }
    end
    local checkouts, _, logged = checkouts_over(git, fake_session(fresh({}), {}))
    return git, checkouts, logged
  end

  ---Gives every held answer, in order, and those the operations it resumes wait for.
  local function land(git)
    while #git.held > 0 do
      table.remove(git.held, 1)()
    end
  end

  it("a raise in any port answers local_failed{checkouts.<op>} once, is logged with its traceback, surfaces once, and the queued operation still runs", function()
    for op, operation in pairs(OPERATIONS) do
      for _, port in ipairs(operation.ports) do
        local what = op .. " / " .. port
        local git, checkouts, logged = held_world(op)
        local working = git[port]
        git[port] = function()
          git[port] = working
          error(port .. " exploded")
        end
        local got, collect = answers.collect()
        local queued, collect_queued = answers.collect()
        surfaced_once(surfaced_by(function()
          operation.start(checkouts, collect)
          checkouts:create(7, HEAD, collect_queued)
          land(git)
        end), port .. " exploded", what)
        answered_defect(got, "checkouts." .. op, port .. " exploded", what)
        surfaced_once(logged, port .. " exploded", what .. ", in the log")
        eq({ ok({ root = dir_of(7) }) }, queued, what .. ": the queued create")
      end
    end
  end)

  it("a raise in background answers local_failed once and surfaces once, and the queued operation still runs", function()
    for _, op in ipairs({ "cleanup_closed", "release" }) do
      local git = fake_git()
      git.held = {}
      git.fail.worktree_list = { kind = "local_failed", op = "worktree_list", detail = "git exited 128" }
      local checkouts = require(MODULE).new(fake_session(fresh({}), {}), {
        git = git,
        turns = require("lookout.async").lane(),
        notify = function() end,
        background = function()
          git.fail.worktree_list = nil
          error("background exploded")
        end,
        log = function() end,
        config = {},
      })
      local got, collect = answers.collect()
      local queued, collect_queued = answers.collect()
      surfaced_once(surfaced_by(function()
        OPERATIONS[op].start(checkouts, collect)
        checkouts:create(7, HEAD, collect_queued)
        land(git)
      end), "background exploded", op)
      answered_defect(got, "checkouts." .. op, "background exploded", op)
      eq({ ok({ root = dir_of(7) }) }, queued, op .. ": the queued create")
    end
  end)

  it("a raise in the caller's callback surfaces once, is answered nothing more, and the queued operation runs", function()
    for op, operation in pairs(OPERATIONS) do
      local git, checkouts = held_world(op)
      local first = {}
      local queued, collect_queued = answers.collect()
      surfaced_once(surfaced_by(function()
        operation.start(checkouts, function(r)
          first[#first + 1] = r
          error("the caller's own defect")
        end)
        checkouts:create(7, HEAD, collect_queued)
        land(git)
      end), "the caller's own defect", op)
      eq({ ok(op == "create" and { root = dir_of(142) } or nil) }, first, op .. ": answered once, never with local_failed")
      eq({ ok({ root = dir_of(7) }) }, queued, op .. ": the queued create")
      local listed = #calls_of(git, "worktree_list")
      eq(2, listed, op .. ": one list per operation")
    end
  end)
end)

describe("the Checkouts of two worktrees of one repository", function()
  it("take turns, so two cleanups at once remove a checkout once and say nothing", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = true }
    git.held = {}
    local turns = require("lookout.async").lane()
    local answered, notices = {}, {}
    for i = 1, 2 do
      local c, said = checkouts_over(git, fake_session(fresh({}), {}), turns)
      notices[i] = said
      c:cleanup_closed(function(r)
        answered[i] = r
      end)
    end
    while #git.held > 0 do
      table.remove(git.held, 1)()
    end
    eq({ ok(nil), ok(nil) }, answered)
    eq({ {}, {} }, notices)
    eq(1, #calls_of(git, "worktree_remove"))
  end)
end)

-- A temp repository: the real adapter ----------------------------------------------------------------

local TIMEOUTS = { fetch_ms = 5000, git_ms = 5000 }

---A repository with a PR head commit (off main, in the working repository only) and Checkouts over the
---real adapter.
local function temp_world()
  local r = repo.new()
  local head = r:commit_on(r:rev("main"), { ["src/auth.lua"] = "return 1\n" }, "pr head", { where = "work" })
  local git = require("lookout.shell.git").new(r.dir, TIMEOUTS, function() end)
  local common = assert(vim.uv.fs_realpath(vim.trim((r:query({ "rev-parse", "--path-format=absolute", "--git-common-dir" })))))
  local pins = {}
  local session = fake_session(fresh({ 142 }), pins, common)
  local checkouts, notices = checkouts_over(git, session)
  local root = ("%s/lookout/worktrees/%s-142"):format(common, KEY)
  return { r = r, head = head, common = common, root = root, pins = pins, session = session, checkouts = checkouts, notices = notices }
end

---The private checkout directories git lists for the world's repository.
local function private_trees(w)
  local dirs = {}
  for dir in w.r:query({ "worktree", "list", "--porcelain" }):gmatch("worktree ([^\n]+)") do
    if vim.startswith(dir, w.common .. "/lookout/worktrees/") then
      dirs[#dirs + 1] = dir
    end
  end
  return dirs
end

local function write_file(p, text)
  local fd = assert(io.open(p, "wb"))
  fd:write(text)
  fd:close()
end

describe("Checkouts over a temp repository", function()
  it("creates a detached checkout, keeps it while open, keeps and lists it dirty once closed, removes it clean", function()
    local w = temp_world()
    local function cleanup(open)
      w.session.state = fresh(open)
      return call(w.checkouts, "cleanup_closed")
    end

    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    eq({ w.root }, private_trees(w), "git lists the private checkout")
    eq(w.head, vim.trim((w.r:query({ "-C", w.root, "rev-parse", "HEAD" }))), "at the head")
    local _, code = w.r:query({ "-C", w.root, "symbolic-ref", "--quiet", "HEAD" }, { allow_failure = true })
    eq(1, code, "detached: HEAD names no branch")
    eq(ok({ root = w.root }), answer(function(cb)
      w.checkouts:create(142, w.head, cb)
    end, "create again"))
    eq({ w.root }, private_trees(w), "still one checkout")

    eq(ok(nil), cleanup({ 142 }))
    eq({ w.root }, private_trees(w), "kept while open")

    write_file(w.root .. "/src/auth.lua", "return 1\n-- my unfinished fix\n")
    eq(ok(nil), cleanup({}))
    eq({ w.root }, private_trees(w), "kept while dirty")
    eq({ uncommitted(w.root) }, w.checkouts:kept(), "listed as kept dirty")

    write_file(w.root .. "/src/auth.lua", "return 1\n")
    eq(ok(nil), cleanup({}))
    eq({}, private_trees(w), "removed once clean")
    eq(nil, vim.uv.fs_stat(w.root), "its directory is gone")
    eq({}, w.checkouts:kept(), "nothing kept dirty")
    eq({}, w.notices, "background notices")
  end)

  it("keeps commits made on the detached HEAD once the PR closed, until a branch holds them; a checkout at the PR's head goes though no other ref holds that head", function()
    local w = temp_world()
    w.r:query({ "update-ref", "-d", "refs/lookout/pr/142" }, { allow_failure = true })
    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    w.session.state = fresh({})
    eq(ok(nil), call(w.checkouts, "cleanup_closed"))
    eq({}, private_trees(w), "at the PR's head: removed")

    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    write_file(w.root .. "/src/auth.lua", "return 2\n")
    w.r:query({ "-C", w.root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "my fix" })
    local mine = vim.trim((w.r:query({ "-C", w.root, "rev-parse", "HEAD" })))
    eq(ok(nil), call(w.checkouts, "cleanup_closed"))
    eq({ w.root }, private_trees(w), "kept: only its HEAD holds the commit")
    eq({ { kind = "commits", dir = w.root, head = mine } }, w.checkouts:kept())

    w.r:query({ "tag", "saved", mine })
    eq(ok(nil), call(w.checkouts, "cleanup_closed"))
    eq({}, private_trees(w), "removed once a tag holds it")
    eq({}, w.checkouts:kept())
    w.r:query({ "tag", "-d", "saved" })
    eq({}, w.notices)
  end)

  it("a checkout whose directory the user deleted is made again by create, and cleaned up with no notice", function()
    local w = temp_world()
    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    vim.fn.delete(w.root, "rf")
    eq(ok({ root = w.root }), answer(function(cb)
      w.checkouts:create(142, w.head, cb)
    end, "create again"))
    eq(w.head, vim.trim((w.r:query({ "-C", w.root, "rev-parse", "HEAD" }))), "at the head")

    vim.fn.delete(w.root, "rf")
    w.session.state = fresh({})
    eq(ok(nil), call(w.checkouts, "cleanup_closed"))
    eq({}, private_trees(w), "git lists it no more")
    eq({}, w.notices, "background notices")
  end)

  it("keeps the user's commits when a checkout whose directory was deleted cannot be made again, and stands there at the next try", function()
    local w = temp_world()
    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    write_file(w.root .. "/.gitattributes", "*.lua filter=strict\n")
    w.r:query({ "-C", w.root, "add", ".gitattributes" })
    w.r:query({ "-C", w.root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "my fix" })
    local mine = vim.trim((w.r:query({ "-C", w.root, "rev-parse", "HEAD" })))
    vim.fn.delete(w.root, "rf")
    w.r:query({ "config", "filter.strict.required", "true" })
    w.r:query({ "config", "filter.strict.smudge", "false" }) -- git cannot write the files out: the add fails
    local e = results.error_of(call(w.checkouts, "create", 142, w.head), "create", "worktree_failed")
    truthy(e.detail:find(mine, 1, true), e.detail)
    eq({}, private_trees(w), "git lists it no more")
    local held = "refs/lookout/rescued/" .. KEY .. "/142"
    eq(mine, vim.trim((w.r:query({ "rev-parse", held }))), "a ref holds the commit")

    w.r:query({ "config", "--remove-section", "filter.strict" })
    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    eq(mine, vim.trim((w.r:query({ "-C", w.root, "rev-parse", "HEAD" }))), "at the user's commit")
    eq("", vim.trim((w.r:query({ "for-each-ref", held }))), "the checkout holds it now")
    w.session.state = fresh({})
    eq(ok(nil), call(w.checkouts, "cleanup_closed"))
    eq({ { kind = "commits", dir = w.root, head = mine } }, w.checkouts:kept())
    eq({}, w.notices)
  end)

  it("skips a pinned PR's checkout on refresh and removes it on release once the tab let go", function()
    local w = temp_world()
    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    w.pins[142] = true
    w.session.state = fresh({})
    eq(ok(nil), call(w.checkouts, "cleanup_closed"))
    eq({ w.root }, private_trees(w), "a pinned PR's checkout survives the refresh")

    w.pins[142] = nil
    eq(ok(nil), call(w.checkouts, "release", 142))
    eq({}, private_trees(w), "removed on release")
    eq({}, w.notices, "background notices")
  end)

  it("answers worktree_failed when the checkouts' directory cannot be made", function()
    local w = temp_world()
    vim.fn.mkdir(w.common .. "/lookout", "p")
    write_file(w.common .. "/lookout/worktrees", "not a directory\n")
    local got = call(w.checkouts, "create", 142, w.head)
    eq(false, got.ok, "failed")
    eq("worktree_failed", got.error.kind, "kind")
    eq({}, w.notices, "background notices")
  end)
end)
