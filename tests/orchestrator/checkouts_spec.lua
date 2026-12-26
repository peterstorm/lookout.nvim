-- Checkouts (AD-14, FR-106): private detached worktrees at <common>/lookout/worktrees/<repo-key>-<n>.
--   create(pr, head)      answers { root }: the PR's checkout, added detached at `head` when it has none;
--                         an existing one is answered as it stands (its edits and commits kept), and one
--                         whose directory is gone is removed and added again
--   cleanup_closed(open)  on refreshed: clean checkouts of PRs not in `open` are removed, dirty ones kept
--                         (kept_dirty lists them), those of pinned PRs (an open review tab) skipped, those
--                         whose directory is gone removed unasked
--   release(n)            Review:close: removed if the last index shows n closed, it is clean and no tab
--                         pins it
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

---A LocalGitPort over a table of worktrees (dir -> { head, clean, gone }), answering on the next loop turn
---and recording every call. As git does, it lists a `gone` one (its directory deleted) prunable, cannot tell
---whether it is clean, removes it all the same and adds none where one is listed. `fail[op]` makes that op
---answer an error (a table without `kind`: per directory). With `held` a list, answers wait there instead,
---in order, for the test to give them.
local function fake_git()
  local g = { trees = {}, calls = {}, fail = {} }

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
    elseif not (g.trees[dir] and (g.trees[dir].clean or g.trees[dir].gone)) then
      return later(cb, err({ kind = "worktree_failed", detail = dir .. " is dirty or not listed" }))
    end
    g.trees[dir] = nil
    later(cb, ok(nil))
  end

  function g.is_clean(dir, cb)
    g.calls[#g.calls + 1] = { "is_clean", dir }
    local f = failure("is_clean", dir)
    if f then
      return later(cb, err(f))
    elseif g.trees[dir].gone then
      return later(cb, err({ kind = "local_failed", op = "is_clean", detail = "cannot change to " .. dir }))
    end
    later(cb, ok(g.trees[dir].clean))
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
---`turns`: the lane another worktree's Checkouts share with it (default: its own).
local function checkouts_over(git, session, turns)
  local notices = {}
  local c = require(MODULE).new(session, {
    git = git,
    turns = turns or require("lookout.async").lane(),
    notify = function(msg)
      error("checkouts notified: " .. msg)
    end,
    background = function(e)
      notices[#notices + 1] = e
    end,
    config = {},
  })
  return c, notices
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
      eq({}, checkouts:kept_dirty(), "kept dirty")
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
    eq(ok(nil), call(checkouts, "cleanup_closed", { [3] = true, [4] = true }))
    eq({ { "worktree_remove", dir_of(1) } }, calls_of(git, "worktree_remove"), "worktree_remove")
    local probed = vim.tbl_map(function(c)
      return c[2]
    end, calls_of(git, "is_clean"))
    table.sort(probed)
    eq({ dir_of(1), dir_of(2) }, probed, "is_clean probes only unpinned checkouts of closed PRs")
    eq({ dir_of(2) }, checkouts:kept_dirty(), "kept dirty")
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
      eq(ok(nil), call(checkouts, "cleanup_closed", open))
      local removals, dirty = 0, {}
      for n, p in pairs(prs) do
        local closed_unpinned = not p.open and not p.pinned
        local removed = closed_unpinned and p.clean
        removals = removals + (removed and 1 or 0)
        if closed_unpinned and not p.clean then
          dirty[#dirty + 1] = dir_of(n)
        end
        eq(not removed, git.trees[dir_of(n)] ~= nil, "#" .. n .. " present")
      end
      table.sort(dirty)
      eq(dirty, checkouts:kept_dirty(), "kept dirty")
      eq(removals, #calls_of(git, "worktree_remove"), "removals")
      eq({}, notices, "background notices")
    end)
  end)

  it("removes a closed PR's checkout whose directory is gone without asking whether it is clean, as release does", function()
    for _, run in ipairs({
      function(checkouts)
        return call(checkouts, "cleanup_closed", {})
      end,
      function(checkouts)
        return call(checkouts, "release", 1)
      end,
    }) do
      local git = fake_git()
      git.trees[dir_of(1)] = { head = OLDER, gone = true }
      local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
      eq(ok(nil), run(checkouts))
      eq({}, calls_of(git, "is_clean"), "is_clean")
      eq(nil, git.trees[dir_of(1)], "the entry is removed")
      eq({}, checkouts:kept_dirty(), "kept dirty")
      eq({}, notices, "background notices")
    end
  end)

  it("lists a dirty checkout only until a later cleanup finds it clean (then removes it) or its PR open again", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = false }
    git.trees[dir_of(2)] = { head = OLDER, clean = false }
    local checkouts = checkouts_over(git, fake_session(fresh({}), {}))
    local function cleanup(open)
      return call(checkouts, "cleanup_closed", open)
    end
    eq(ok(nil), cleanup({}))
    eq({ dir_of(1), dir_of(2) }, checkouts:kept_dirty(), "both kept dirty")

    git.trees[dir_of(1)].clean = true -- the user committed or discarded the edits
    eq(ok(nil), cleanup({ [2] = true })) -- #2 reopened
    eq(nil, git.trees[dir_of(1)], "#1 removed once clean")
    eq({}, checkouts:kept_dirty(), "nothing kept dirty: #1 removed, #2 open")
  end)

  it("keeps listing a dirty checkout while a tab pins its PR", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = false }
    local pins = {}
    local checkouts = checkouts_over(git, fake_session(fresh({}), pins))
    eq(ok(nil), answer(function(cb)
      checkouts:cleanup_closed({}, cb)
    end, "first cleanup"))
    pins[1] = true
    eq(ok(nil), answer(function(cb)
      checkouts:cleanup_closed({}, cb)
    end, "cleanup while pinned"))
    eq({ dir_of(1) }, checkouts:kept_dirty(), "still kept dirty")
  end)

  it("passes every failure to background, carries on with the other checkouts, and answers the first", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = true }
    git.trees[dir_of(2)] = { head = OLDER, clean = true }
    git.trees[dir_of(3)] = { head = OLDER, clean = true }
    local probe = { kind = "local_failed", op = "is_clean", detail = "git exited 128" }
    local remove = { kind = "worktree_failed", detail = "fatal: cannot remove" }
    git.fail.is_clean = { [dir_of(1)] = probe }
    git.fail.worktree_remove = { [dir_of(2)] = remove }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    eq(err(probe), call(checkouts, "cleanup_closed", {}))
    eq({ probe, remove }, notices, "background notices, in checkout order")
    eq(nil, git.trees[dir_of(3)], "#3 removed all the same")
    eq({}, checkouts:kept_dirty(), "nothing known dirty")
  end)

  it("keeps listing a kept-dirty checkout whose later probe or removal fails", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = false }
    git.trees[dir_of(2)] = { head = OLDER, clean = false }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    local function cleanup()
      return call(checkouts, "cleanup_closed", {})
    end
    eq(ok(nil), cleanup())
    eq({ dir_of(1), dir_of(2) }, checkouts:kept_dirty(), "both kept dirty")

    local probe = { kind = "local_failed", op = "is_clean", detail = "git exited 128" }
    local remove = { kind = "worktree_failed", detail = "fatal: cannot remove" }
    git.fail.is_clean = { [dir_of(1)] = probe }
    git.trees[dir_of(2)].clean = true
    git.fail.worktree_remove = { [dir_of(2)] = remove }
    eq(err(probe), cleanup())
    eq({ probe, remove }, notices, "background notices, in checkout order")
    truthy(git.trees[dir_of(2)] ~= nil, "#2 stays: its removal failed")
    eq({ dir_of(1), dir_of(2) }, checkouts:kept_dirty(), "both still listed: neither was removed")
  end)

  it("passes a failed worktree list to background and answers it, removing nothing", function()
    local git = fake_git()
    git.trees[dir_of(1)] = { head = OLDER, clean = true }
    local failure = { kind = "local_failed", op = "worktree_list", detail = "git exited 128" }
    git.fail.worktree_list = failure
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    eq(err(failure), call(checkouts, "cleanup_closed", {}))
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
    eq({ dir_of(142) }, checkouts:kept_dirty(), "kept dirty")
  end)

  it("answers ok when the PR has no checkout, probing nothing", function()
    local git = fake_git()
    local checkouts = checkouts_over(git, fake_session(fresh({}), {}))
    eq(ok(nil), call(checkouts, "release", 142))
    eq({}, calls_of(git, "is_clean"), "is_clean")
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
    eq({ dir_of(142) }, checkouts:kept_dirty(), "kept dirty")
    git.trees[dir_of(142)].clean = true -- the user committed or discarded the edits
    eq(ok(nil), release())
    eq(nil, git.trees[dir_of(142)], "removed once clean")
    eq({}, checkouts:kept_dirty(), "no longer listed")
    eq({}, notices, "background notices")
  end)

  it("keeps listing a kept-dirty checkout when a later release's probe fails, passing the failure to background", function()
    local git = fake_git()
    git.trees[dir_of(142)] = { head = HEAD, clean = false }
    local checkouts, notices = checkouts_over(git, fake_session(fresh({}), {}))
    eq(ok(nil), call(checkouts, "release", 142))
    local probe = { kind = "local_failed", op = "is_clean", detail = "git exited 128" }
    git.fail.is_clean = probe
    eq(err(probe), answer(function(cb)
      checkouts:release(142, cb)
    end, "release, probe failing"))
    eq({ probe }, notices, "background notices")
    eq({}, calls_of(git, "worktree_remove"), "worktree_remove")
    eq({ dir_of(142) }, checkouts:kept_dirty(), "still listed")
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
    checkouts:cleanup_closed({}, function(r)
      order[#order + 1] = { "cleanup", r }
    end)
    checkouts:create(142, HEAD, function(r)
      order[#order + 1] = { "create", r }
    end)
    await(function()
      return #order == 2
    end, nil, "both answered")
    eq({ { "cleanup", ok(nil) }, { "create", ok({ root = dir_of(142) }) } }, order, "answers")
    eq({ "worktree_list", "is_clean", "worktree_remove", "worktree_list", "worktree_add" }, vim.tbl_map(function(c)
      return c[1]
    end, git.calls), "git calls")
    eq({ head = HEAD, clean = true }, git.trees[dir_of(142)], "the checkout, added again after the removal")
  end)

  ---Each operation, and every git method it calls for PR 142's clean checkout ("create": its missing one).
  local OPERATIONS = {
    create = {
      ports = { "worktree_list", "worktree_add" },
      start = function(checkouts, cb)
        checkouts:create(142, HEAD, cb)
      end,
    },
    cleanup_closed = {
      ports = { "worktree_list", "is_clean", "worktree_remove" },
      start = function(checkouts, cb)
        checkouts:cleanup_closed({}, cb)
      end,
    },
    release = {
      ports = { "worktree_list", "is_clean", "worktree_remove" },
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
    return git, (checkouts_over(git, fake_session(fresh({}), {})))
  end

  ---Gives every held answer, in order, and those the operations it resumes wait for.
  local function land(git)
    while #git.held > 0 do
      table.remove(git.held, 1)()
    end
  end

  it("a raise in any port answers local_failed{checkouts.<op>} once, surfaces once, and the queued operation still runs", function()
    for op, operation in pairs(OPERATIONS) do
      for _, port in ipairs(operation.ports) do
        local what = op .. " / " .. port
        local git, checkouts = held_world(op)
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
      c:cleanup_closed({}, function(r)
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
      return call(w.checkouts, "cleanup_closed", open)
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

    eq(ok(nil), cleanup({ [142] = true }))
    eq({ w.root }, private_trees(w), "kept while open")

    write_file(w.root .. "/src/auth.lua", "return 1\n-- my unfinished fix\n")
    eq(ok(nil), cleanup({}))
    eq({ w.root }, private_trees(w), "kept while dirty")
    eq({ w.root }, w.checkouts:kept_dirty(), "listed as kept dirty")

    write_file(w.root .. "/src/auth.lua", "return 1\n")
    eq(ok(nil), cleanup({}))
    eq({}, private_trees(w), "removed once clean")
    eq(nil, vim.uv.fs_stat(w.root), "its directory is gone")
    eq({}, w.checkouts:kept_dirty(), "nothing kept dirty")
    eq({}, w.notices, "background notices")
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
    eq(ok(nil), call(w.checkouts, "cleanup_closed", {}))
    eq({}, private_trees(w), "git lists it no more")
    eq({}, w.notices, "background notices")
  end)

  it("skips a pinned PR's checkout on refresh and removes it on release once the tab let go", function()
    local w = temp_world()
    eq(ok({ root = w.root }), call(w.checkouts, "create", 142, w.head))
    w.pins[142] = true
    w.session.state = fresh({})
    eq(ok(nil), call(w.checkouts, "cleanup_closed", {}))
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
