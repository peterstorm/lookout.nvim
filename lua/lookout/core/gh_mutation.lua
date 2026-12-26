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
-- submit, the pure path parsers and the pure readers it classifies with (gh_parse, result, time), so
-- no relay or agent input can reach it.
--
-- It also classifies what a mutation's gh run answered (FR-005), purely, for shell/gh.lua to act on:
--   ending          how the run ended: answered, refused, rate_limited, undecided, timed_out, failed
--   rejection       GitHub's refusal of a review: per-thread reasons and the review's (submit_rejected)
--   refusal         GitHub's refusal of a reply or resolve (reply_refused)
--   posted_review   the review GitHub posted, nil when its answer does not show it
--   posted_comment  the comment a reply posted, nil when its answer is malformed
--   TRANSIENT       GitHub's error types that are no decision to refuse
--
-- Every builder argument is typed at this seam, as gh_query types its own; each check raises at the
-- caller, whose defect it is, before any gh process exists:
--   reply, set_resolved   the thread id and the reply body are strings; the resolved flag is a boolean
--   submit_review         the event is a PermittedEvent; pr_id is a non-empty string (as submit.plan
--                         refuses any other); commit is a full object id (path.sha); body_final is a
--                         string; each inline thread's kind is "lines" or "file", its path a repository
--                         path (path.repo_path) and its body a string, and a lines thread's side is LEFT
--                         or RIGHT and its range 1 <= first <= last (path.line_range)
--   every builder         the host cannot read as an option (gh_query.graphql)
-- submit.plan builds every such plan, so a raise here means a hand-built or stale plan, which would
-- otherwise reach GitHub as an invalid variable and come back as a late, opaque submit failure.

local gh_parse = require("lookout.core.gh_parse")
local gh_query = require("lookout.core.gh_query")
local path = require("lookout.core.path")
local result = require("lookout.core.result")
local submit = require("lookout.core.submit")
local time = require("lookout.core.time")

local at, is_name, is_integer = gh_parse.at, gh_parse.is_name, gh_parse.is_integer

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
-- `text` and `typed` take the error level their caller would give `error` itself: 2 is the caller's caller.

---@param what string
---@param v any
---@param level integer?  default 2
---@return string
local function text(what, v, level)
  if type(v) ~= "string" then
    error(("gh_mutation: the %s is not a string: %s"):format(what, vim.inspect(v)), (level or 2) + 1)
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

-- submit_review's caller, counted from a build or from draft_thread: that function, vim.tbl_map,
-- submit_review, its caller. draft_thread tail-calls the build, so it leaves no frame of its own.
local THREAD_LEVEL = 4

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
    error(("gh_mutation: InlineThread kind outside the closed set: %s"):format(tostring(t.kind)), THREAD_LEVEL)
  end
  return build(t) -- a tail call: THREAD_LEVEL counts on it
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
  if not is_name(pr_id) then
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

-- How a mutation ended --------------------------------------------------------------------------------

---GitHub's GraphQL error types that say it did not decide to refuse: a mutation answered with one was
---not refused. RATE_LIMITED: GitHub did not take it. The rest: GitHub may or may not have done it.
---@type table<string, "rate_limited" | "undecided">
M.TRANSIENT = { RATE_LIMITED = "rate_limited", INTERNAL = "undecided", SERVICE_UNAVAILABLE = "undecided", TIMEOUT = "undecided" }

---@alias lookout.gh.MutationEnding
---| { kind: "answered", decoded: any }                   -- exited 0 without GitHub's errors
---| { kind: "refused", errors: table[] }                 -- GitHub's errors, none transient: nothing was done
---| { kind: "rate_limited", out: lookout.ProcessOutput } -- GitHub's errors, the transient ones RATE_LIMITED
---| { kind: "undecided", out: lookout.ProcessOutput }    -- GitHub's errors, one INTERNAL, SERVICE_UNAVAILABLE or TIMEOUT
---| { kind: "timed_out" }
---| { kind: "failed", out: lookout.ProcessOutput }       -- a non-zero exit without GitHub's errors

