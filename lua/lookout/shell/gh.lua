-- shell/gh: the GhPort adapter (AD-8, AD-13, NFR-022), the anti-corruption layer between gh and lookout.
-- The only file that passes exe = "gh" to shell/process.lua. Every GraphQL call is the request
-- core/gh_query builds (core/gh_mutation for the mutations, loaded on first use): `gh api graphql
-- --hostname <host> --input -` with the body on stdin, never a value in argv. Reads are parsed by
-- core/gh_parse, which also classifies a failed run. `new({ cwd, repo, on_dropped }, timeouts)` binds a
-- port to one GitHub repository; every method answers its callback exactly once with a lookout.Result,
-- after it has returned (NFR-001).
--
-- What a call answers:
--   * the process could not run → process's error as it answered it (gh_missing when gh is not on PATH);
--   * a read, a reply or a resolve past timeouts.gh_ms → fetch_failed{from = "github", op}, its detail
--     naming the timeout;
--   * a failed run is classified by gh_parse.failure: gh_unauthenticated{host}, pr_not_found{number} on a
--     PR read, fetch_failed{from = "github"}; a rate limit is rate_limited{reset_at}, its reset read next
--     with `gh api rate_limit` under gh_ms (fetch_failed{op = "rate_limit"} when that read fails). A failed
--     run is a read that exits non-zero, a reply or resolve that exits non-zero without GitHub's `errors`
--     or whose `errors` hold a transient type (RATE_LIMITED, INTERNAL, SERVICE_UNAVAILABLE, TIMEOUT), and
--     a review whose `errors` hold RATE_LIMITED alone among them: GitHub did not refuse it;
--   * a mutation GitHub refuses (a non-empty `errors` list, none of them transient) → reply_refused{action,
--     reason} for reply and resolve (types/comments.lua), submit_rejected{per_thread, reason?} for a review
--     (types/submit.lua);
--   * a review whose outcome is not known — past timeouts.submit_ms, a non-zero exit without GitHub's
--     `errors` (a lost connection), `errors` holding INTERNAL, SERVICE_UNAVAILABLE or TIMEOUT (GitHub may
--     have posted it), an answer that does not show the posted review — is submit_unknown{pr} (LC-1's
--     lose: the record is kept and the next submit reconciles first);
--   * a reply or resolve whose outcome is not known — the same endings, when they answer fetch_failed —
--     is fetch_failed whose detail ends saying GitHub may have done it ("the reply may have been posted:
--     check the thread before sending it again"), as the closed set has no unknown-outcome kind for them.
-- auth_status answers fetch_failed{op = "auth_status"} when gh's report names no account it can read.
-- open_prs takes the viewer's login (for review_requested) from that same `gh auth status` read, run
-- beside the first index page, so a refresh runs no GraphQL query but the index's; an auth failure is
-- its answer, as auth_status answers it.
-- Records gh_parse drops are left out of the answer (no record is partly trusted) and reported to the
-- binding's on_dropped with the op that read them: record kind, id and reason, never a body (AD-8).
-- Beside the port, for the health check, two reads bound to no repository: `version(cwd, timeouts, cb)`
-- (`gh --version`) and `auth_status_for(host, cwd, timeouts, cb)`, which answers as auth_status does.

local async = require("lookout.async")
local gh_parse = require("lookout.core.gh_parse")
local gh_query = require("lookout.core.gh_query")
local process = require("lookout.shell.process")
local result = require("lookout.core.result")
local text = require("lookout.core.text")

local M = {}

---Where a GhPort points: the directory gh runs in, and the repository its reads, mutations and fork
---parent name (its host is the one viewer and auth_status ask about); where the records gh_parse drops
---are reported (setup: the log ring, as the store's on_dropped).
---@class lookout.GhBinding
---@field cwd string
---@field repo lookout.GitHubRepo
---@field on_dropped fun(op: string, dropped: lookout.GhDropped[])  called only with a non-empty list

---@class lookout.GhTimeouts
---@field gh_ms integer      a read, a reply, a resolve
---@field submit_ms integer  a review submission (FR-057)

---The op of each call: its GraphQL operationName, else the name its error and log entry carry.
local OP = {
  viewer = "LookoutViewer",
  open_prs = "LookoutOpenPrs",
  pr = "LookoutPrDetail",
  threads = "LookoutReviewThreads",
  my_reviews = "LookoutMyReviews",
  commit_prs = "LookoutCommitPrs",
  reply = "LookoutAddPullRequestReviewThreadReply",
  resolve = "LookoutResolveReviewThread",
  unresolve = "LookoutUnresolveReviewThread",
  submit = "LookoutAddPullRequestReview",
  auth_status = "auth_status",
  fork_parent = "fork_parent",
  rate_limit = "rate_limit",
  version = "version",
}

---A thread mutation: its op, the action reply_refused names, and the field of `data` it answers in.
---@class lookout.gh.ThreadMutation
---@field op string
---@field action "reply" | "resolve" | "unresolve"
---@field field string
---@field unknown string  what a fetch_failed whose outcome is unknown adds to its detail: GitHub may have done it

---@type lookout.gh.ThreadMutation
local REPLY = {
  op = OP.reply,
  action = "reply",
  field = "addPullRequestReviewThreadReply",
  unknown = "the reply may have been posted: check the thread before sending it again",
}

---set_resolved's mutation, by the state asked for.
---@type table<boolean, lookout.gh.ThreadMutation>
local TOGGLE = {
  [true] = { op = OP.resolve, action = "resolve", field = "resolveReviewThread", unknown = "the thread may have been resolved" },
  [false] = { op = OP.unresolve, action = "unresolve", field = "unresolveReviewThread", unknown = "the thread may have been unresolved" },
}

---GitHub's GraphQL error types that say it did not decide to refuse: a mutation answered with one was
---not refused. RATE_LIMITED: GitHub did not take it. The rest: GitHub may or may not have done it.
---@type table<string, "rate_limited" | "undecided">
local TRANSIENT = { RATE_LIMITED = "rate_limited", INTERNAL = "undecided", SERVICE_UNAVAILABLE = "undecided", TIMEOUT = "undecided" }

---GitHub's PullRequestReviewState.
---@type table<string, true>
local REVIEW_STATES = { PENDING = true, COMMENTED = true, APPROVED = true, CHANGES_REQUESTED = true, DISMISSED = true }

-- Pure: reading an answer --------------------------------------------------------------------------------

---@param stdout string
---@return any  nil when stdout is not JSON; a JSON null field reads as absent
local function decode(stdout)
  local ok, v = pcall(vim.json.decode, stdout, { luanil = { object = true } })
  return ok and v or nil
end

---The value at `v.k1.k2...`, or nil where a step is not a table.
---@return any
local function at(v, ...)
  for i = 1, select("#", ...) do
    if type(v) ~= "table" then
      return nil
    end
    v = v[(select(i, ...))]
  end
  return v
end

---@param v any
---@return boolean
local function is_name(v)
  return type(v) == "string" and v ~= ""
end

---@param v any
---@return boolean
local function is_integer(v)
  return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
end

---GitHub's text, one clean line.
---@param s string
---@return string
local function clean(s)
  return text.single_line(text.sanitize(s))
end

local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

---GitHub's DateTime (`YYYY-MM-DDTHH:MM:SSZ`, fractional seconds dropped) as epoch seconds; nil for
---anything else. Days from the civil date after Howard Hinnant's `days_from_civil`.
---@param v any
---@return integer?
local function epoch(v)
  local y, mo, d, h, mi, s = (type(v) == "string" and v or ""):match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)%.?%d*Z$")
  if not y then
    return nil
  end
  y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
  local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
  if mo < 1 or mo > 12 or d < 1 or d > DAYS_IN_MONTH[mo] + ((mo == 2 and leap) and 1 or 0) or h > 23 or mi > 59 or s > 60 then
    return nil
  end
  local yy = mo <= 2 and y - 1 or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local doy = math.floor((153 * ((mo + 9) % 12) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400 + h * 3600 + mi * 60 + s
end

-- Pure: errors -------------------------------------------------------------------------------------------

---@param op string
---@param detail string
---@return lookout.Err
local function fetch_failed(op, detail)
  return result.err({ kind = "fetch_failed", from = "github", op = op, detail = detail })
end

---@param op string
---@param ms integer
---@return lookout.Err
local function timed_out(op, ms)
  return fetch_failed(op, ("timed out after %d ms"):format(ms))
end

---@param pr integer
---@return lookout.Err
local function submit_unknown(pr)
  return result.err({ kind = "submit_unknown", pr = pr })
end

-- Pure: how a mutation ended -----------------------------------------------------------------------------

---@alias lookout.gh.MutationEnding
---| { kind: "answered", decoded: any }               -- exited 0 without GitHub's errors
---| { kind: "refused", errors: table[] }                 -- GitHub's errors, none transient: nothing was done
---| { kind: "rate_limited", out: lookout.ProcessOutput } -- GitHub's errors, the transient ones RATE_LIMITED
---| { kind: "undecided", out: lookout.ProcessOutput }    -- GitHub's errors, one INTERNAL, SERVICE_UNAVAILABLE or TIMEOUT
---| { kind: "timed_out" }
---| { kind: "failed", out: lookout.ProcessOutput }       -- a non-zero exit without GitHub's errors

---@param out lookout.ProcessOutput
---@return lookout.gh.MutationEnding
local function mutation_ending(out)
  if out.timed_out then
    return { kind = "timed_out" }
  end
  local decoded = decode(out.stdout)
  local errors = vim.tbl_filter(function(e)
    return type(e) == "table"
  end, vim.islist(at(decoded, "errors")) and decoded.errors or {})
  local function any(transient)
    return vim.iter(errors):any(function(e)
      return TRANSIENT[e.type] == transient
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

---@param e table  one of GitHub's errors
---@return string?
local function message_of(e)
  return is_name(e.message) and clean(e.message) or nil
end

---The 0-based index of the thread a GitHub error's path names (`[..., "threads", i, ...]`).
---@param path any
---@return integer?
local function thread_index(path)
  for k, step in ipairs(vim.islist(path) and path or {}) do
    local i = path[k + 1]
    if step == "threads" and is_integer(i) and i >= 0 then
      return i
    end
  end
  return nil
end

---GitHub's refusal of a review: an error naming threads[i] refuses the plan's i-th inline thread (its
---draft), any other error's message is the review's reason.
---@param errors table[]
---@param plan lookout.SubmitPlan
---@return lookout.Err
local function rejection(errors, plan)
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

---The review GitHub created: its id, state and submission time as GitHub answers them, the rest as the
---plan sent it (a review posts all of it or nothing). nil when the answer does not show its id and state.
---@param review any  data.addPullRequestReview.pullRequestReview
---@param plan lookout.SubmitPlan
---@return lookout.ReviewSummary?
local function posted_review(review, plan)
  if not (is_name(at(review, "id")) and REVIEW_STATES[at(review, "state")]) then
    return nil
  end
  return {
    id = review.id,
    author = { kind = "user", login = plan.login },
    commit = plan.commit,
    state = review.state,
    body = plan.body_final,
    inline_count = #plan.inline,
    submitted_at = epoch(review.submittedAt),
  }
end

---The comment a reply posted (types/comments.lua's ThreadComment). nil when its id or url is not a
---non-empty string, its databaseId not a positive integer, its body not a string, its createdAt not a
---UTC ISO 8601 timestamp, or its author not a user: the viewer just posted it, so a null or absent author (GitHub's
---unknown Actor) is a malformed answer, as is a login gh_parse.actor rejects after sanitizing (FR-152, NFR-012).
---@param c any  data.addPullRequestReviewThreadReply.comment
---@return lookout.ThreadComment?
local function posted_comment(c)
  local author = gh_parse.actor(at(c, "author"))
  local database_id, created_at = at(c, "databaseId"), epoch(at(c, "createdAt"))
  if not (is_name(at(c, "id")) and is_integer(database_id) and database_id > 0 and author and author.kind == "user" and type(c.body) == "string" and created_at and is_name(c.url)) then
    return nil
  end
  return { id = c.id, database_id = database_id, author = author, body = c.body, created_at = created_at, url = c.url }
end

---The account `gh auth status` reports for `host`: the active one when gh holds several, else the first
---named; nil when it names none it can read. gh prints `Logged in to <host> account <login>` (older: `as <login>`).
---@param output string  stdout and stderr: older gh writes the report to stderr
---@param host string
---@return string?
local function logged_in_as(output, host)
  local lead = "Logged in to " .. vim.pesc(host)
  local login_pat = "([%w][%w_.%-%[%]]*)"
  local first, last, active
  for line in output:gmatch("[^\n]+") do
    local login = line:match(lead .. " account " .. login_pat) or line:match(lead .. " as " .. login_pat)
    if login then
      first, last = first or login, login
    elseif last and not active and line:find("Active account: true", 1, true) then
      active = last
    end
  end
  return active or first
end

-- Shell ------------------------------------------------------------------------------------------------

---Runs `fn` as a flow and answers its Result to `cb`.
---@param cb lookout.Callback<any>
---@param fn fun(): lookout.Result
local function flow(cb, fn)
  async.run(function()
    cb(fn())
  end)
end

---`fn` as a port call, for async.all.
---@param fn fun(): lookout.Result
---@return fun(cb: lookout.Callback<any>)
local function started(fn)
  return function(cb)
    flow(cb, fn)
  end
end

---Raises unless `cwd` names a directory and `timeouts[key]` is a positive integer for each of `keys`:
---a malformed argument is the caller's bug.
---@param fn string  the function checked, for the message
---@param cwd any
---@param timeouts any
---@param keys string[]
local function check_run(fn, cwd, timeouts, keys)
  assert(is_name(cwd), fn .. ": cwd must be a directory path")
  for _, key in ipairs(keys) do
    local ms = type(timeouts) == "table" and timeouts[key]
    assert(is_integer(ms) and ms > 0, fn .. ": timeouts." .. key .. " must be a positive integer")
  end
end

---@param binding lookout.GhBinding
---@param timeouts lookout.GhTimeouts
local function check(binding, timeouts)
  assert(type(binding) == "table", "gh.new: binding must be a table")
  for _, key in ipairs({ "host", "owner", "name" }) do
    assert(is_name(at(binding, "repo", key)), "gh.new: binding.repo." .. key .. " must be a non-empty string")
  end
  assert(vim.is_callable(binding.on_dropped), "gh.new: binding.on_dropped must be a function")
  check_run("gh.new", binding.cwd, timeouts, { "gh_ms", "submit_ms" })
end

---Inside a flow: one gh run in `cwd`.
---@param cwd string
---@param op string
---@param argv string[]
---@param stdin string?
---@param ms integer
---@return lookout.Result  Result<ProcessOutput>
local function run(cwd, op, argv, stdin, ms)
  return async.await(function(cb)
    process.run({ exe = "gh", argv = argv, cwd = cwd, stdin = stdin, timeout_ms = ms, op = op }, cb)
  end)
end

---The reads every gh call about `host` shares, run in `cwd` under `gh_ms`: classifying a failed run
---(`failed`), a read armed with gh_ms (`read`), and the account gh is logged in to (`auth_status`). A
---GhPort's binding and the health check's auth_status_for, which needs no repository, both build on it.
---@param cwd string
---@param host string
---@param gh_ms integer
local function reader(cwd, host, gh_ms)
  ---Inside a flow: the error a run that exited non-zero ended with; a rate limit with its reset time,
  ---read from `gh api rate_limit`.
  ---@param out lookout.ProcessOutput
  ---@param ctx lookout.GhReadContext
  ---@return lookout.Err
  local function failed(out, ctx)
    local f = gh_parse.failure(out, ctx)
    if f.kind == "error" then
      return result.err(f.error)
    end
    local r = run(cwd, OP.rate_limit, { "api", "rate_limit", "--hostname", host }, nil, gh_ms)
    if not r.ok then
      return r
    elseif r.value.timed_out then
      return timed_out(OP.rate_limit, gh_ms)
    elseif r.value.code ~= 0 then
      local again = gh_parse.failure(r.value, { op = OP.rate_limit, host = host })
      return again.kind == "error" and result.err(again.error) or fetch_failed(OP.rate_limit, "reading the rate limit was rate limited")
    end
    local limit = gh_parse.rate_limit(r.value.stdout) -- ok(the rate_limited error it completes)
    return limit.ok and result.err(limit.value) or limit
  end

  ---Inside a flow: the output of a read that exited 0, armed with gh_ms; else the error it ended with.
  ---@param op string
  ---@param argv string[]
  ---@param stdin string?
  ---@param number integer?  a PR read: GitHub's NOT_FOUND is pr_not_found{number}
  ---@return lookout.Result  Result<ProcessOutput>
  local function read(op, argv, stdin, number)
    local r = run(cwd, op, argv, stdin, gh_ms)
    if not r.ok then
      return r
    elseif r.value.timed_out then
      return timed_out(op, gh_ms)
    elseif r.value.code ~= 0 then
      return failed(r.value, { op = op, host = host, number = number })
    end
    return r
  end

  ---Inside a flow: the account `gh auth status` reports logged in on the host.
  ---@return lookout.Result  Result<lookout.GhAuth>
  local function auth_status()
    local r = read(OP.auth_status, { "auth", "status", "--hostname", host })
    if not r.ok then
      return r
    end
    local login = logged_in_as(r.value.stdout .. "\n" .. r.value.stderr, host)
    return login and result.ok({ host = host, login = login }) or fetch_failed(OP.auth_status, "gh auth status names no account it can read for " .. host)
  end

  return { failed = failed, read = read, auth_status = auth_status }
end

---The version gh reports (`gh version X.Y.Z (date)`), its X.Y.Z parsed into a vim.Version. Run in `cwd`,
---which no repository needs to hold, under timeouts.gh_ms. gh_missing when gh is not on PATH; a failing
---exit, a timeout or a report naming no version is local_failed{op = "version"}: `gh --version` asks
---GitHub nothing. A malformed argument is the caller's bug, raised here.
---@param cwd string
---@param timeouts { gh_ms: integer }
---@param cb lookout.Callback<vim.Version>
function M.version(cwd, timeouts, cb)
  check_run("gh.version", cwd, timeouts, { "gh_ms" })
  flow(cb, function()
    local r = run(cwd, OP.version, { "--version" }, nil, timeouts.gh_ms)
    if not r.ok then
      return r
    end
    local out = r.value
    local function local_failed(detail)
      return result.err({ kind = "local_failed", op = OP.version, detail = detail })
    end
    if out.timed_out then
      return local_failed(("timed out after %d ms"):format(timeouts.gh_ms))
    elseif out.code ~= 0 then
      local said = clean(out.stderr)
      return local_failed(("gh exited %d"):format(out.code) .. (said == "" and "" or (": " .. said)))
    end
    local named = out.stdout:match("^gh version (%d+%.%d+%.%d+)%f[^%d]")
    local version = named and vim.version.parse(named, { strict = true })
    return version and result.ok(version) or local_failed("unexpected gh output: " .. clean(vim.inspect(out.stdout)))
  end)
end

---What `gh auth status` reports for `host`, as a GhPort's auth_status reads it, run in `cwd` (no
---repository needed) under timeouts.gh_ms: the health check's read of the account. A malformed
---argument is the caller's bug, raised here.
---@param host string
---@param cwd string
---@param timeouts { gh_ms: integer }
---@param cb lookout.Callback<lookout.GhAuth>
function M.auth_status_for(host, cwd, timeouts, cb)
  assert(is_name(host), "gh.auth_status_for: host must be a non-empty string")
  check_run("gh.auth_status_for", cwd, timeouts, { "gh_ms" })
  flow(cb, reader(cwd, host, timeouts.gh_ms).auth_status)
end

---The GhPort over `binding.repo`, run in `binding.cwd`, each call armed with its kind's timeout
---(lookout.Timeouts carries both). A malformed argument is the caller's bug, raised here.
---@param binding lookout.GhBinding
---@param timeouts lookout.GhTimeouts
---@return lookout.GhPort
function M.new(binding, timeouts)
  check(binding, timeouts)
  local repo, host = binding.repo, binding.repo.host
  local reads = reader(binding.cwd, host, timeouts.gh_ms)
  local failed, read, auth_status = reads.failed, reads.read, reads.auth_status

  ---A gh_parse answer without its dropped records, which go to on_dropped under `op`.
  ---@param op string
  ---@param r lookout.Result  Result<GhParsed<T>>
  ---@return lookout.Result   Result<T>
  local function parsed(op, r)
    if not r.ok then
      return r
    elseif #r.value.dropped > 0 then
      binding.on_dropped(op, r.value.dropped)
    end
    return result.ok(r.value.value)
  end

  ---Inside a flow: a GraphQL read's answer, parsed by `parse`.
  ---@param op string
  ---@param req lookout.GhRequest
  ---@param parse fun(stdout: string): lookout.Result
  ---@param number integer?
  ---@return lookout.Result
  local function query(op, req, parse, number)
    local r = read(op, req.argv, req.stdin, number)
    return r.ok and parse(r.value.stdout) or r
  end

  ---Inside a flow: pages read one after another, each after the previous page's cursor, until the last
  ---page or `enough`. A cursor GitHub repeats is fetch_failed, never an endless read.
  ---@param op string
  ---@param first lookout.Result                          the first page's parsed answer
  ---@param next_page fun(cursor: string): lookout.Result  the page after `cursor`, parsed
  ---@param enough fun(pages: table[]): boolean
  ---@return lookout.Result  Result<page[]>
  local function paged(op, first, next_page, enough)
    local pages, seen, r = {}, {}, first
    while r.ok do
      pages[#pages + 1] = r.value
      local cursor = r.value.next_cursor
      if cursor == nil or enough(pages) then
        return result.ok(pages)
      elseif seen[cursor] then
        return fetch_failed(op, "GitHub answered the same page cursor twice")
      end
      seen[cursor] = true
      r = next_page(cursor)
    end
    return r
  end

  ---A failure of `m` whose outcome is unknown: a fetch_failed says in its detail that GitHub may have done
  ---it (the closed set has no unknown-outcome kind for a thread mutation, ADR-0007); any other error
  ---(logged out, rate limited) says GitHub did not, and is answered as it is.
  ---@param m lookout.gh.ThreadMutation
  ---@param r lookout.Err
  ---@return lookout.Err
  local function maybe_done(m, r)
    if r.error.kind ~= "fetch_failed" then
      return r
    end
    return fetch_failed(m.op, ("%s; %s"):format(r.error.detail, m.unknown))
  end

  ---Inside a flow: a reply or resolve mutation, armed with gh_ms: `answer(payload)` of what GitHub
  ---answered in data.<m.field>, reply_refused{m.action} when GitHub refuses it. A run that never started
  ---and a rate limit GitHub did not take are answered as they are; a timeout, a non-zero exit without
  ---GitHub's errors (a lost connection), a transient GitHub error and an answer `answer` cannot read
  ---leave the outcome unknown, and their fetch_failed says so (maybe_done).
  ---@param m lookout.gh.ThreadMutation
  ---@param req lookout.GhRequest
  ---@param answer fun(payload: any): lookout.Result
  ---@return lookout.Result
  local function thread_mutation(m, req, answer)
    local r = run(binding.cwd, m.op, req.argv, req.stdin, timeouts.gh_ms)
    if not r.ok then
      return r
    end
    local ending = mutation_ending(r.value)
    if ending.kind == "timed_out" then
      return maybe_done(m, timed_out(m.op, timeouts.gh_ms))
    elseif ending.kind == "rate_limited" then
      return failed(ending.out, { op = m.op, host = host })
    elseif ending.kind == "failed" or ending.kind == "undecided" then
      return maybe_done(m, failed(ending.out, { op = m.op, host = host }))
    elseif ending.kind == "refused" then
      local reason = message_of(ending.errors[1]) or ("GitHub refused to " .. m.action .. " the thread")
      return result.err({ kind = "reply_refused", action = m.action, reason = reason })
    end
    local answered = answer(at(ending.decoded, "data", m.field))
    return answered.ok and answered or maybe_done(m, answered)
  end

  ---@type lookout.GhPort
  local port = {}

  function port.viewer(cb)
    flow(cb, function()
      return query(OP.viewer, gh_query.viewer(host), gh_parse.viewer)
    end)
  end

  function port.auth_status(cb)
    flow(cb, auth_status)
  end

  function port.fork_parent(cb)
    flow(cb, function()
      local slug = ("%s/%s/%s"):format(host, repo.owner, repo.name)
      local r = read(OP.fork_parent, { "repo", "view", slug, "--json", "parent" })
      return r.ok and gh_parse.fork_parent(r.value.stdout) or r
    end)
  end

  function port.open_prs(max_prs, cb)
    assert(is_integer(max_prs) and max_prs >= 1, "gh.open_prs: max_prs must be a positive integer")
    flow(cb, function()
      local function stdout_of(after)
        return function()
          return query(OP.open_prs, gh_query.open_prs(repo, after), result.ok)
        end
      end
      local auth, first = unpack(async.all({ started(auth_status), started(stdout_of(nil)) }))
      if not auth.ok then
        return auth
      end
      local function parse(r)
        return r.ok and parsed(OP.open_prs, gh_parse.index_page(r.value, auth.value.login)) or r
      end
      local pages = paged(OP.open_prs, parse(first), function(cursor)
        return parse(stdout_of(cursor)())
      end, function(held)
        local n = 0
        for _, page in ipairs(held) do
          n = n + #page.prs
        end
        return n >= max_prs
      end)
      return pages.ok and result.ok(gh_parse.index(pages.value, max_prs)) or pages
    end)
  end

  function port.pr(number, cb)
    flow(cb, function()
      return parsed(OP.pr, query(OP.pr, gh_query.pr_detail(repo, number), function(stdout)
        return gh_parse.pr_detail(stdout, number)
      end, number))
    end)
  end

  function port.threads(number, cb)
    flow(cb, function()
      local function page(after)
        return parsed(OP.threads, query(OP.threads, gh_query.threads(repo, number, after), gh_parse.threads_page, number))
      end
      local pages = paged(OP.threads, page(nil), page, function()
        return false
      end)
      if not pages.ok then
        return pages
      end
      local threads = {}
      for _, p in ipairs(pages.value) do
        vim.list_extend(threads, p.threads)
      end
      return result.ok(threads)
    end)
  end

  function port.my_reviews(number, login, cb)
    flow(cb, function()
      return parsed(OP.my_reviews, query(OP.my_reviews, gh_query.my_reviews(repo, number, login), function(stdout)
        return gh_parse.my_reviews(stdout, login)
      end, number))
    end)
  end

  function port.commit_prs(sha, cb)
    flow(cb, function()
      return parsed(OP.commit_prs, query(OP.commit_prs, gh_query.commit_prs(repo, sha), gh_parse.commit_prs))
    end)
  end

  function port.reply(thread_id, body, cb)
    local req = require("lookout.core.gh_mutation").reply(host, thread_id, body)
    flow(cb, function()
      return thread_mutation(REPLY, req, function(payload)
        local comment = posted_comment(at(payload, "comment"))
        return comment and result.ok(comment) or fetch_failed(REPLY.op, ("the answer holds no well-formed data.%s.comment"):format(REPLY.field))
      end)
    end)
  end

  function port.set_resolved(thread_id, resolved, cb)
    local req = require("lookout.core.gh_mutation").set_resolved(host, thread_id, resolved)
    local m = TOGGLE[resolved] -- gh_mutation raised above unless `resolved` is a boolean
    flow(cb, function()
      return thread_mutation(m, req, function(payload)
        local state = at(payload, "thread", "isResolved")
        return type(state) == "boolean" and result.ok(state) or fetch_failed(m.op, ("the answer holds no data.%s.thread.isResolved"):format(m.field))
      end)
    end)
  end

  function port.submit_review(plan, cb)
    local req = require("lookout.core.gh_mutation").submit_review(host, plan)
    flow(cb, function()
      local r = run(binding.cwd, OP.submit, req.argv, req.stdin, timeouts.submit_ms)
      if not r.ok then
        return r
      end
      local ending = mutation_ending(r.value)
      if ending.kind == "refused" then
        return rejection(ending.errors, plan)
      elseif ending.kind == "rate_limited" then
        return failed(ending.out, { op = OP.submit, host = host })
      elseif ending.kind == "answered" then
        local review = posted_review(at(ending.decoded, "data", "addPullRequestReview", "pullRequestReview"), plan)
        if review then
          return result.ok(review)
        end
      end
      return submit_unknown(plan.pr)
    end)
  end

  return port
end

return M
