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
-- submit, the pure path parsers and the pure readers it classifies with (gh_json, gh_parse, gh_run, result, time), so
-- no relay or agent input can reach it.
--
-- It also classifies what a mutation's gh run answered (FR-005), purely, for shell/gh.lua to act on:
--   ending          how the run ended: answered, refused, rate_limited, undecided, timed_out, failed
--   rejection       GitHub's refusal of a review: per-thread reasons and the review's (submit_rejected)
--   refusal         GitHub's refusal of a reply or resolve (reply_refused)
--   posted_review   the review GitHub posted, nil when its answer does not show it
--   posted_comment  the comment a reply posted, nil when its answer is malformed
--   TRANSIENT       GitHub's error types that are no decision to refuse
--   THREAD          the thread mutations: a reply, a resolve, an unresolve
--   thread_outcome  what a thread mutation's run answers: answered, refused, not_done or unknown
--   unknown         a thread mutation's unknown outcome: a fetch_failed that says GitHub may have done it
-- `thread_outcome` is the one place that decides whether a reply or resolve may have happened. Every unknown
-- outcome goes through `unknown`, so none is answered without its warning (a second send could post twice).
--
-- Every builder argument is typed at this seam, as gh_query types its own; each check raises at the
-- caller, whose defect it is, before any gh process exists:
--   reply, set_resolved   the thread id and the reply body are strings; the resolved flag is a boolean
--   submit_review         the event is a PermittedEvent; pr_id is a non-empty string (as submit.plan
--                         refuses any other); commit is a full object id (path.sha); body_final is a
--                         string; each inline thread's path is a repository path (path.repo_path), its
--                         body a string, its side LEFT or RIGHT and its range 1 <= first <= last
--                         (path.line_range)
--   every builder         the host cannot read as an option (gh_query.graphql)
-- submit.plan builds every such plan, so a raise here means a hand-built or stale plan, which would
-- otherwise reach GitHub as an invalid variable and come back as a late, opaque submit failure.

local gh_json = require("lookout.core.gh_json")
local gh_parse = require("lookout.core.gh_parse")
local gh_query = require("lookout.core.gh_query")
local gh_run = require("lookout.core.gh_run")
local number = require("lookout.core.number")
local path = require("lookout.core.path")
local result = require("lookout.core.result")
local submit = require("lookout.core.submit")
local text = require("lookout.core.text")
local time = require("lookout.core.time")

local at, is_name, is_integer = gh_json.at, gh_json.is_name, number.is_integer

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
-- `typed_text` and `typed` take the error level their caller would give `error` itself: 2 is the caller's caller.

---@param what string
---@param v any
---@param level integer?  default 2
---@return string
local function typed_text(what, v, level)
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

-- submit_review's caller, counted from draft_thread: draft_thread, vim.tbl_map, submit_review, its caller.
local THREAD_LEVEL = 4

---GitHub's DraftPullRequestReviewThread for an inline thread, each field typed. A line range ends at `line`
---and, when it spans more than one line, starts at `startLine` on the same side.
---@param t lookout.InlineThread
---@return table
local function draft_thread(t)
  local side = t.side
  if not SIDES[side] then
    error(("gh_mutation: the inline thread's side is not LEFT or RIGHT: %s"):format(vim.inspect(side)), THREAD_LEVEL)
  end
  local range = typed("inline thread's range", path.line_range(t.range), THREAD_LEVEL)
  local draft = {
    path = typed("inline thread's path", path.repo_path(t.path), THREAD_LEVEL),
    body = typed_text("inline thread's body", t.body, THREAD_LEVEL),
    line = range.last,
    side = side,
  }
  if range.first < range.last then
    draft.startLine, draft.startSide = range.first, side
  end
  return draft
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
  local body = typed_text("final body", plan.body_final, 2)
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
  return gh_query.graphql(host, REPLY, { threadId = typed_text("thread id", thread_id), body = typed_text("body", body) })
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
  return gh_query.graphql(host, resolved and RESOLVE or UNRESOLVE, { threadId = typed_text("thread id", thread_id) })
end

-- How a mutation ended --------------------------------------------------------------------------------