---How a mutation's gh run ended. GitHub's `errors` (the entries that are records) decide before the exit
---code, since gh exits non-zero on them too; an unknown outcome outranks a rate limit.
---@param out lookout.ProcessOutput
---@return lookout.gh.MutationEnding
function M.ending(out)
  if out.timed_out then
    return { kind = "timed_out" }
  end
  local decoded = gh_parse.decode(out.stdout)
  local errors = vim.tbl_filter(function(e)
    return type(e) == "table"
  end, vim.islist(at(decoded, "errors")) and decoded.errors or {})
  local function any(transient)
    return vim.iter(errors):any(function(e)
      return M.TRANSIENT[e.type] == transient
    end)
  end
  if any("undecided") then -- an unknown outcome outranks a rate limit: a retry could post twice
    return { kind = "undecided", out = out }
  elseif any("rate_limited") then
    return { kind = "rate_limited", out = out }
  elseif #errors > 0 then
    return { kind = "refused", errors = errors }
  elseif out.code ~= 0 then
    return { kind = "failed", out = out }
  end
  return { kind = "answered", decoded = decoded }
end

-- What GitHub refused or posted -----------------------------------------------------------------------

---@param e table  one of GitHub's errors
---@return string?
local function message_of(e)
  return is_name(e.message) and gh_parse.clean(e.message) or nil
end

---The 0-based index of the thread a GitHub error's path names (`[..., "threads", i, ...]`).
---@param error_path any
---@return integer?
local function thread_index(error_path)
  for k, step in ipairs(vim.islist(error_path) and error_path or {}) do
    local i = error_path[k + 1]
    if step == "threads" and is_integer(i) and i >= 0 then
      return i
    end
  end
  return nil
end

---GitHub's refusal of a review: an error naming threads[i] refuses the plan's i-th inline thread (its
---draft), any other error's message is the review's reason.
---@param errors table[]  a refused ending's errors
---@param plan lookout.SubmitPlan
---@return lookout.Err
function M.rejection(errors, plan)
  local per_thread, reason = {}, nil
  for _, e in ipairs(errors) do
    local i = thread_index(e.path)
    local thread = i and plan.inline[i + 1]
    if thread then
      per_thread[#per_thread + 1] = { draft_id = thread.draft_id, reason = message_of(e) or "GitHub refused this comment" }
    else
      reason = reason or message_of(e)
    end
  end
  if #per_thread == 0 then
    reason = reason or "GitHub refused the review"
  end
  return result.err({ kind = "submit_rejected", per_thread = per_thread, reason = reason })
end

---GitHub's refusal of a reply or resolve: reply_refused naming `action`, its reason GitHub's first message.
---@param errors table[]  a refused ending's errors (never empty)
---@param action "reply" | "resolve" | "unresolve"
---@return lookout.Err
function M.refusal(errors, action)
  local reason = message_of(errors[1]) or ("GitHub refused to " .. action .. " the thread")
  return result.err({ kind = "reply_refused", action = action, reason = reason })
end

---The review GitHub created: its id, state and submission time as GitHub answers them, the rest as the
---plan sent it (a review posts all of it or nothing). nil when the answer does not show its id and state.
---@param review any  data.addPullRequestReview.pullRequestReview
---@param plan lookout.SubmitPlan
---@return lookout.ReviewSummary?
function M.posted_review(review, plan)
  if not (is_name(at(review, "id")) and gh_parse.REVIEW_STATES[at(review, "state")]) then
    return nil
  end
  return {
    id = review.id,
    author = { kind = "user", login = plan.login },
    commit = plan.commit,
    state = review.state,
    body = plan.body_final,
    inline_count = #plan.inline,
    submitted_at = time.parse_utc_lenient(review.submittedAt),
  }
end

---The comment a reply posted (types/comments.lua's ThreadComment). nil when its id or url is not a
---non-empty string, its databaseId not a positive integer, its body not a string, its createdAt not a
---timestamp time.parse_utc_lenient reads, or its author not a user: the viewer just posted it, so a null
---or absent author (GitHub's unknown Actor) is a malformed answer, as is a login gh_parse.actor rejects
---after sanitizing (FR-152, NFR-012).
---@param c any  data.addPullRequestReviewThreadReply.comment
---@return lookout.ThreadComment?
function M.posted_comment(c)
  local author = gh_parse.actor(at(c, "author"))
  local database_id, created_at = at(c, "databaseId"), time.parse_utc_lenient(at(c, "createdAt"))
  if not (is_name(at(c, "id")) and is_integer(database_id) and database_id > 0 and author and author.kind == "user" and type(c.body) == "string" and created_at and is_name(c.url)) then
    return nil
  end
  return { id = c.id, database_id = database_id, author = author, body = c.body, created_at = created_at, url = c.url }
end

return M
