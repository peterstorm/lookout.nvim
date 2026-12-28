-- core/review_span: a span ends at a commit or in a working tree, and names what its reads need (AD-22). Pure.

local need = require("lookout.core.object_need")
local review_span = require("lookout.core.review_span")
local sha256 = require("lookout.core.sha256")
local results = require("support.results")
local ok, sha = results.ok, results.sha

local BASE, HEAD, MERGE_BASE, OLDER = sha(1), sha(2), sha(3), sha(4)
local PR = { number = 7, base_oid = BASE, head_oid = HEAD }

---@param at lookout.Sha
local function commits_from(at, wanted, head)
  return { kind = "commits", need = wanted, base = at, head = head or HEAD }
end

describe("review_span", function()
  it("a PR's runs from the merge base, not its base, and needs the PR", function()
    eq(commits_from(MERGE_BASE, need.pr(7)), review_span.of_pr(PR, MERGE_BASE))
  end)

  it("a commit's runs from its parent, a root commit's from the empty tree of its repository's hash", function()
    eq(ok(commits_from(OLDER, need.oids({ HEAD, OLDER }).value)), review_span.of_target({ kind = "commit", sha = HEAD, parent = OLDER }))
    for head, empty in pairs({
      [HEAD] = "4b825dc642cb6eb9a060e54bf8d69288fbee4904", -- git hash-object -t tree /dev/null
      [("a"):rep(64)] = sha256.hex("tree 0\0"),
    }) do
      eq(ok(commits_from(empty, need.oids({ head }).value, head)), review_span.of_target({ kind = "commit", sha = head }))
    end
  end)

  it("a catch-up's runs from where it starts to where it ends", function()
    eq(ok(commits_from(OLDER, need.oids({ HEAD, OLDER }).value)), review_span.of_target({ kind = "since_last_look", from = OLDER, to = HEAD }))
  end)

  it("a branch's runs from its merge base to the working tree, and has no head", function()
    local target = { kind = "branch", merge_base = MERGE_BASE, root = "/repo", head = { kind = "branch", name = "topic", oid = HEAD } }
    eq(ok({ kind = "worktree", need = need.oids({ MERGE_BASE }).value, base = MERGE_BASE, root = "/repo" }), review_span.of_target(target))
  end)

  it("one commit of a PR names the PR among what it needs, so a force-push refetches it; without one its objects alone", function()
    eq(ok(commits_from(OLDER, need.pr_oids(7, { HEAD, OLDER }).value)), review_span.of_commit(HEAD, OLDER, PR))
    eq(ok(commits_from(OLDER, need.oids({ HEAD, OLDER }).value)), review_span.of_commit(HEAD, OLDER, nil))
    eq(ok(commits_from(review_span.empty_tree(HEAD), need.pr_oids(7, { HEAD }).value)), review_span.of_commit(HEAD, nil, PR))
  end)

  it("the interdiff's runs from the head last reviewed to the PR's", function()
    eq(ok(commits_from(OLDER, need.pr_oids(7, { OLDER }).value)), review_span.of_reviewed(PR, OLDER))
  end)

  it("refuses a commit that is no full object id, as its need does", function()
    for _, r in ipairs({
      review_span.of_target({ kind = "commit", sha = HEAD, parent = "abc" }),
      review_span.of_target({ kind = "branch", merge_base = "abc", root = "/repo" }),
      review_span.of_commit("abc", OLDER, PR),
      review_span.of_reviewed(PR, "abc"),
    }) do
      eq("object_need", results.error_of(r, "of a short id", "local_failed").op)
    end
  end)
end)
