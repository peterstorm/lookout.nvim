-- Every canned GitHub answer the specs serve or parse, held to the query it answers (tests/support/graphql_answer.lua):
-- the recorded family (fixtures/gh), the templated one (fixtures/graphql) and the worlds' builders.
local answer = require("support.graphql_answer")

local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local SHA = string.rep("a", 40)

---lookout's documents by operation name, as it sends them.
local function documents()
  local query, mutation = require("lookout.core.gh_query"), require("lookout.core.gh_mutation")
  local target = { kind = "open_pr", pr = { author = { kind = "user", login = "alice" }, viewer_is_author = false } }
  local plan = { pr_id = "PR_1", commit = SHA, event = require("lookout.core.submit").allowed_events(target, "octocat")[1], body_final = "", inline = {} }
  local out = {}
  for _, request in ipairs({
    query.open_prs(REPO),
    query.pr_detail(REPO, 7),
    query.threads(REPO, 7),
    query.my_reviews(REPO, 7, "octocat"),
    query.commit_prs(REPO, SHA),
    query.viewer("github.com"),
    mutation.submit_review("github.com", plan),
    mutation.reply("github.com", "PRRT_1", "text"),
    mutation.set_resolved("github.com", "PRRT_1", true),
    mutation.set_resolved("github.com", "PRRT_1", false),
  }) do
    local body = vim.json.decode(request.stdin)
    out[body.operationName] = body.query
  end
  return out
end

describe("support.graphql_answer", function()
  local QUERY = [[
query Q($n: Int!) {
  pr(number: $n, orderBy: { field: X }) { id author { login } events { nodes { __typename ... on Closed { at } } } }
}]]

  it("finds nothing in an answer with exactly the selected fields, nulls and empty lists included", function()
    eq({}, answer.drift(QUERY, { pr = { id = 1, author = vim.NIL, events = { nodes = {} } } }))
    eq({}, answer.drift(QUERY, { pr = { id = 1, author = { login = "a" }, events = { nodes = { { __typename = "Closed", at = 1 }, { __typename = "Merged" } } } } }))
    eq({}, answer.drift(QUERY, { pr = vim.NIL }))
  end)

  it("names what is missing and what was not asked for, by its path", function()
    eq(
      { "pr.author: name was not asked for", "pr.events.nodes[]: no at", "pr: no id" },
      answer.drift(QUERY, { pr = { author = { login = "a", name = "b" }, events = { nodes = { { __typename = "Closed" } } } } })
    )
  end)
end)

describe("canned GitHub answers", function()
  local function holds(what, operation, body)
    it(("%s answers %s"):format(what, operation), function()
      eq({}, answer.drift(assert(documents()[operation], "lookout sends no " .. operation), body().data))
    end)
  end

  for _, row in ipairs({
    { "gh/index_page_1.json", "LookoutOpenPrs" },
    { "gh/index_page_2.json", "LookoutOpenPrs" },
    { "gh/pr_detail_open.json", "LookoutPrDetail" },
    { "gh/pr_detail_closed.json", "LookoutPrDetail" },
    { "gh/pr_detail_merged_null_merger.json", "LookoutPrDetail" },
    { "gh/threads.json", "LookoutReviewThreads" },
    { "gh/my_reviews.json", "LookoutMyReviews" },
    { "graphql/overlay/index.json", "LookoutOpenPrs" },
    { "graphql/review/pr_detail.json", "LookoutPrDetail" },
    { "graphql/history/commit_prs.json", "LookoutCommitPrs" },
  }) do
    local name, operation = row[1], row[2]
    holds(name, operation, function()
      return fixture(name)
    end)
  end

  for _, operation in ipairs({ "LookoutReviewThreads", "LookoutAddPullRequestReviewThreadReply", "LookoutResolveReviewThread", "LookoutUnresolveReviewThread" }) do
    holds("graphql/comments/threads.json", operation, function()
      return fixture("graphql/comments/threads.json")[operation]
    end)
  end

  holds("graphql/submit/my_reviews.json", "LookoutMyReviews", function()
    local templates = fixture("graphql/submit/my_reviews.json")
    local body = templates.LookoutMyReviews
    templates.review.comments.nodes = {} -- "$variables.threads": the drafts as they were posted
    body.data.repository.pullRequest.reviews.nodes = { templates.review }
    return body
  end)

  local github = require("acceptance.support.review_github")
  local pr = {
    number = 142,
    title = "Refactor auth",
    body = "",
    author = "alice",
    head_ref = "feature/auth",
    base_ref = "main",
    head = SHA,
    base = SHA,
    commits = { SHA },
    files = { { path = "a.lua", additions = 1, deletions = 0, change_type = "MODIFIED" } },
    checks = "SUCCESS",
    state = "CLOSED",
    closed_by = "bob",
    is_draft = false,
    viewer_did_author = false,
    updated_at = 0,
    threads = { { id = "PRRT_1", path = "a.lua", line = 1, resolved = false, author = "bob", body = "why?", database_id = 1 } },
  }
  holds("review_github", github.OPS.index, function()
    return github.index_page({ github.index_node(pr) })
  end)
  holds("review_github", github.OPS.detail, function()
    return github.detail_body(pr)
  end)
  holds("review_github", github.OPS.threads, function()
    return github.threads_body(pr)
  end)
  holds("review_github", github.OPS.commit_prs, function()
    return github.commit_prs_body({ github.commit_pr_node(pr) })
  end)

  local safety = require("acceptance.support.safety_world")
  for _, operation in ipairs(require("support.sorted").list(vim.tbl_values(safety.OPS))) do
    holds("safety_world", operation, function()
      return safety.answers({ head = SHA, base = SHA })[operation].stdout
    end)
  end
end)
