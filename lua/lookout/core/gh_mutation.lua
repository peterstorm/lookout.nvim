-- core/gh_mutation: the GraphQL mutations lookout sends (AD-8, FR-055, NFR-013). Pure.
--
-- Each builder returns the one gh process gh_query.graphql encodes (OWN-2): `gh api graphql --hostname
-- <host> --input -` with { query, variables, operationName } on stdin. A document is a constant and
-- every input travels in `variables`, so any string decodes from the stdin JSON byte-equal; no value
-- goes through -F or -f, and nothing is spliced into a query.
--
-- The operation names and variables are the contract the stand-in gh keys on (types/submit.lua, the
-- CT-9, CT-10 and CT-12 headers):
--   LookoutAddPullRequestReview             { pullRequestId, commitOID, event, body, threads }
--   LookoutAddPullRequestReviewThreadReply  { threadId, body }
--   LookoutResolveReviewThread              { threadId }
--   LookoutUnresolveReviewThread            { threadId }
--
-- submit_review(host, plan) takes only the plan's PermittedEvent (the owned rule of core/submit.lua): a
-- value allowed_events did not issue, unchanged, raises. It sends the plan's pr_id as pullRequestId; a PR
-- without a node id never reaches it, since submit.review_at refuses one locally as local_failed.
-- INV-2: the bodies sent here are what the person typed; this module reaches nothing but gh_query,
-- submit and the pure path parsers, so no relay or agent input can reach it.
--
-- Every argument is typed at this seam, as gh_query types its own; each check raises at the caller,
-- whose defect it is, before any gh process exists:
--   reply, set_resolved   the thread id and the reply body are strings; the resolved flag is a boolean
--   submit_review         the event is a PermittedEvent; pr_id is a non-empty string (as submit.plan
--                         refuses any other); commit is a full object id (path.sha); body_final is a
--                         string; each inline thread's kind is "lines" or "file", its path a repository
--                         path (path.repo_path) and its body a string, and a lines thread's side is LEFT
--                         or RIGHT and its range 1 <= first <= last (path.line_range)
--   every builder         the host cannot read as an option (gh_query.graphql)
-- submit.plan builds every such plan, so a raise here means a hand-built or stale plan, which would
-- otherwise reach GitHub as an invalid variable and come back as a late, opaque submit failure.

local gh_query = require("lookout.core.gh_query")
local path = require("lookout.core.path")
local submit = require("lookout.core.submit")

local M = {}

-- Documents --------------------------------------------------------------------------------------------

