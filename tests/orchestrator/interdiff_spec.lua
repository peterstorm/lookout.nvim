-- orchestrator/interdiff (FR-063, AS-065, AS-066, AD-20, AD-25): only what changed between the
-- last-reviewed head and the loaded head, on the PR's files, with the baseline's rebase flag. Driven
-- through Interdiff.new over a fake ObjectStore whose reads record every need and call, and once over the
-- real git adapter and ObjectStore in a temp repository (a file renamed or added since the last look).

local MODULE = "lookout.orchestrator.interdiff"

local REVIEWED = ("a"):rep(40)
local HEAD = ("d"):rep(40)

local results = require("support.results")
local ok, err = results.ok, results.err

local function baseline(rebased)
  return { reviewed = REVIEWED, commits = 3, rebased = rebased }
end

local TOKEN_DIFF = {
  path = "src/token.lua",
  status = "M",
  binary = false,
  hunks = { { old_start = 4, old_count = 1, new_start = 4, new_count = 1, old_lines = { "a" }, new_lines = { "b" } } },
}

---A fake ObjectStore whose diff answers `answer` (TOKEN_DIFF by default).
local function fake_objects(answer)
  return require("orchestrator.support.object_store").new({ answers = { diff = answer or ok({ TOKEN_DIFF }) } })
end

local function compute(interdiff, pr, b, head, paths)
  local got
  interdiff:compute(pr, b, head, paths, function(r)
    got = r
  end)
  return got
end

describe("compute", function()
  it("diffs the last-reviewed head against the loaded head on the PR's files, through the PR's need", function()
    local objects = fake_objects()
    local interdiff = require(MODULE).new(objects)
    local paths = { "src/token.lua", "src/util.lua" }
    eq(ok({ diffs = { TOKEN_DIFF }, rebased = false }), compute(interdiff, 142, baseline(false), HEAD, paths))
    eq({ { kind = "pr_oids", pr = 142, oids = { REVIEWED } } }, objects.needs, "a refetch restores the PR and the reviewed head")
    eq({ { name = "diff", args = { REVIEWED, HEAD, paths, 0 } } }, objects.calls, "one diff, no context lines")
  end)

  it("names a rebase: the baseline's flag, whatever the diff holds", function()
    local interdiff = require(MODULE).new(fake_objects())
    eq(ok({ diffs = { TOKEN_DIFF }, rebased = true }), compute(interdiff, 142, baseline(true), HEAD, { "src/token.lua" }))
  end)

  it("with no PR files answers no diffs and reads nothing (an empty pathspec would diff the whole tree)", function()
    local objects = fake_objects()
    local interdiff = require(MODULE).new(objects)
    eq(ok({ diffs = {}, rebased = true }), compute(interdiff, 142, baseline(true), HEAD, {}))
    eq({}, objects.calls)
    eq({}, objects.needs)
  end)

  it("diffs a file added or renamed since the last look by its PR path alone, and answers git's FileDiffs as they are", function()
    -- The PR's files name a renamed file by its new path only, so the old path is outside the pathspec
    -- and git reports the renamed file as added; a rename both paths name stays a rename.
    local added = { path = "src/new.lua", status = "A", binary = false, hunks = { { old_start = 0, old_count = 0, new_start = 1, new_count = 1, old_lines = {}, new_lines = { "x" } } } }
    local renamed = { path = "src/moved.lua", old_path = "src/token.lua", status = "R", binary = false, hunks = {} }
    local objects = fake_objects(ok({ added, renamed }))
    local interdiff = require(MODULE).new(objects)
    local paths = { "src/new.lua", "src/moved.lua" }
    eq(ok({ diffs = { added, renamed }, rebased = false }), compute(interdiff, 142, baseline(false), HEAD, paths))
    eq({ { name = "diff", args = { REVIEWED, HEAD, paths, 0 } } }, objects.calls, "the PR's paths, no old path added")
  end)

  it("answers a failed read as its error", function()
    local missing = err({ kind = "object_missing", sha = REVIEWED, pr = 142 })
    local interdiff = require(MODULE).new(fake_objects(missing))
    eq(missing, compute(interdiff, 142, baseline(false), HEAD, { "src/token.lua" }))
  end)
end)

-- Temp repository: the real git adapter and ObjectStore ---------------------------------------------------

describe("interdiff in a temp repository", function()
  local world = require("support.world")
  local repo = require("support.repo")
  local WAIT = world.WAIT_MS * 4

  local function real_interdiff(r)
    local git = require("lookout.shell.git").new(r.dir, { fetch_ms = 10000, git_ms = 10000 }, function() end)
    local objects = require("lookout.orchestrator.object_store").new(require("orchestrator.support.object_store").facts("/unused"), {
      git = git,
      shared = require("lookout.shell.ports").repo_share(),
      background = function() end,
      log = function() end,
    })
    return require(MODULE).new(objects)
  end

  it("shows a file renamed or added since the last look whole, as added, by its PR path", function()
    local r = repo.new()
    local token = "local token = {}\nreturn token\n"
    local reviewed = r:commit({ ["src/token.lua"] = token, ["src/util.lua"] = "local u = 1\n" }, "reviewed")
    local head = r:commit({ ["src/token.lua"] = false, ["src/moved.lua"] = token, ["src/new.lua"] = "x\n", ["src/util.lua"] = "local u = 2\n" }, "rename, add, edit")
    r:snapshot()
    local got = {}
    real_interdiff(r):compute(142, { reviewed = reviewed, commits = 1, rebased = false }, head, { "src/moved.lua", "src/new.lua", "src/util.lua" }, function(res)
      got[#got + 1] = res
    end)
    await(function()
      return #got > 0
    end, WAIT, "interdiff")
    eq(true, got[1].ok, vim.inspect(got[1]))
    local by_path = {}
    for _, d in ipairs(got[1].value.diffs) do
      by_path[d.path] = d
    end
    eq({ "src/moved.lua", "src/new.lua", "src/util.lua" }, vim.fn.sort(vim.tbl_keys(by_path)))
    eq("A", by_path["src/moved.lua"].status, "the old path is outside the pathspec: the rename reads as an addition")
    eq({ "local token = {}", "return token" }, by_path["src/moved.lua"].hunks[1].new_lines, "the whole renamed file")
    eq("A", by_path["src/new.lua"].status)
    eq({ "x" }, by_path["src/new.lua"].hunks[1].new_lines)
    eq("M", by_path["src/util.lua"].status)
    eq({ { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "local u = 1" }, new_lines = { "local u = 2" } } }, by_path["src/util.lua"].hunks, "no context lines")
    eq(false, got[1].value.rebased)
  end)
end)
