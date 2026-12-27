-- HunkCache (AD-1, AD-22; FR-001, FR-074, NFR-002): one PR's hunks in one file, between
-- merge-base(HEAD, PR head) and the PR head, read through objects:reads(need.pr(n)) and cached by
-- (HEAD, PR head, path). Driven through HunkCache.new over a fake Session whose ObjectStore records every
-- read; reads answer at once unless held. The temp-repository runs, FR-074's refetch through the real
-- ObjectStore included, are CT-15's and CT-16's.

local MODULE = "lookout.orchestrator.hunk_cache"

local patch = require("support.patch")
local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local HEAD = sha(1)
local MERGE_BASE = sha(2)
local PATH = "src/a.lua"
local BASE_LINES = { "local a = 1", "local b = 2" }

local function hunk()
  return { old_start = 2, old_count = 1, new_start = 2, new_count = 1, old_lines = { "local b = 2" }, new_lines = { "local b = 3" } }
end

---A PrSummary of PR n at `head`, its files `files` (default: PATH modified).
local function summary(n, head, files)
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
    files = files or { { path = PATH, additions = 1, deletions = 1 } },
    files_truncated = false,
  }
end

---A fake Session: facts() names `s.head`, objects():reads(need) records the need and every read. By
---default merge_base answers MERGE_BASE, diff one modified FileDiff for its first path (renamed from its
---second when it names two), diff_files no change, show BASE_LINES; `s.answers[name]` overrides one. While
---`s.hold` is set, answers wait for `s.release()`. `s` is the fake ObjectStore itself (orchestrator.support.object_store).
local function fake_session()
  local s = require("orchestrator.support.object_store").new({
    defaults = {
      merge_base = function()
        return ok(MERGE_BASE)
      end,
      diff = function(_, _, paths)
        return ok({ { path = paths[1], old_path = paths[2], status = paths[2] and "R" or "M", binary = false, hunks = { hunk() } } })
      end,
      diff_files = function()
        return ok({})
      end,
      show = function()
        return ok(vim.deepcopy(BASE_LINES))
      end,
    },
  })
  s.head = { kind = "branch", name = "main", oid = HEAD }
  s.session = {}
  function s.session:facts()
    return { head = s.head }
  end
  function s.session:objects()
    return s
  end
  return s
end

