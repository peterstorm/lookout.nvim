-- Reviewed (AD-20, AD-25): the last-reviewed head of an open PR, its `reviewed` ref (core/refs).
--   read(pr, head)          none | at_head | behind{baseline{reviewed, commits, rebased}}, the two object
--                           reads through objects:reads(need.pr_oids(pr, { reviewed })) (FR-074's owner)
--   record(pr, head, old)   CAS update-ref (no old: the zero OID); a lost CAS answers { moved = false,
--                           now } and is no error; any other failure goes to `background` and is answered
-- First over in-memory ports (every combination, call by call), then over the real adapter and a real
-- ObjectStore in a temp repository (the CAS and the counts as git computes them).

local repo = require("support.repo")
require("support.world") -- the real git behind the shim, a hermetic HOME; fresh lookout modules per case

local MODULE = "lookout.orchestrator.reviewed"
local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local REF = require("support.refs").of(REPO).reviewed(142)

local patch = require("support.patch")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local HEAD, OLDER, OTHER = sha(0xaaa), sha(0xbbb), sha(0xccc)

local answers = require("orchestrator.support.answers")
local answer, call = answers.answer, answers.call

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
---answer for every count (`count`) or every ancestry (`ancestor`), each on a later turn of the loop.
---Records each need and each read (orchestrator.support.object_store).
local function fake_objects(history)
  return require("orchestrator.support.object_store").new({
    answers = {
      rev_list_count = function(a, b)
        return history.count or ok(history.counts[a .. ".." .. b])
      end,
      is_ancestor = function(a, b)
        return history.ancestor or ok(history.ancestors[a .. ".." .. b] == true)
      end,
    },
    defer = function(_, deliver)
      vim.schedule(deliver)
    end,
  })
end

---A Reviewed over the fakes, and the background notices it made.
local function reviewed_over(git, objects)
  local notices = {}
  local r = require(MODULE).new(objects, {
    git = git,
    repo = REPO,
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
    eq(ok({ kind = "none" }), call(reviewed, "read", 142, HEAD))
    eq({ { "read_ref", REF } }, git.calls, "git calls")
    eq({}, objects.needs, "object reads")
  end)

  it("answers at_head when the ref is the loaded head, reading no object", function()
    local git, objects = fake_git(), fake_objects({})
    git.refs[REF] = HEAD
    local reviewed = reviewed_over(git, objects)
    eq(ok({ kind = "at_head" }), call(reviewed, "read", 142, HEAD))
    eq({}, objects.needs, "object reads")
  end)

  it("answers behind an ancestor: the commits since it, not rebased, read through the PR's need", function()
    local git = fake_git()
    git.refs[REF] = OLDER
    local objects = fake_objects({ counts = { [OLDER .. ".." .. HEAD] = 3 }, ancestors = { [OLDER .. ".." .. HEAD] = true } })
    local reviewed = reviewed_over(git, objects)
    eq(ok({ kind = "behind", baseline = { reviewed = OLDER, commits = 3, rebased = false } }), call(reviewed, "read", 142, HEAD))
    eq({ { kind = "pr_oids", pr = 142, oids = { OLDER } } }, objects.needs, "the need")
    table.sort(objects.calls, function(a, b)
      return a.name < b.name
    end)
    eq({ { name = "is_ancestor", args = { OLDER, HEAD } }, { name = "rev_list_count", args = { OLDER, HEAD } } }, objects.calls, "object reads")
  end)

  it("answers behind and rebased when the reviewed head is no ancestor of the loaded head", function()
    local git = fake_git()
    git.refs[REF] = OLDER
    local objects = fake_objects({ counts = { [OLDER .. ".." .. HEAD] = 2 }, ancestors = {} })
    local reviewed = reviewed_over(git, objects)
    eq(ok({ kind = "behind", baseline = { reviewed = OLDER, commits = 2, rebased = true } }), call(reviewed, "read", 142, HEAD))
  end)

  it("answers a failed ref read as is, notifying nothing", function()
    local git, objects = fake_git(), fake_objects({})
    local failure = { kind = "local_failed", op = "read_ref", detail = "git exited 128" }
    git.fail.read_ref = failure
    local reviewed, notices = reviewed_over(git, objects)
    eq(err(failure), call(reviewed, "read", 142, HEAD))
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
      eq(err(missing), call(reviewed, "read", 142, HEAD))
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
    eq(err(count_failure), call(reviewed, "read", 142, HEAD))
    eq(2, #objects.calls, "both object reads ran")
    eq({}, notices, "background notices")
  end)
end)

describe("reviewed:record", function()
  it("creates the ref against the zero OID when there was none", function()
    local git = fake_git()
    local reviewed, notices = reviewed_over(git, fake_objects({}))
    eq(ok({ moved = true }), call(reviewed, "record", 142, HEAD, nil))
    eq({ { "update_ref", REF, HEAD, "nil" } }, git.calls, "git calls")
    eq(HEAD, git.refs[REF], "the ref")
    eq({}, notices, "background notices")
  end)

  it("moves the ref from the old head (CAS won)", function()
    local git = fake_git()
    git.refs[REF] = OLDER
    local reviewed = reviewed_over(git, fake_objects({}))
    eq(ok({ moved = true }), call(reviewed, "record", 142, HEAD, OLDER))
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
      eq(ok({ moved = false, now = c.now }), call(reviewed, "record", 142, HEAD, OLDER), c.what)
      eq(c.now, git.refs[REF], c.what .. ": the ref")
      eq({}, notices, c.what .. ": background notices")
    end
  end)

  it("passes any other failure to background once and answers it", function()
    local git = fake_git()
    local failure = { kind = "local_failed", op = "update_ref", detail = "git exited 128: cannot lock ref" }
    git.fail.update_ref = failure
    local reviewed, notices = reviewed_over(git, fake_objects({}))
    eq(err(failure), call(reviewed, "record", 142, HEAD, OLDER))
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

describe("a defect in Reviewed", function()
  ---An ObjectStore of a PR two commits past OLDER, answering at once.
  local function objects_behind()
    return require("orchestrator.support.object_store").new({ answers = { rev_list_count = ok(2), is_ancestor = ok(true) } })
  end

  ---Each operation, on a ref at OLDER.
  local OPERATIONS = {
    read = {
      value = { kind = "behind", baseline = { reviewed = OLDER, commits = 2, rebased = false } },
      start = function(reviewed, cb)
        reviewed:read(142, HEAD, cb)
      end,
    },
    record = {
      value = { moved = true },
      start = function(reviewed, cb)
        reviewed:record(142, HEAD, OLDER, cb)
      end,
    },
  }

  ---@param op "read" | "record"
  ---@param git table
  ---@param objects table
  ---@param defect string
  local function answers_defect(op, git, objects, defect)
    git.refs[REF] = OLDER
    local reviewed = reviewed_over(git, objects)
    local got, collect = answers.collect()
    surfaced_once(surfaced_by(function()
      OPERATIONS[op].start(reviewed, collect)
    end), defect, op .. " / " .. defect)
    answered_defect(got, "reviewed." .. op, defect, op .. " / " .. defect)
  end

  it("raised by a git port or an object read answers local_failed{reviewed.<op>} once and surfaces once", function()
    for op, port in pairs({ read = "read_ref", record = "update_ref" }) do
      local git = fake_git()
      git[port] = function()
        error(port .. " exploded")
      end
      answers_defect(op, git, objects_behind(), port .. " exploded")
    end
    for _, name in ipairs({ "rev_list_count", "is_ancestor" }) do
      local objects = objects_behind()
      objects.answers[name] = function()
        error(name .. " exploded")
      end
      answers_defect("read", fake_git(), objects, name .. " exploded")
    end
  end)

  it("raised by background, given record's failure, still answers record's caller once and surfaces once", function()
    local git = fake_git()
    git.fail.update_ref = { kind = "local_failed", op = "update_ref", detail = "cannot lock ref" }
    local reviewed = require(MODULE).new(objects_behind(), {
      git = git,
      repo = REPO,
      background = function()
        error("background exploded")
      end,
    })
    local got, collect = answers.collect()
    surfaced_once(surfaced_by(function()
      reviewed:record(142, HEAD, nil, collect)
    end), "background exploded", "record")
    answered_defect(got, "reviewed.record", "background exploded", "record")
  end)

  it("raised by the caller on its answer surfaces once and answers nothing more", function()
    for op, operation in pairs(OPERATIONS) do
      local git = fake_git()
      git.refs[REF] = OLDER
      local got = {}
      local reviewed = reviewed_over(git, objects_behind())
      surfaced_once(surfaced_by(function()
        operation.start(reviewed, function(r)
          got[#got + 1] = r
          error("caller defect")
        end)
      end), "caller defect", op)
      eq({ ok(operation.value) }, got, op)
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
  local objects = require("lookout.orchestrator.object_store").new(facts, { git = git, shared = require("lookout.shell.ports").repo_share(), background = background, log = function() end })
  local reviewed = require(MODULE).new(objects, { git = git, repo = REPO, background = background })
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
