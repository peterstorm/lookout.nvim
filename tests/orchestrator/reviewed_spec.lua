-- Reviewed (AD-20, AD-25): the last-reviewed head of an open PR, refs/lookout/reviewed/<n>.
--   read(pr, head)          none | at_head | behind{baseline{reviewed, commits, rebased}}, the two object
--                           reads through objects:reads(need.pr_oids(pr, { reviewed })) (FR-074's owner)
--   record(pr, head, old)   CAS update-ref (no old: the zero OID); a lost CAS answers { moved = false,
--                           now } and is no error; any other failure goes to `background` and is answered
-- First over in-memory ports (every combination, call by call), then over the real adapter and a real
-- ObjectStore in a temp repository (the CAS and the counts as git computes them).

local repo = require("support.repo")
require("support.world") -- the real git behind the shim, a hermetic HOME; fresh lookout modules per case

local MODULE = "lookout.orchestrator.reviewed"
local REF = "refs/lookout/reviewed/142"

local function ok(v)
  return { ok = true, value = v }
end

local function err(e)
  return { ok = false, error = e }
end

---A full object id from a small number.
local function sha(n)
  return ("%040x"):format(n)
end

local HEAD, OLDER, OTHER = sha(0xaaa), sha(0xbbb), sha(0xccc)

---Calls `start(cb)` and answers its only answer, checking it came once.
local function answer(start, what)
  local answers = {}
  start(function(r)
    answers[#answers + 1] = r
  end)
  await(function()
    return #answers > 0
  end, nil, what)
  eq(1, #answers, what .. ": answers")
  return answers[1]
end

-- In-memory ports ------------------------------------------------------------------------------------

---A LocalGitPort over a table of refs, recording every call; `fail` makes a method answer an error.
local function fake_git()
  local g = { refs = {}, calls = {}, fail = {} }

  function g.read_ref(ref, cb)
    g.calls[#g.calls + 1] = { "read_ref", ref }
    if g.fail.read_ref then
      return cb(err(g.fail.read_ref))
    end
    cb(ok(g.refs[ref]))
  end

  ---Compare-and-swap as the adapter answers it: moved, or not moved with the ref's value.
  function g.update_ref(ref, new, old, cb)
    g.calls[#g.calls + 1] = { "update_ref", ref, new, old or "nil" }
    if g.fail.update_ref then
      return cb(err(g.fail.update_ref))
    end
    if g.refs[ref] ~= old then
      return cb(ok({ moved = false, now = g.refs[ref] }))
    end
    g.refs[ref] = new
    cb(ok({ moved = true }))
  end

  return g
end

---An ObjectStore whose reads answer from `history`: counts and ancestry keyed "<a>..<b>", or one
---answer for every count (`count`) or every ancestry (`ancestor`). Records each need and each read.
local function fake_objects(history)
  local o = { needs = {}, read_log = {} }
  function o:reads(need)
    o.needs[#o.needs + 1] = need
    return {
      rev_list_count = function(a, b, cb)
        o.read_log[#o.read_log + 1] = { "rev_list_count", a, b }
        vim.schedule(function()
          cb(history.count or ok(history.counts[a .. ".." .. b]))
        end)
      end,
      is_ancestor = function(a, b, cb)
        o.read_log[#o.read_log + 1] = { "is_ancestor", a, b }
        vim.schedule(function()
          cb(history.ancestor or ok(history.ancestors[a .. ".." .. b] == true))
        end)
      end,
    }
  end
  return o
end

---A Reviewed over the fakes, and the background notices it made.
local function reviewed_over(git, objects)
  local notices = {}
  local r = require(MODULE).new(objects, {
    git = git,
    background = function(e)
      notices[#notices + 1] = e
    end,
  })
  return r, notices
end

describe("reviewed:read", function()
  it("answers none when the PR has no reviewed ref, reading no object", function()
    local git, objects = fake_git(), fake_objects({})
    local reviewed = reviewed_over(git, objects)
    eq(ok({ kind = "none" }), answer(function(cb)
      reviewed:read(142, HEAD, cb)
    end, "read"))
    eq({ { "read_ref", REF } }, git.calls, "git calls")
    eq({}, objects.needs, "object reads")
  end)

  it("answers at_head when the ref is the loaded head, reading no object", function()
    local git, objects = fake_git(), fake_objects({})
    git.refs[REF] = HEAD
    local reviewed = reviewed_over(git, objects)
    eq(ok({ kind = "at_head" }), answer(function(cb)
      reviewed:read(142, HEAD, cb)
    end, "read"))
    eq({}, objects.needs, "object reads")
  end)

  it("answers behind an ancestor: the commits since it, not rebased, read through the PR's need", function()
    local git = fake_git()
    git.refs[REF] = OLDER
    local objects = fake_objects({ counts = { [OLDER .. ".." .. HEAD] = 3 }, ancestors = { [OLDER .. ".." .. HEAD] = true } })
    local reviewed = reviewed_over(git, objects)
    eq(ok({ kind = "behind", baseline = { reviewed = OLDER, commits = 3, rebased = false } }), answer(function(cb)
      reviewed:read(142, HEAD, cb)
    end, "read"))
    eq({ { kind = "pr_oids", pr = 142, oids = { OLDER } } }, objects.needs, "the need")
    table.sort(objects.read_log, function(a, b)
      return a[1] < b[1]
    end)
    eq({ { "is_ancestor", OLDER, HEAD }, { "rev_list_count", OLDER, HEAD } }, objects.read_log, "object reads")
  end)

  it("answers behind and rebased when the reviewed head is no ancestor of the loaded head", function()
    local git = fake_git()
    git.refs[REF] = OLDER
    local objects = fake_objects({ counts = { [OLDER .. ".." .. HEAD] = 2 }, ancestors = {} })
    local reviewed = reviewed_over(git, objects)
    eq(ok({ kind = "behind", baseline = { reviewed = OLDER, commits = 2, rebased = true } }), answer(function(cb)
      reviewed:read(142, HEAD, cb)
    end, "read"))
  end)

  it("answers a failed ref read as is, notifying nothing", function()
    local git, objects = fake_git(), fake_objects({})
    local failure = { kind = "local_failed", op = "read_ref", detail = "git exited 128" }
    git.fail.read_ref = failure
    local reviewed, notices = reviewed_over(git, objects)
    eq(err(failure), answer(function(cb)
      reviewed:read(142, HEAD, cb)
    end, "read"))
    eq({}, notices, "background notices")
  end)

  it("answers a failed object read as is (the ObjectStore noticed it), whichever read failed", function()
    local missing = { kind = "object_missing", sha = OLDER, pr = 142 }
    for _, history in ipairs({
      { count = err(missing), ancestors = { [OLDER .. ".." .. HEAD] = true } },
      { counts = { [OLDER .. ".." .. HEAD] = 1 }, ancestor = err(missing) },
    }) do
      local git = fake_git()
      git.refs[REF] = OLDER
      local reviewed, notices = reviewed_over(git, fake_objects(history))
      eq(err(missing), answer(function(cb)
        reviewed:read(142, HEAD, cb)
      end, "read"))
      eq({}, notices, "background notices")
    end
  end)

  it("answers the count's failure when both object reads fail", function()
    local count_failure = { kind = "object_missing", sha = OLDER, pr = 142 }
    local ancestry_failure = { kind = "local_failed", op = "merge_base", detail = "git exited 128" }
    local git = fake_git()
    git.refs[REF] = OLDER
    local objects = fake_objects({ count = err(count_failure), ancestor = err(ancestry_failure) })
    local reviewed, notices = reviewed_over(git, objects)
    eq(err(count_failure), answer(function(cb)
      reviewed:read(142, HEAD, cb)
    end, "read"))
    eq(2, #objects.read_log, "both object reads ran")
    eq({}, notices, "background notices")
  end)
end)

describe("reviewed:record", function()
  it("creates the ref against the zero OID when there was none", function()
    local git = fake_git()
    local reviewed, notices = reviewed_over(git, fake_objects({}))
    eq(ok({ moved = true }), answer(function(cb)
      reviewed:record(142, HEAD, nil, cb)
    end, "record"))
    eq({ { "update_ref", REF, HEAD, "nil" } }, git.calls, "git calls")
    eq(HEAD, git.refs[REF], "the ref")
    eq({}, notices, "background notices")
  end)

  it("moves the ref from the old head (CAS won)", function()
    local git = fake_git()
    git.refs[REF] = OLDER
    local reviewed = reviewed_over(git, fake_objects({}))
    eq(ok({ moved = true }), answer(function(cb)
      reviewed:record(142, HEAD, OLDER, cb)
    end, "record"))
    eq({ { "update_ref", REF, HEAD, OLDER } }, git.calls, "git calls")
    eq(HEAD, git.refs[REF], "the ref")
  end)

  it("answers a lost CAS as not moved, where the ref is now, with no error and no notice", function()
    local cases = {
      { what = "the ref moved to another head", now = OTHER },
      { what = "the ref was deleted", now = nil },
    }
    for _, c in ipairs(cases) do
      local git = fake_git()
      git.refs[REF] = c.now
      local reviewed, notices = reviewed_over(git, fake_objects({}))
      eq(ok({ moved = false, now = c.now }), answer(function(cb)
        reviewed:record(142, HEAD, OLDER, cb)
      end, "record"), c.what)
      eq(c.now, git.refs[REF], c.what .. ": the ref")
      eq({}, notices, c.what .. ": background notices")
    end
  end)

  it("passes any other failure to background once and answers it", function()
    local git = fake_git()
    local failure = { kind = "local_failed", op = "update_ref", detail = "git exited 128: cannot lock ref" }
    git.fail.update_ref = failure
    local reviewed, notices = reviewed_over(git, fake_objects({}))
    eq(err(failure), answer(function(cb)
      reviewed:record(142, HEAD, OLDER, cb)
    end, "record"))
    eq({ failure }, notices, "background notices")
  end)

  it("raises on a value that is not a PR number (the caller's defect)", function()
    local reviewed = reviewed_over(fake_git(), fake_objects({}))
    for _, bad in ipairs({ 0, -1, 1.5, "142" }) do
      truthy(not pcall(reviewed.record, reviewed, bad, HEAD, nil, function() end), "record(" .. vim.inspect(bad) .. ")")
      truthy(not pcall(reviewed.read, reviewed, bad, HEAD, function() end), "read(" .. vim.inspect(bad) .. ")")
    end
  end)
end)

-- A temp repository: the real adapter and ObjectStore -------------------------------------------------

local TIMEOUTS = { fetch_ms = 5000, git_ms = 5000 }

---A repository whose main has commits c1 -> c2 -> c3 after the initial one, and a side commit off the
---initial one (a rebased head); a Reviewed over the real adapter and ObjectStore.
local function temp_world()
  local r = repo.new()
  local c1 = r:commit({ ["a.lua"] = "1\n" }, "c1")
  local c2 = r:commit({ ["a.lua"] = "2\n" }, "c2")
  local c3 = r:commit({ ["a.lua"] = "3\n" }, "c3")
  local side = r:commit_on(r:rev("main~3"), { ["a.lua"] = "side\n" }, "side", { where = "work" })
  local git = require("lookout.shell.git").new(r.dir, TIMEOUTS, function() end)
  local facts = {
    github = { reason = "origin", repo = { host = "github.com", owner = "o", name = "r" }, fetch = { kind = "remote", remote = "origin" } },
  }
  local notices = {}
  local function background(e)
    notices[#notices + 1] = e
  end
  local objects = require("lookout.orchestrator.object_store").new(facts, { git = git, background = background, log = function() end })
  local reviewed = require(MODULE).new(objects, { git = git, background = background })
  return { r = r, c1 = c1, c2 = c2, c3 = c3, side = side, reviewed = reviewed, notices = notices }
end

local function ref_value(r)
  local oid = vim.trim((r:query({ "for-each-ref", "--format=%(objectname)", REF })))
  return oid ~= "" and oid or nil
end

describe("Reviewed over a temp repository", function()
  it("records with a CAS and reads none, at_head, behind an ancestor and behind a rebase", function()
    local w = temp_world()
    local function read(head)
      return answer(function(cb)
        w.reviewed:read(142, head, cb)
      end, "read " .. head)
    end
    local function record(head, old)
      return answer(function(cb)
        w.reviewed:record(142, head, old, cb)
      end, "record " .. head)
    end

    eq(ok({ kind = "none" }), read(w.c1), "no ref")
    eq(ok({ moved = true }), record(w.c1, nil), "first record")
    eq(w.c1, ref_value(w.r), "the ref after the first record")
    eq(ok({ kind = "at_head" }), read(w.c1), "same head")
    eq(ok({ kind = "behind", baseline = { reviewed = w.c1, commits = 2, rebased = false } }), read(w.c3), "ancestor")
    eq(ok({ kind = "behind", baseline = { reviewed = w.c1, commits = 1, rebased = true } }), read(w.side), "rebase")

    eq(ok({ moved = false, now = w.c1 }), record(w.c3, w.c2), "lost CAS")
    eq(w.c1, ref_value(w.r), "the ref after the lost CAS")
    eq(ok({ moved = false, now = w.c1 }), record(w.c3, nil), "lost CAS against a ref that exists")
    eq(ok({ moved = true }), record(w.c3, w.c1), "won CAS")
    eq(w.c3, ref_value(w.r), "the ref after the won CAS")
    eq({}, w.notices, "background notices")
  end)
end)
