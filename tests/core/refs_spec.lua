-- core/refs: the names of lookout's refs (AD-14, ADR-0032). A PR ref carries the GitHub repository it is of, so two
-- worktrees of one clone that chose different repositories never read or prune each other's. Pure.

local refs = require("lookout.core.refs")

local DEMO = { host = "github.com", owner = "lookout", name = "demo" }
local FORK = { host = "github.com", owner = "fork", name = "demo" }
local KEY = "github.com_lookout_demo-" .. vim.fn.sha256("github.com/lookout/demo"):sub(1, 8)
local OID = ("ab"):rep(20)

describe("refs.of", function()
  it("names a PR's refs by family, repository and number", function()
    local of = refs.of(DEMO)
    eq("refs/lookout/pr/" .. KEY .. "/142", of.pr(142))
    eq("refs/lookout/base/" .. KEY .. "/142", of.base(142))
    eq("refs/lookout/reviewed/" .. KEY .. "/142", of.reviewed(142))
    eq("refs/lookout/checkout/" .. KEY .. "/142", of.checkout(142))
    eq("refs/lookout/rescued/" .. KEY .. "/142", of.rescued(142))
    eq("refs/lookout/pr/" .. KEY .. "/", of.pr_prefix)
    eq(true, vim.startswith(of.rescued(142), refs.RESCUED), "every repository's rescued refs share a root")
  end)

  it("property: parse answers the family and number of its own refs, and nothing for another repository's", function()
    property(function(rand)
      return { family = ({ "pr", "base", "reviewed", "checkout", "rescued" })[rand(1, 5)], pr = rand(1, 99999) }
    end, function(c)
      local ref = refs.of(DEMO)[c.family](c.pr)
      eq(c, refs.of(DEMO).parse(ref))
      eq(nil, refs.of(FORK).parse(ref), "the fork's PR of the same number is another one")
    end)
  end)

  it("parse answers nothing for a ref that is no PR's: a commit, a last look, an earlier build's name, a number git would not write", function()
    for _, ref in ipairs({
      refs.commit(OID), "refs/lookout/last-look/main", "refs/lookout/last-look/" .. KEY .. "/1", "refs/lookout/pr/142",
      "refs/lookout/pr/" .. KEY .. "/0", "refs/lookout/pr/" .. KEY .. "/1x", "refs/heads/pr/" .. KEY .. "/1", "",
    }) do
      eq(nil, refs.of(DEMO).parse(ref), ref)
    end
  end)

  it("names refs git accepts for every repository name GitHub allows, dots included", function()
    for _, name in ipairs({ "a..b", "...", ".x", "demo.js", "x.lock", "-" }) do
      local ref = refs.of({ host = "github.com", owner = "o", name = name }).pr(1)
      vim.fn.system({ "git", "check-ref-format", ref })
      eq(0, vim.v.shell_error, ref)
      eq({ family = "pr", pr = 1 }, refs.of({ host = "github.com", owner = "o", name = name }).parse(ref))
    end
  end)
end)

describe("refs.commit", function()
  it("names an object by its id, and commit_oid reads it back from that ref alone", function()
    eq("refs/lookout/commit/" .. OID, refs.commit(OID))
    eq(OID, refs.commit_oid(refs.commit(OID)))
    for _, ref in ipairs({ "refs/lookout/pr/" .. OID, "refs/lookout/commit/x/" .. OID, refs.of(DEMO).pr(1) }) do
      eq(nil, refs.commit_oid(ref), ref)
    end
  end)
end)