---GitHub's GraphQL error types that say it did not decide to refuse: a mutation answered with one was
---not refused. RATE_LIMITED: GitHub did not take it. The rest: GitHub may or may not have done it.
---@type table<string, "rate_limited" | "undecided">
M.TRANSIENT = { RATE_LIMITED = "rate_limited", INTERNAL = "undecided", SERVICE_UNAVAILABLE = "undecided", TIMEOUT = "undecided" }

---How GitHub starts the message of a query it gave up on ("... This may be the result of a timeout, or it
---could be a GitHub bug"), which can come without a type.
local GAVE_UP = "Something went wrong"

---What one of GitHub's errors says of the mutation when it is no refusal; nil when it is one. An error
---without a type is a refusal, but for the one GitHub sends when it gave up: it may have done it.
---@param e table
---@return "rate_limited" | "undecided" | nil
local function transience(e)
  if e.type == nil and is_name(e.message) and vim.startswith(e.message, GAVE_UP) then
    return "undecided"
  end
  return M.TRANSIENT[e.type]
end

---@alias lookout.gh.MutationEnding
---| { kind: "answered", decoded: any }                   -- exited 0 without GitHub's errors
---| { kind: "refused", errors: table[] }                 -- GitHub's errors, none transient: nothing was done
---| { kind: "rate_limited", out: lookout.ProcessOutput } -- GitHub's errors, the transient ones RATE_LIMITED
---| { kind: "undecided", errors: table[] }               -- those of GitHub's errors that are undecided, at least one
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
  local decoded = gh_json.decode(out.stdout)
  local errors = vim.tbl_filter(function(e)
    return type(e) == "table"
  end, vim.islist(at(decoded, "errors")) and decoded.errors or {})
  local function those(transient)
    return vim.tbl_filter(function(e)
      return transience(e) == transient
    end, errors)
  end
  local undecided = those("undecided")
  if #undecided > 0 then -- an unknown outcome outranks a rate limit: a retry could post twice
    return { kind = "undecided", errors = undecided }
  elseif #those("rate_limited") > 0 then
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
  return is_name(e.message) and text.clean(e.message) or nil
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

---Why a review's outcome is not known: what its run ended with when GitHub neither refused the review nor showed
---it posted.
---@param ending lookout.gh.MutationEnding  timed_out, undecided or answered
---@param timeout_ms integer  the timeout the run was armed with
---@return string
function M.no_outcome(ending, timeout_ms)
  if ending.kind == "timed_out" then
    return ("timed out after %d ms"):format(timeout_ms)
  elseif ending.kind == "undecided" then
    return message_of(ending.errors[1]) or "GitHub did not say whether it was posted"
  end
  return "the answer does not show the posted review"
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
---plan sent it (a review posts all of it or nothing). nil when the answer does not show its id and state, or
---shows a submitted state without a readable submission time: only a PENDING review has none (ReviewSummary).
---@param review any  data.addPullRequestReview.pullRequestReview
---@param plan lookout.SubmitPlan
---@return lookout.ReviewSummary?
function M.posted_review(review, plan)
  if not (is_name(at(review, "id")) and gh_parse.REVIEW_STATES[at(review, "state")]) then
    return nil
  end
  local submitted_at = time.parse_utc_lenient(review.submittedAt)
  if review.state ~= "PENDING" and not submitted_at then
    return nil
  end
  return {
    id = review.id,
    author = { kind = "user", login = plan.login },
    commit = plan.commit,
    state = review.state,
    body = plan.body_final,
    inline_count = #plan.inline,
    comments = vim.tbl_map(function(t)
      return { path = t.path, body = t.body, edited = false }
    end, plan.inline),
    submitted_at = submitted_at,
  }
end

---The comment a reply posted, read as gh_parse.thread_comment reads every comment, so the next threads read
---keeps what this accepts. nil when it is malformed or its author is not a user: the viewer just posted it,
---so a null or absent author (GitHub's unknown Actor) is a malformed answer (FR-152, NFR-012).
---@param node any  data.addPullRequestReviewThreadReply.comment
---@return lookout.ThreadComment?
function M.posted_comment(node)
  local comment = gh_parse.thread_comment(node)
  return comment and comment.author.kind == "user" and comment or nil
end

-- What a reply or resolve answers ----------------------------------------------------------------------

---A thread mutation: how to read what GitHub did, and what to say when that is not known.
---@class lookout.gh.ThreadMutation
---@field op string                                   its GraphQL operationName
---@field action "reply" | "resolve" | "unresolve"    the action reply_refused names
---@field may string                                  the warning an unknown outcome carries: GitHub may have done it
---@field done fun(decoded: any): (lookout.ThreadComment|boolean)?  what GitHub did, nil when its answer does not show it
---@field lacks string                                what an answer that does not show it is said to lack

---@param action "resolve" | "unresolve"
---@param op string
---@param field string  the field of `data` it answers in
---@return lookout.gh.ThreadMutation
local function toggle(action, op, field)
  return {
    op = op,
    action = action,
    may = ("the thread may have been %sd"):format(action),
    done = function(decoded)
      local state = at(decoded, "data", field, "thread", "isResolved")
      if type(state) == "boolean" then
        return state
      end
    end,
    lacks = ("no data.%s.thread.isResolved"):format(field),
  }
end

---@type table<"reply" | "resolve" | "unresolve", lookout.gh.ThreadMutation>
M.THREAD = {
  reply = {
    op = "LookoutAddPullRequestReviewThreadReply",
    action = "reply",
    may = "the reply may have been posted: check the thread before sending it again",
    done = function(decoded)
      return M.posted_comment(at(decoded, "data", "addPullRequestReviewThreadReply", "comment"))
    end,
    lacks = "no well-formed data.addPullRequestReviewThreadReply.comment",
  },
  resolve = toggle("resolve", "LookoutResolveReviewThread", "resolveReviewThread"),
  unresolve = toggle("unresolve", "LookoutUnresolveReviewThread", "unresolveReviewThread"),
}

---`m`'s unknown outcome, `detail` its cause: a fetch_failed whose detail ends saying GitHub may have done it
---(the closed set has no unknown-outcome kind for a thread mutation, ADR-0007).
---@param m lookout.gh.ThreadMutation
---@param detail string
---@return lookout.err.FetchFailed
function M.unknown(m, detail)
  return { kind = "fetch_failed", from = "github", op = m.op, detail = ("%s; %s"):format(detail, m.may) }
end

---What a thread mutation's finished run answers.
---@alias lookout.gh.ThreadOutcome
---| { kind: "answered", value: lookout.ThreadComment | boolean } -- the posted comment, or the thread's resolved state
---| { kind: "refused", error: lookout.err.ReplyRefused }         -- GitHub refused it: nothing was done
---| { kind: "not_done", failure: lookout.GhFailure }             -- GitHub never took it: a rate limit, gh logged out
---| { kind: "unknown", error: lookout.err.FetchFailed }          -- GitHub may have done it

---Decides what the finished run `out` of `m` answers. A run GitHub neither answered nor refused is not_done
---only when gh_run.failure finds a rate limit or a logged-out gh in it; a timeout, an undecided error
---whatever stands beside it, any other failed run (a lost connection) and an answer that does not show what
---GitHub did are unknown.
---@param m lookout.gh.ThreadMutation
---@param out lookout.ProcessOutput
---@param ctx { host: string, timeout_ms: integer }  the host gh asked, and the timeout the run was armed with
---@return lookout.gh.ThreadOutcome
function M.thread_outcome(m, out, ctx)
  local function unknown(detail)
    return { kind = "unknown", error = M.unknown(m, detail) }
  end
  local ending = M.ending(out)
  if ending.kind == "timed_out" then
    return unknown(("timed out after %d ms"):format(ctx.timeout_ms))
  elseif ending.kind == "undecided" then
    return unknown(message_of(ending.errors[1]) or "GitHub did not say whether it was done")
  elseif ending.kind == "refused" then
    return { kind = "refused", error = M.refusal(ending.errors, m.action).error }
  elseif ending.kind == "rate_limited" then
    return { kind = "not_done", failure = { kind = "rate_limited" } }
  elseif ending.kind == "failed" then
    local failure = gh_run.failure(ending.out, { op = m.op, host = ctx.host })
    if failure.kind == "error" and failure.error.kind == "fetch_failed" then
      return unknown(failure.error.detail)
    end
    return { kind = "not_done", failure = failure }
  end
  local value = m.done(ending.decoded)
  if value == nil then
    return unknown("the answer holds " .. m.lacks)
  end
  return { kind = "answered", value = value }
end

return M
