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
-- value allowed_events did not issue, unchanged, raises. It sends the plan's pr_id as pullRequestId and
-- omits the variable when the plan has none. INV-2: the bodies sent here are what the person
-- typed; this module reaches nothing but gh_query and submit, so no relay or agent input can reach it.
--
-- What is checked, and what is trusted. Each check below raises at the caller, whose defect it is:
--   reply, set_resolved   the thread id and the reply body are strings; the resolved flag is a boolean
--   submit_review         the event is a PermittedEvent; pr_id is nil or a non-empty string (as
--                         submit.plan refuses any other); each inline thread's kind is "lines" or "file"
--   every builder         the host cannot read as an option (gh_query.graphql)
-- The rest of a plan (commit, body_final, and each inline thread's path, body, side and range) is trusted
-- as the lookout.SubmitPlan type declares it: submit.plan is its only constructor and builds those fields
-- from typed drafts, so this module passes them on unchecked.

local gh_query = require("lookout.core.gh_query")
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
---@return string
local function text(what, v)
  if type(v) ~= "string" then
    error(("gh_mutation: the %s is not a string: %s"):format(what, vim.inspect(v)), 3)
  end
  return v
end

-- Review threads ---------------------------------------------------------------------------------------

---InlineThread kind -> GitHub's DraftPullRequestReviewThread for it. A line range ends at `line` and,
---when it spans more than one line, starts at `startLine` on the same side; a file thread has no line.
---@type table<string, fun(t: lookout.InlineThread): table>
local DRAFT_THREAD = {
  lines = function(t)
    local draft = { path = t.path, body = t.body, line = t.range.last, side = t.side }
    if t.range.first < t.range.last then
      draft.startLine, draft.startSide = t.range.first, t.side
    end
    return draft
  end,
  file = function(t)
    return { path = t.path, body = t.body, subjectType = "FILE" }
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
---body and one draft thread per inline entry, in plan order, on the plan's commit. A plan without a
---pr_id sends no pullRequestId, which the document requires, so GitHub refuses the review
---(submit_rejected): the id is GitHub's to give, never lookout's to invent. A plan whose event is not a
---PermittedEvent allowed_events issued, or whose pr_id is neither nil nor a non-empty string, raises.
---@param host string
---@param plan lookout.SubmitPlan
---@return lookout.GhRequest
function M.submit_review(host, plan)
  if not submit.is_permitted(plan.event) then
    error("gh_mutation.submit_review needs a plan whose event is a PermittedEvent from submit.allowed_events", 2)
  end
  local pr_id = plan.pr_id
  if pr_id ~= nil and (type(pr_id) ~= "string" or pr_id == "") then
    error(("gh_mutation: the pull request id is neither absent nor a non-empty string: %s"):format(vim.inspect(pr_id)), 2)
  end
  return gh_query.graphql(host, SUBMIT_REVIEW, {
    pullRequestId = pr_id,
    commitOID = plan.commit,
    event = plan.event.event,
    body = plan.body_final,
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
