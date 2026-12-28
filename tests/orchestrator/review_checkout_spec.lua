-- orchestrator/review_checkout (FR-039, FR-040): the checkout an open PR is reviewed in, read from git.

local W = require("orchestrator.support.review_world")
local flows = require("orchestrator.support.flows")

local ok, err, HEAD, LOCAL, key, pr_target = W.ok, W.err, W.HEAD, W.LOCAL, W.key, W.pr_target
local ROOT = "/common/lookout/worktrees/r-142"

---The checkout reads over `w`'s git, whose PR head and LOCAL are `local_only` and `pr_only` commits apart.
local function checkout_of(w, local_only, pr_only)
  w.objects.counts[key(HEAD, LOCAL)] = local_only
  w.objects.counts[key(LOCAL, HEAD)] = pr_only
  return require("lookout.orchestrator.review_checkout").new(w.objects, w.git)
end

---The mode of PR #142's target, once read.
local function mode_of(w, checkout, target, root)
  local got = flows.answer(function()
    return checkout.of(target or pr_target(), root)
  end)
  return got.ok and got.value.mode or got
end

describe("review_checkout.of", function()
  it("is the target itself, unread, for one that is no open PR", function()
    local w = W.world()
    w.git = { facts = error, worktree_list = error }
    for _, target in ipairs({ pr_target(W.MERGED), W.branch_world().branch_target }) do
      eq(ok(target), flows.answer(function()
        return checkout_of(w).of(target, nil)
      end))
    end
  end)

  it("is the snapshot while HEAD is on another branch, and counts no commits", function()
    local w = W.world()
    eq({ kind = "snapshot" }, mode_of(w, checkout_of(w)))
    eq({}, w.objects.calls)
  end)

  it("is the user's checkout on the PR's branch, with the commits only one of the two has", function()
    local w = W.world()
    w.head = { kind = "branch", name = "feature/auth", oid = LOCAL }
    eq({ kind = "checked_out", owner = "user", root = "/repo", local_only = 2, pr_only = 3 }, mode_of(w, checkout_of(w, 2, 3)))
    w.head.oid = HEAD
    eq({ kind = "checked_out", owner = "user", root = "/repo", local_only = 0, pr_only = 0 }, mode_of(w, checkout_of(w, 2, 3)), "at the head itself nothing is counted")
  end)

  it("another repository's PR is in a branch of its name only when that holds all of it", function()
    local w = W.world()
    w.head = { kind = "branch", name = "feature/auth", oid = LOCAL }
    local fork = pr_target(nil, { cross_repository = true })
    eq("snapshot", mode_of(w, checkout_of(w, 2, 3), fork).kind, "unrelated work")
    eq("checked_out", mode_of(w, checkout_of(w, 2, 0), fork).kind, "my commits on top of the PR's head")
  end)

  it("is the private checkout at its root, whatever the user has checked out; one git does not list with a commit is worktree_failed", function()
    local w = W.world()
    w.head = { kind = "branch", name = "feature/auth", oid = LOCAL }
    w.worktrees = { { dir = "/repo", head = LOCAL }, { dir = ROOT, head = HEAD } }
    eq({ kind = "checked_out", owner = "private", root = ROOT, local_only = 0, pr_only = 0 }, mode_of(w, checkout_of(w), nil, ROOT))
    for name, listed in pairs({ ["not listed"] = { { dir = "/repo", head = HEAD } }, ["no commit"] = { { dir = ROOT } } }) do
      w.worktrees = listed
      local got = mode_of(w, checkout_of(w), nil, ROOT)
      eq("worktree_failed", got.error.kind, name)
      truthy(got.error.detail:find(ROOT, 1, true), got.error.detail)
    end
  end)

  it("answers a read that failed as its error", function()
    local e = err({ kind = "local_failed", op = "facts", detail = "not a git repository" })
    for _, case in ipairs({ { "facts" }, { "worktree_list", ROOT } }) do
      local w = W.world()
      w.git[case[1]] = function(cb)
        cb(e)
      end
      eq(e, mode_of(w, checkout_of(w), nil, case[2]))
    end
    local w = W.world()
    w.head = { kind = "branch", name = "feature/auth", oid = LOCAL }
    w.objects.answers.rev_list_count = function()
      return e
    end
    eq(e, mode_of(w, checkout_of(w)))
  end)
end)

describe("review_checkout.again", function()
  it("reads git again when the tab moved to a private checkout meanwhile", function()
    local w = W.world()
    w.worktrees = { { dir = ROOT, head = HEAD } }
    local reviewed = pr_target()
    local facts = w.git.facts
    w.git.facts = function(cb)
      reviewed = pr_target()
      reviewed.mode = { kind = "checked_out", owner = "private", root = ROOT, local_only = 0, pr_only = 0 }
      facts(cb)
    end
    local got = flows.answer(function()
      return checkout_of(w).again(pr_target(), function()
        return reviewed
      end)
    end)
    eq(reviewed.mode, got.value.mode)
  end)
end)
