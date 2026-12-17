-- SC-002's after-each check (tests/support/repo.lua), driven through a child runner so each verdict is
-- a testcase outcome.
local child = require("harness.child")

local CHILD_SPEC = [[
require("support.world") -- its after-each cleanup runs the SC-002 check
local repo = require("support.repo")

local function raw_git(r, args) -- bypasses the helpers, so nothing re-snapshots
  local res = vim.system(vim.list_extend({ "git", "-C", r.dir }, args), { text = true }):wait()
  assert(res.code == 0, res.stderr)
end

it("moves a branch behind the helpers' back", function()
  local r = repo.new()
  r:commit({ ["a.txt"] = "a\n" }, "a")
  raw_git(r, { "branch", "-f", "side", "HEAD" })
end)
it("moves main", function()
  local r = repo.new()
  local first = r:rev("HEAD")
  r:commit({ ["a.txt"] = "a\n" }, "a")
  raw_git(r, { "reset", "-q", "--soft", first })
end)
it("stages a file", function()
  local r = repo.new()
  r:write({ ["new.txt"] = "x\n" })
  raw_git(r, { "add", "new.txt" })
end)
it("stashes", function()
  local r = repo.new()
  r:write({ ["README.md"] = "changed\n" })
  raw_git(r, { "stash", "-q" })
end)
it("edits the working tree", function()
  local r = repo.new()
  local fd = assert(io.open(r:path("README.md"), "ab")); fd:write("more\n"); fd:close()
end)
it("checks out another branch", function()
  local r = repo.new()
  r:branch("side")
  raw_git(r, { "checkout", "-q", "side" })
end)
it("writes only refs/lookout and a stat-refreshing status", function()
  local r = repo.new()
  raw_git(r, { "update-ref", "refs/lookout/pr/1", "HEAD" })
  raw_git(r, { "update-ref", "refs/lookout/reviewed/1", "HEAD" })
  vim.uv.fs_utime(r:path("README.md"), 1, 1)
  raw_git(r, { "status", "--porcelain" }) -- may rewrite the index file's stat data
end)
it("changes through the helpers, which re-snapshot", function()
  local r = repo.new()
  r:commit({ ["b.txt"] = "b\n" }, "b")
  r:branch("side")
  r:checkout("side")
  r:write({ ["dirty.txt"] = "d\n" })
  r:git({ "tag", "v1" })
  r:add_remote("upstream")
end)
it("accepts a deliberate change with snapshot()", function()
  local r = repo.new()
  raw_git(r, { "branch", "deliberate" })
  r:snapshot()
end)
it("checks template copies and worktrees too", function()
  local base = repo.new({ register = false })
  local copy = repo.copy(base, vim.fn.tempname() .. "/copy")
  local wt = copy:add_worktree("wt")
  raw_git(wt, { "checkout", "-q", "--detach", "HEAD~0" }) -- no-op: same commit, still detached
  raw_git(copy, { "branch", "from-copy" })
end)
it("starts each testcase with an empty registry", function()
  eq(0, #repo.registered())
end)
]]

describe("SC-002 after-each check", function()
  local junit
  local function outcome(name)
    if not junit then
      local paths = child.write_specs({ ["sc002_child_spec.lua"] = CHILD_SPEC })
      junit = assert(child.run({ paths["sc002_child_spec.lua"] }).junit)
    end
    return assert(child.case(junit, name), "no testcase " .. name)
  end

  it("fails a testcase that moves a registered repository's branch, naming the ref", function()
    local f = outcome("moves a branch behind the helpers' back").failure
    truthy(f and f:find("after-each check failed", 1, true) and f:find("SC-002", 1, true), f)
    truthy(f:find("+ refs/heads/side ", 1, true), f)
  end)

  it("fails on main moved, an index change, a stash, a working-tree edit and a checkout", function()
    for name, needle in pairs({
      ["moves main"] = "refs outside refs/lookout changed",
      ["stages a file"] = "index entries changed",
      ["stashes"] = "stash changed",
      ["edits the working tree"] = "status changed",
      ["checks out another branch"] = "# branch.head side",
    }) do
      local f = outcome(name).failure
      truthy(f and f:find(needle, 1, true), name .. ": " .. tostring(f))
    end
  end)

  it("passes writes under refs/lookout, stat refreshes, helper changes and accepted snapshots", function()
    for _, name in ipairs({
      "writes only refs/lookout and a stat-refreshing status",
      "changes through the helpers, which re-snapshot",
      "accepts a deliberate change with snapshot()",
      "starts each testcase with an empty registry",
    }) do
      eq(nil, outcome(name).failure, name)
    end
  end)

  it("checks every registered repository, template copies and worktrees included", function()
    local f = outcome("checks template copies and worktrees too").failure
    truthy(f and f:find("+ refs/heads/from-copy", 1, true), f)
  end)

  it("state_snapshot and assert_unchanged work without registration", function()
    local repo = require("support.repo")
    local r = repo.new({ register = false })
    local before = repo.state_snapshot(r)
    repo.assert_unchanged(r, before)
    r:query({ "branch", "x" })
    local ok, e = pcall(repo.assert_unchanged, r, before)
    eq(false, ok)
    truthy(tostring(e):find("+ refs/heads/x", 1, true), e)
    eq({ "refs outside refs/lookout changed:", "  + refs/heads/x " .. r:rev("x") }, repo.snapshot_diff(before, repo.state_snapshot(r)))
  end)
end)
