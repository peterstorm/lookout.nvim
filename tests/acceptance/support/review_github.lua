-- GitHub's answers about the review world's PRs, for the stand-in gh (tests/support/gh.lua): one builder per shape, each
-- a pure function of the model (review_world.Pr). World:serve puts them in a scenario; a spec that answers something of
-- its own builds the node here.
--
-- The stand-in is keyed by GraphQL operationName: the operations below are the names lookout's core/gh_query.lua gives
-- its read documents. The index and viewer names are the overlay contract's (lookout.OverlayGhOperation in
-- types/overlay.lua); the review reads follow its `Lookout` prefix, with `number` the PR-detail and threads variable.

local content = require("acceptance.support.review_content")

local M = {}

M.OPS = {
  index = "LookoutOpenPrs", -- open PRs, data.repository.pullRequests (types/overlay.lua)
  viewer = "LookoutViewer", -- data.viewer.login (types/overlay.lua)
  detail = "LookoutPrDetail", -- one PR, data.repository.pullRequest (tests/fixtures/graphql/review/pr_detail.json)
  threads = "LookoutReviewThreads", -- data.repository.pullRequest.reviewThreads
  commit_prs = "LookoutCommitPrs", -- data.repository.object.associatedPullRequests
}
M.NUMBER_VAR = "number"
---The GraphQL mutations lookout posts to GitHub (core/gh_mutation.lua's operation names): a call naming
---one of them is review work reaching GitHub.
M.MUTATIONS = {
  "LookoutAddPullRequestReview",
  "LookoutAddPullRequestReviewThreadReply",
  "LookoutResolveReviewThread",
  "LookoutUnresolveReviewThread",
}

---A time as GitHub writes it: ISO-8601 UTC, whole seconds.
---@param t integer  seconds since the epoch
---@return string
function M.iso(t)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", t) --[[@as string]]
end

local iso = M.iso

local function actor(login)
  if login == nil or login == vim.NIL then
    return vim.NIL
  end
  return { login = login }
end

---A PR as GitHub's commit → PRs answer lists it (the fields LookoutCommitPrs asks for). A
---review_world.Pr is one; `merged_at` is read only for a MERGED PR, `base_ref` defaults to main.
---@class review_world.CommitPr
---@field number integer
---@field title string
---@field author string
---@field state "OPEN"|"MERGED"|"CLOSED"
---@field merged_at integer?
---@field base_ref string?

---One associatedPullRequests node, in tests/fixtures/graphql/history/commit_prs.json's shape.
---@param pr review_world.CommitPr
---@return table
function M.commit_pr_node(pr)
  local merged = pr.state == "MERGED"
  return {
    number = pr.number,
    title = pr.title,
    url = ("%s/pull/%d"):format(content.URL, pr.number),
    state = pr.state,
    merged = merged,
    mergedAt = merged and iso(assert(pr.merged_at, "a merged PR needs merged_at")) or vim.NIL,
    baseRefName = pr.base_ref or "main",
    author = { login = pr.author },
  }
end

---GitHub's LookoutCommitPrs answer for a commit associated with `nodes` (commit_pr_node values). The
---object carries __typename, as the query asks for it (core/gh_query.lua).
---@param nodes table[]
---@return table
function M.commit_prs_body(nodes)
  return { data = { repository = { object = { __typename = "Commit", associatedPullRequests = { nodes = nodes } } } } }
end

---The GraphQL variable LookoutCommitPrs names its commit in (core/gh_query.lua's commit → PRs read): the
---stand-in keys a commit's answer on it.
M.COMMIT_VAR = "oid"

---@class review_world.CommitAnswer
---@field oid string        the commit
---@field nodes table[]?    its associated PRs (commit_pr_node values)
---@field body table?       a whole answer instead (a fixture's)

---The stand-in's LookoutCommitPrs answers (World:serve's responses[OPS.commit_prs]): each listed commit's
---PRs keyed on COMMIT_VAR, then `others` (default none) for every other commit.
---@param commits review_world.CommitAnswer[]
---@param others table[]?   the PRs every other commit is associated with
---@return table[]
function M.commit_prs_answers(commits, others)
  local out = {}
  for _, c in ipairs(commits) do
    out[#out + 1] = { stdout = c.body or M.commit_prs_body(assert(c.nodes, "a commit answer needs nodes or a body")), when = { [M.COMMIT_VAR] = c.oid }, repeats = true }
  end
  out[#out + 1] = { stdout = M.commit_prs_body(others or {}), repeats = true }
  return out
end

---@class review_world.ThreadComment
---@field id integer          its databaseId (its node id is "PRRC_<id>")
---@field author string|userdata   a login, or vim.NIL for a deleted account
---@field body string
---@field created_at integer  epoch seconds
---@field url string?         default: #142's discussion_r<id>

---@class review_world.ThreadAnswer
---@field id string
---@field path string
---@field line integer        on the PR's head (RIGHT)
---@field resolved boolean
---@field comments review_world.ThreadComment[]   oldest first

---@param c review_world.ThreadComment
---@return table
local function comment_node(c)
  return {
    id = "PRRC_" .. c.id,
    databaseId = c.id,
    author = actor(c.author),
    body = c.body,
    createdAt = iso(c.created_at),
    url = c.url or ("%s/pull/%d#discussion_r%d"):format(content.URL, content.PR, c.id),
  }
end

---GitHub's answer to a posted reply (LookoutAddPullRequestReviewThreadReply).
---@param comment review_world.ThreadComment
---@return table
function M.reply_answer(comment)
  return { data = { addPullRequestReviewThreadReply = { comment = comment_node(comment) } } }
end

---GitHub's answer to a posted review (LookoutAddPullRequestReview): a Comment of the viewer's.
---@param review { id: string, author: string, body: string, commit: string, submitted_at: integer, inline: integer? }
---@return table
function M.submitted_answer(review)
  return {
    data = {
      addPullRequestReview = {
        pullRequestReview = {
          id = review.id,
          author = actor(review.author),
          state = "COMMENTED",
          body = review.body,
          submittedAt = iso(review.submitted_at),
          commit = { oid = review.commit },
          comments = { totalCount = review.inline or 0 },
        },
      },
    },
  }
end

---GitHub's LookoutMyReviews answer for a PR the viewer has not reviewed.
---@param number integer
---@return table
function M.no_reviews(number)
  local none = { totalCount = 0, pageInfo = { hasPreviousPage = false, startCursor = vim.NIL }, nodes = {} }
  return { data = { repository = { pullRequest = { number = number, reviews = none } } } }
end

---GitHub's LookoutReviewThreads answer for `threads`: one page, every thread a LINE thread on the head
---side. The one builder of that shape (World:serve answers the model's threads through it).
---@param threads review_world.ThreadAnswer[]
---@return table
function M.threads_answer(threads)
  local nodes = {}
  for i, t in ipairs(threads) do
    local comments = {}
    for k, c in ipairs(t.comments) do
      comments[k] = comment_node(c)
    end
    nodes[i] = {
      id = t.id,
      isResolved = t.resolved,
      isOutdated = false,
      subjectType = "LINE", -- GitHub always answers it; gh_parse drops a thread without one
      path = t.path,
      line = t.line,
      originalLine = t.line,
      startLine = vim.NIL,
      originalStartLine = vim.NIL,
      diffSide = "RIGHT",
      startDiffSide = vim.NIL,
      comments = { totalCount = #comments, nodes = comments },
    }
  end
  return {
    data = {
      repository = {
        pullRequest = { reviewThreads = { totalCount = #nodes, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = nodes } },
      },
    },
  }
end

---The PR's GraphQL node id (PrCore.id, addPullRequestReview's pullRequestId): distinct per PR number.
---@param pr { number: integer }
---@return string
local function node_id(pr)
  return "PR_kwDO" .. pr.number
end

---A PR's node in the index answer (LookoutOpenPrs), from the model's fields, `overrides` over it (a
---GraphQL field the model does not carry, e.g. reviewRequests). The one
---builder of that shape: World:serve answers the model's open PRs through it; a spec answering an index
---of its own builds its nodes here.
---@param pr review_world.Pr
---@param overrides table?   GraphQL fields over the node
---@return table
function M.index_node(pr, overrides)
  local files = {}
  for i, f in ipairs(pr.files) do
    files[i] = { path = f.path, additions = f.additions, deletions = f.deletions, changeType = f.change_type }
  end
  local node = {
    id = node_id(pr),
    number = pr.number,
    title = pr.title,
    url = ("%s/pull/%d"):format(content.URL, pr.number),
    isDraft = pr.is_draft,
    isCrossRepository = false,
    author = actor(pr.author),
    viewerDidAuthor = pr.viewer_did_author,
    reviewRequests = { nodes = {} },
    headRefName = pr.head_ref,
    headRefOid = pr.head,
    baseRefName = pr.base_ref,
    baseRefOid = pr.base,
    updatedAt = iso(pr.updated_at),
    files = { totalCount = #files, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = files },
  }
  return overrides and vim.tbl_extend("force", node, overrides) or node
end

---One index page answer (LookoutOpenPrs): `nodes` (index_node values), of `opts.total` open PRs (default
---#nodes), with a next page after `opts.cursor` when `opts.has_next`.
---@param nodes table[]
---@param opts { total: integer?, has_next: boolean?, cursor: string? }?
---@return table
function M.index_page(nodes, opts)
  opts = opts or {}
  return {
    data = {
      repository = {
        pullRequests = {
          totalCount = opts.total or #nodes,
          pageInfo = { hasNextPage = opts.has_next == true, endCursor = opts.cursor or vim.NIL },
          nodes = nodes,
        },
      },
    },
  }
end

---The PR-detail answer: tests/fixtures/graphql/review/pr_detail.json with the model's values.
---@param pr review_world.Pr
---@return table
function M.detail_body(pr)
  local body = fixture("graphql/review/pr_detail.json")
  local node = body.data.repository.pullRequest
  node.id = node_id(pr)
  node.number = pr.number
  node.title = pr.title
  node.body = pr.body
  node.url = ("%s/pull/%d"):format(content.URL, pr.number)
  node.isDraft = pr.is_draft
  node.state = pr.state
  node.author = actor(pr.author)
  node.viewerDidAuthor = pr.viewer_did_author
  node.baseRefName = pr.base_ref
  node.baseRefOid = pr.base
  node.headRefName = pr.head_ref
  node.headRefOid = pr.head
  node.updatedAt = iso(pr.updated_at)
  node.commits.nodes[1].commit.oid = pr.checks_oid or pr.head
  node.commits.nodes[1].commit.statusCheckRollup = pr.checks == vim.NIL and vim.NIL or { state = pr.checks }
  node.merged = pr.state == "MERGED"
  node.closed = pr.state ~= "OPEN"
  node.mergedAt = pr.state == "MERGED" and iso(pr.merged_at or pr.updated_at) or vim.NIL
  node.mergedBy = pr.state == "MERGED" and actor(pr.merged_by) or vim.NIL
  node.closedAt = pr.state ~= "OPEN" and iso(pr.closed_at or pr.merged_at or pr.updated_at) or vim.NIL
  node.timelineItems = {
    nodes = pr.state == "CLOSED" and { { __typename = "ClosedEvent", actor = actor(pr.closed_by), createdAt = iso(pr.closed_at or pr.updated_at) } } or {},
  }
  return body
end

---The threads answer for the threads the model puts on a PR, a comment each.
---@param pr review_world.Pr
---@return table
function M.threads_body(pr)
  return M.threads_answer(vim.tbl_map(function(t)
    return {
      id = t.id,
      path = t.path,
      line = t.line,
      resolved = t.resolved,
      comments = { { id = t.database_id, author = t.author, body = t.body, created_at = content.BASE_TIME + 600, url = t.url } },
    }
  end, pr.threads))
end

---GitHub's answer about a number that is no PR, as gh gives it.
---@param n integer
---@return table
function M.not_found(n)
  return {
    stdout = {
      data = { repository = { pullRequest = vim.NIL } },
      errors = {
        {
          type = "NOT_FOUND",
          path = { "repository", "pullRequest" },
          message = ("Could not resolve to a PullRequest with the number of %d."):format(n),
        },
      },
    },
    stderr = ("GraphQL: Could not resolve to a PullRequest with the number of %d. (repository.pullRequest)\n"):format(n),
    exit = 1,
  }
end

return M
