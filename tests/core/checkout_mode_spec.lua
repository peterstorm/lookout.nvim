-- core/checkout_mode: which checkout an open PR is reviewed in (FR-039, FR-040). Pure: git's worktree list, the
-- repository's facts and the commits apart in; the checkout and its mode out.

local checkout_mode = require("lookout.core.checkout_mode")
local results = require("support.results")
local ok, sha = results.ok, results.sha

local PR = { number = 7, head_ref = "topic", head_oid = sha(7), base_oid = sha(1), cross_repository = false }
local FORK = vim.tbl_extend("force", PR, { cross_repository = true })
local EVEN = { local_only = 0, pr_only = 0 }

describe("checkout_mode", function()
  it("private_root is the private checkout of an open PR reviewed there, and of nothing else", function()
    local function root_of(kind, mode)
      return checkout_mode.private_root({ kind = kind, pr = PR, mode = mode })
    end
    eq("/p/7", root_of("open_pr", { kind = "checked_out", owner = "private", root = "/p/7" }))
    eq(nil, root_of("open_pr", { kind = "checked_out", owner = "user", root = "/repo" }))
    eq(nil, root_of("open_pr", { kind = "snapshot" }))
    eq(nil, root_of("merged_pr", nil))
  end)

  it("private takes the checkout git lists at the root, and refuses one it does not list or lists with no commit", function()
    local listed = { { dir = "/repo", head = sha(1) }, { dir = "/p/7", head = sha(9) }, { dir = "/p/8" } }
    eq(ok({ owner = "private", root = "/p/7", at = sha(9) }), checkout_mode.private(listed, "/p/7"))
    for _, root in ipairs({ "/p/8", "/p/9" }) do
      local e = results.error_of(checkout_mode.private(listed, root), root, "worktree_failed")
      truthy(e.detail:find(root, 1, true), e.detail)
    end
  end)

  it("users is the working tree on the PR's branch; on another branch, or none, there is no such checkout", function()
    local function users(head)
      return checkout_mode.users({ toplevel = "/repo", head = head }, PR)
    end
    eq({ owner = "user", root = "/repo", at = sha(9) }, users({ kind = "branch", name = "topic", oid = sha(9) }))
    eq(nil, users({ kind = "branch", name = "main", oid = PR.head_oid }))
    eq(nil, users({ kind = "detached", oid = PR.head_oid }))
  end)

  it("mode carries how far apart they are; a fork's PR is in the user's branch only when that has all of it", function()
    local users = { owner = "user", root = "/repo", at = sha(9) }
    local private = { owner = "private", root = "/p/7", at = sha(9) }
    local function in_checkout(owner, root, apart)
      return vim.tbl_extend("error", { kind = "checked_out", owner = owner, root = root }, apart)
    end
    local ahead, behind = { local_only = 2, pr_only = 0 }, { local_only = 0, pr_only = 1 }
    eq(in_checkout("user", "/repo", behind), checkout_mode.mode(PR, users, behind))
    eq(in_checkout("user", "/repo", ahead), checkout_mode.mode(FORK, users, ahead))
    eq({ kind = "snapshot" }, checkout_mode.mode(FORK, users, behind), "a branch that only has the same name")
    eq(in_checkout("private", "/p/7", behind), checkout_mode.mode(FORK, private, behind), "made for this PR")
    eq(in_checkout("private", "/p/7", EVEN), checkout_mode.mode(PR, private, EVEN))
  end)
end)