---Calls cache:hunks and runs the loop until it answers; returns the one answer.
local function hunks_of(cache, pr, path)
  local got = {}
  cache:hunks(pr, path or PATH, function(r)
    got[#got + 1] = r
  end)
  await(function()
    return #got > 0
  end, nil, "hunk_cache:hunks")
  vim.wait(20, function()
    return #got > 1
  end, 5)
  eq(1, #got, "hunks answers once")
  return got[1]
end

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

describe("hunk_cache:hunks", function()
  it("reads merge-base(HEAD, PR head), the zero-context diff of the path and the file at the merge base through objects:reads(need.pr(n))", function()
    local s = fake_session()
    local cache = require(MODULE).new(s.session)
    local r = hunks_of(cache, summary(7, sha(70)))
    eq(ok({ merge_base = MERGE_BASE, diff = { path = PATH, status = "M", binary = false, hunks = { hunk() } }, base_lines = BASE_LINES }), r)
    eq({ { kind = "pr", pr = 7 } }, s.needs)
    eq({
      { name = "merge_base", args = { HEAD, sha(70) } },
      { name = "diff", args = { MERGE_BASE, sha(70), { PATH }, 0 } },
      { name = "show", args = { MERGE_BASE, PATH } },
    }, s.calls)
  end)

  it("answers a second call with the same HEAD, PR head and path from the cache, before it returns, reading nothing", function()
    local s = fake_session()
    local cache = require(MODULE).new(s.session)
    local first = hunks_of(cache, summary(7, sha(70)))
    local calls = #s.calls
    local got
    cache:hunks(summary(7, sha(70)), PATH, function(r)
      got = r
    end)
    eq(first, got, "answered at once")
    eq(calls, #s.calls)
  end)

  it("reads again when HEAD or the PR head moved, or for another path", function()
    local s = fake_session()
    local cache = require(MODULE).new(s.session)
    hunks_of(cache, summary(7, sha(70)))
    hunks_of(cache, summary(7, sha(71)))
    eq(2, s.count("merge_base"), "a moved PR head")
    s.head = { kind = "branch", name = "main", oid = sha(3) }
    hunks_of(cache, summary(7, sha(71)))
    eq(3, s.count("merge_base"), "a moved HEAD")
    local merge_bases = vim.tbl_filter(function(c)
      return c.name == "merge_base"
    end, s.calls)
    eq({ sha(3), sha(71) }, merge_bases[3].args, "the merge base of the current HEAD")
    hunks_of(cache, summary(7, sha(71), { { path = "src/b.lua", additions = 1, deletions = 0 } }), "src/b.lua")
    eq(4, s.count("merge_base"), "another path")
  end)

  it("reads no base lines for a file the PR adds", function()
    local s = fake_session()
    s.answers.diff = function(_, _, paths)
      return ok({ { path = paths[1], status = "A", binary = false, hunks = { hunk() } } })
    end
    local r = hunks_of(require(MODULE).new(s.session), summary(7, sha(70)))
    eq({}, r.value.base_lines)
    eq("A", r.value.diff.status)
    eq(0, s.count("show"))
  end)

  it("reads no base lines for a binary file", function()
    local s = fake_session()
    s.answers.diff = function(_, _, paths)
      return ok({ { path = paths[1], status = "M", binary = true, hunks = {} } })
    end
    local r = hunks_of(require(MODULE).new(s.session), summary(7, sha(70)))
    eq({}, r.value.base_lines)
    eq(0, s.count("show"))
  end)

  it("diffs a renamed file with its previous path and reads its base lines there", function()
    local s = fake_session()
    s.answers.diff = function()
      return ok({ { path = PATH, old_path = "src/old.lua", status = "R", binary = false, hunks = { hunk() } } })
    end
    local pr = summary(7, sha(70), { { path = PATH, previous_path = "src/old.lua", additions = 1, deletions = 1 } })
    local r = hunks_of(require(MODULE).new(s.session), pr)
    eq(true, r.ok)
    eq({ MERGE_BASE, sha(70), { PATH, "src/old.lua" }, 0 }, s.calls[2].args)
    eq({ MERGE_BASE, "src/old.lua" }, s.calls[3].args)
  end)

  describe("a path the PR renamed away (GitHub names only the new path)", function()
    local OLD, NEW = "src/old.lua", "src/new.lua"

    ---git's rename detection over the PR: OLD renamed to NEW, `extra` changes besides.
    local function renaming(extra)
      return function()
        local changes = { { path = NEW, previous_path = OLD, status = "R", blob = sha(90) } }
        return ok(vim.list_extend(changes, extra or {}))
      end
    end

    it("finds the new path by git's rename detection over the PR, diffs the old path against it and reads base lines at the old path", function()
      local s = fake_session()
      s.answers.diff_files = renaming()
      local pr = summary(7, sha(70), { { path = NEW, renamed = true, additions = 1, deletions = 1 } })
      local r = hunks_of(require(MODULE).new(s.session), pr, OLD)
      eq(ok({
        merge_base = MERGE_BASE,
        diff = { path = NEW, old_path = OLD, status = "R", binary = false, hunks = { hunk() } },
        base_lines = BASE_LINES,
      }), r)
      eq({
        { name = "merge_base", args = { HEAD, sha(70) } },
        { name = "diff_files", args = { MERGE_BASE, sha(70) } },
        { name = "diff", args = { MERGE_BASE, sha(70), { NEW, OLD }, 0 } },
        { name = "show", args = { MERGE_BASE, OLD } },
      }, s.calls)
      eq({ { kind = "pr", pr = 7 } }, s.needs, "every read through objects:reads(need.pr(n))")
    end)

    it("runs the rename detection once per PR head, for every path asked about", function()
      local s = fake_session()
      s.answers.diff_files = renaming({ { path = "src/two.lua", previous_path = "src/one.lua", status = "R", blob = sha(91) } })
      local cache = require(MODULE).new(s.session)
      local files = { { path = NEW, renamed = true, additions = 1, deletions = 1 }, { path = "src/two.lua", renamed = true, additions = 0, deletions = 0 } }
      eq(NEW, hunks_of(cache, summary(7, sha(70), files), OLD).value.diff.path)
      eq("src/two.lua", hunks_of(cache, summary(7, sha(70), files), "src/one.lua").value.diff.path)
      eq(1, s.count("diff_files"), "one PR head")
      hunks_of(cache, summary(7, sha(71), files), OLD)
      eq(2, s.count("diff_files"), "a moved PR head")
    end)

    it("diffs the path alone when git finds it was not renamed away: a copy of it, or a rename of another file", function()
      local s = fake_session()
      s.answers.diff_files = function()
        return ok({
          { path = "src/copy.lua", previous_path = PATH, status = "C", blob = sha(92) },
          { path = NEW, previous_path = OLD, status = "R", blob = sha(90) },
        })
      end
      local pr = summary(7, sha(70), { { path = NEW, renamed = true, additions = 0, deletions = 0 } })
      local r = hunks_of(require(MODULE).new(s.session), pr, PATH)
      eq(PATH, r.value.diff.path)
      eq({ MERGE_BASE, sha(70), { PATH }, 0 }, s.calls[3].args)
      eq({ MERGE_BASE, PATH }, s.calls[4].args)
    end)

    it("looks for a rename of any path the list does not name, as when the list is cut short", function()
      local s = fake_session()
      s.answers.diff_files = renaming()
      local pr = summary(7, sha(70), { { path = "src/other.lua", additions = 1, deletions = 0 } })
      pr.files_truncated = true
      eq(NEW, hunks_of(require(MODULE).new(s.session), pr, OLD).value.diff.path)
      eq(1, s.count("diff_files"))
    end)

    it("runs no rename detection for a path the list names under its head path, even beside a renamed file", function()
      local s = fake_session()
      local cache = require(MODULE).new(s.session)
      local files = { { path = PATH, additions = 1, deletions = 1 }, { path = NEW, renamed = true, additions = 0, deletions = 0 } }
      hunks_of(cache, summary(7, sha(70), files))
      hunks_of(cache, summary(7, sha(70), files), NEW)
      eq(0, s.count("diff_files"))
    end)

    it("answers a failed rename detection as is and keeps nothing: the next call runs it again", function()
      local s = fake_session()
      local failure = { kind = "object_missing", sha = sha(70), pr = 7 }
      s.answers.diff_files = function()
        return err(failure)
      end
      local cache = require(MODULE).new(s.session)
      local pr = summary(7, sha(70), { { path = NEW, renamed = true, additions = 1, deletions = 1 } })
      eq(err(failure), hunks_of(cache, pr, OLD))
      eq(0, s.count("diff"), "no diff without knowing the path")
      s.answers.diff_files = renaming()
      eq(NEW, hunks_of(cache, pr, OLD).value.diff.path)
      eq(2, s.count("diff_files"))
    end)
  end)

  it("answers an empty FileDiff for a path the diff does not name", function()
    local s = fake_session()
    s.answers.diff = function()
      return ok({})
    end
    local r = hunks_of(require(MODULE).new(s.session), summary(7, sha(70)))
    eq(ok({ merge_base = MERGE_BASE, diff = { path = PATH, status = "M", binary = false, hunks = {} }, base_lines = BASE_LINES }), r)
  end)

  it("answers a failed read as is and caches nothing: the next call reads again", function()
    for _, name in ipairs({ "merge_base", "diff", "show" }) do
      local s = fake_session()
      local failure = { kind = "local_failed", op = name, detail = "timed out after 200 ms" }
      s.answers[name] = function()
        return err(failure)
      end
      local cache = require(MODULE).new(s.session)
      eq(err(failure), hunks_of(cache, summary(7, sha(70))), name)
      s.answers[name] = nil
      eq(true, hunks_of(cache, summary(7, sha(70))).ok, name .. " read again")
      eq(2, s.count("merge_base"), name)
    end
  end)

  it("answers every caller joined on a key the shared read's failure, and caches nothing", function()
    for _, name in ipairs({ "merge_base", "diff", "show" }) do
      local s = fake_session()
      s.hold = true
      local failure = { kind = "local_failed", op = name, detail = "timed out after 200 ms" }
      s.answers[name] = err(failure)
      local cache = require(MODULE).new(s.session)
      local got = {}
      for _ = 1, 3 do
        cache:hunks(summary(7, sha(70)), PATH, function(r)
          got[#got + 1] = r
        end)
      end
      eq({}, got, name .. ": nothing answers before the read does")
      s.release()
      eq({ err(failure), err(failure), err(failure) }, got, name .. ": each joined caller")
      eq(1, s.count(name), name .. ": one shared read")
      s.hold = false
      s.answers[name] = nil
      eq(true, hunks_of(cache, summary(7, sha(70))).ok, name .. ": the next call reads again")
      eq(2, s.count("merge_base"), name)
    end
  end)

  it("joins concurrent calls for one key, and PRs sharing a merge base read its base lines once", function()
    local s = fake_session()
    s.hold = true
    local cache = require(MODULE).new(s.session)
    local got = {}
    local function call(pr)
      cache:hunks(pr, PATH, function(r)
        got[#got + 1] = r
      end)
    end
    call(summary(7, sha(70)))
    call(summary(7, sha(70)))
    call(summary(8, sha(80)))
    vim.wait(1000, function()
      s.release()
      return #got == 3
    end, 5)
    eq(3, #got)
    for _, r in ipairs(got) do
      eq(true, r.ok)
    end
    eq(2, s.count("merge_base"), "one per distinct PR head")
    eq(2, s.count("diff"))
    eq(1, s.count("show"), "the shared merge base's lines once")
  end)

  it("answers every joined waiter local_failed{hunks} when its read raises, surfaces the defect once and caches nothing", function()
    local s = fake_session()
    s.hold = true
    s.answers.diff = function()
      error("diff exploded")
    end
    local cache = require(MODULE).new(s.session)
    local first, second = {}, {}
    for _, got in ipairs({ first, second }) do
      cache:hunks(summary(7, sha(70)), PATH, function(r)
        got[#got + 1] = r
      end)
    end
    eq({ {}, {} }, { first, second }, "nothing answers before the merge base does")
    surfaced_once(surfaced_by(s.release), "diff exploded", "the joined read") -- the merge base answers; the diff raises
    answered_defect(first, "hunks", "diff exploded", "the first waiter")
    eq(first, second, "each joined waiter answered the same, once")

    s.hold = false
    s.answers.diff = nil
    eq(true, hunks_of(cache, summary(7, sha(70))).ok, "the next call reads again")
    eq(2, s.count("merge_base"))
  end)

  it("a raise in any read answers local_failed{hunks} once, surfaces once, and leaves nothing in flight: the next call reads again", function()
    for _, name in ipairs({ "merge_base", "diff_files", "diff", "show" }) do
      local s = fake_session()
      s.answers[name] = function()
        error(name .. " exploded")
      end
      local cache = require(MODULE).new(s.session)
      local pr = summary(7, sha(70), { { path = "src/other.lua", additions = 1, deletions = 0 } }) -- so diff_files runs
      local got = {}
      surfaced_once(surfaced_by(function()
        cache:hunks(pr, PATH, function(r)
          got[#got + 1] = r
        end)
      end), name .. " exploded", name)
      answered_defect(got, "hunks", name .. " exploded", name)
      s.answers[name] = nil
      eq(true, hunks_of(cache, pr).ok, name .. ": the next call")
      eq(2, s.count(name), name .. " read again")
    end
  end)

  it("a waiter that raises on its answer surfaces once, is not answered again and keeps no other from its answer", function()
    local s = fake_session()
    s.hold = true
    local cache = require(MODULE).new(s.session)
    local first, second = {}, {}
    cache:hunks(summary(7, sha(70)), PATH, function(r)
      first[#first + 1] = r
      error("caller defect")
    end)
    cache:hunks(summary(7, sha(70)), PATH, function(r)
      second[#second + 1] = r
    end)
    surfaced_once(surfaced_by(s.release), "caller defect", "the raising waiter")
    eq(1, #first, "the raising waiter's answers")
    eq(true, first[1].ok)
    eq(first, second, "the other waiter")
    s.hold = false
    eq(first[1], hunks_of(cache, summary(7, sha(70))), "the answer is kept")
    eq(1, s.count("merge_base"))
  end)

  it("with HEAD on an unborn branch answers local_failed and reads nothing", function()
    local s = fake_session()
    s.head = { kind = "unborn", name = "main" }
    local r = hunks_of(require(MODULE).new(s.session), summary(7, sha(70)))
    eq(false, r.ok)
    eq("local_failed", r.error.kind)
    eq({}, s.calls)
  end)
end)
