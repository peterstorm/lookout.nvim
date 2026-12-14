-- orchestrator/interdiff (FR-063, AS-065, AS-066, AD-20, AD-25): only what changed between the
-- last-reviewed head and the loaded head, on the PR's files, with the baseline's rebase flag. Driven
-- through Interdiff.new over a fake ObjectStore whose reads record every need and call.

local MODULE = "lookout.orchestrator.interdiff"

local REVIEWED = ("a"):rep(40)
local HEAD = ("d"):rep(40)

local function ok(v)
  return { ok = true, value = v }
end

local function err(e)
  return { ok = false, error = e }
end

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
  local o = { needs = {}, calls = {} }
  function o:reads(need)
    o.needs[#o.needs + 1] = vim.deepcopy(need)
    return {
      diff = function(base, head, paths, context, cb)
        o.calls[#o.calls + 1] = { name = "diff", args = { base, head, vim.deepcopy(paths), context } }
        cb(answer or ok({ vim.deepcopy(TOKEN_DIFF) }))
      end,
    }
  end
  return o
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

  it("answers a failed read as its error", function()
    local missing = err({ kind = "object_missing", sha = REVIEWED, pr = 142 })
    local interdiff = require(MODULE).new(fake_objects(missing))
    eq(missing, compute(interdiff, 142, baseline(false), HEAD, { "src/token.lua" }))
  end)
end)