---The posted review, with the fields of a ReviewSummary (gh_query's LookoutMyReviews nodes).
local SUBMIT_REVIEW = [[
mutation LookoutAddPullRequestReview($pullRequestId: ID!, $commitOID: GitObjectID!, $event: PullRequestReviewEvent!, $body: String!, $threads: [DraftPullRequestReviewThread!]!) {
  addPullRequestReview(input: { pullRequestId: $pullRequestId, commitOID: $commitOID, event: $event, body: $body, threads: $threads }) {
    pullRequestReview {
      id author { login } state body submittedAt
      commit { oid }
      comments { totalCount }
    }
  }
}]]

---The posted comment, with the fields of a ThreadComment (gh_query's LookoutReviewThreads comments).
local REPLY = [[
mutation LookoutAddPullRequestReviewThreadReply($threadId: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: { pullRequestReviewThreadId: $threadId, body: $body }) {
    comment { id databaseId author { login } body createdAt url }
  }
}]]

local RESOLVE = [[
mutation LookoutResolveReviewThread($threadId: ID!) {
  resolveReviewThread(input: { threadId: $threadId }) {
    thread { id isResolved }
  }
}]]

local UNRESOLVE = [[
mutation LookoutUnresolveReviewThread($threadId: ID!) {
  unresolveReviewThread(input: { threadId: $threadId }) {
    thread { id isResolved }
  }
}]]

-- Typed inputs -----------------------------------------------------------------------------------------

---@param what string
---@param v any
---@param level integer?  the error level; default 3, the builder's caller
---@return string
local function text(what, v, level)
  if type(v) ~= "string" then
    error(("gh_mutation: the %s is not a string: %s"):format(what, vim.inspect(v)), level or 3)
  end
  return v
end

---The value of a core/path parse, or a raise naming `what` at `level`.
---@generic T
---@param what string
---@param parsed lookout.Result<T>
---@param level integer
---@return T
local function typed(what, parsed, level)
  if not parsed.ok then
    error(("gh_mutation: the %s is malformed: %s"):format(what, parsed.error.detail), level + 1)
  end
  return parsed.value
end

---@type table<string, true>
local SIDES = { LEFT = true, RIGHT = true }

-- Review threads ---------------------------------------------------------------------------------------

-- Raised at level 5: the build, draft_thread, vim.tbl_map, submit_review, then submit_review's caller.
local THREAD_LEVEL = 5

---InlineThread kind -> GitHub's DraftPullRequestReviewThread for it, each field typed. A line range ends
---at `line` and, when it spans more than one line, starts at `startLine` on the same side; a file thread
---has no line.
---@type table<string, fun(t: lookout.InlineThread): table>
local DRAFT_THREAD = {
  lines = function(t)
    local side = t.side
    if not SIDES[side] then
      error(("gh_mutation: the inline thread's side is not LEFT or RIGHT: %s"):format(vim.inspect(side)), THREAD_LEVEL)
    end
    local range = typed("inline thread's range", path.line_range(t.range), THREAD_LEVEL)
    local draft = {
      path = typed("inline thread's path", path.repo_path(t.path), THREAD_LEVEL),
      body = text("inline thread's body", t.body, THREAD_LEVEL),
      line = range.last,
      side = side,
    }
    if range.first < range.last then
      draft.startLine, draft.startSide = range.first, side
    end
    return draft
  end,
  file = function(t)
    return {
      path = typed("inline thread's path", path.repo_path(t.path), THREAD_LEVEL),
      body = text("inline thread's body", t.body, THREAD_LEVEL),
      subjectType = "FILE",
    }
  end,
}

---@param t lookout.InlineThread
---@return table
local function draft_thread(t)
  local build = DRAFT_THREAD[t.kind]
  if not build then
    error(("gh_mutation: InlineThread kind outside the closed set: %s"):format(tostring(t.kind)), 4)
  end
  return build(t)
end

-- Mutations --------------------------------------------------------------------------------------------

---Submits `plan` as one review of the PR whose GraphQL node id is `plan.pr_id`: its event, its final
---body and one draft thread per inline entry, in plan order, on the plan's commit. A plan whose event is
---not a PermittedEvent allowed_events issued, whose pr_id is not a non-empty string (submit.review_at
---refuses a PR without a node id before any plan is made), or any other field of which is not of its
---declared type (the header's list) raises.
---@param host string
---@param plan lookout.SubmitPlan
---@return lookout.GhRequest
function M.submit_review(host, plan)
  if not submit.is_permitted(plan.event) then
    error("gh_mutation.submit_review needs a plan whose event is a PermittedEvent from submit.allowed_events", 2)
  end
  local pr_id = plan.pr_id
  if type(pr_id) ~= "string" or pr_id == "" then
    error(("gh_mutation: the pull request id is not a non-empty string: %s"):format(vim.inspect(pr_id)), 2)
  end
  local commit = typed("commit", path.sha(plan.commit), 2)
  local body = text("final body", plan.body_final, 2)
  return gh_query.graphql(host, SUBMIT_REVIEW, {
    pullRequestId = pr_id,
    commitOID = commit,
    event = plan.event.event,
    body = body,
    threads = vim.tbl_map(draft_thread, plan.inline),
  })
end

---Replies `body` to the review thread `thread_id`.
---@param host string
---@param thread_id string
---@param body string  the reply as the person typed it
---@return lookout.GhRequest
function M.reply(host, thread_id, body)
  return gh_query.graphql(host, REPLY, { threadId = text("thread id", thread_id), body = text("body", body) })
end

---Resolves (`resolved`) or unresolves the review thread `thread_id`.
---@param host string
---@param thread_id string
---@param resolved boolean
---@return lookout.GhRequest
function M.set_resolved(host, thread_id, resolved)
  if type(resolved) ~= "boolean" then
    error("gh_mutation: the resolved flag is not a boolean: " .. vim.inspect(resolved), 2)
  end
  return gh_query.graphql(host, resolved and RESOLVE or UNRESOLVE, { threadId = text("thread id", thread_id) })
end

return M
