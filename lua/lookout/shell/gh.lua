-- shell/gh: the GhPort adapter (AD-8, AD-13, NFR-022), the anti-corruption layer between gh and lookout.
-- The only file that passes exe = "gh" to shell/process.lua. Every GraphQL call is the request
-- core/gh_query builds (core/gh_mutation for the mutations, loaded on first use): `gh api graphql
-- --hostname <host> --input -` with the body on stdin, never a value in argv. Reads are parsed by
-- core/gh_parse; core/gh_run classifies a failed run and reads gh auth status; core/gh_mutation
-- classifies how a mutation's run ended, what GitHub refused or posted and what a reply or resolve answers.
-- This file runs gh, arms each run's timeout and answers what those pure rules decide.
-- `new({ cwd, repo, on_dropped, log }, timeouts)` binds a port to one GitHub repository; every method answers its
-- callback exactly once with a lookout.Result, after it has returned (NFR-001); only a defect raised before
-- gh runs is answered at once.
--
-- What a call answers:
--   * process answers an error → that error as it is (gh_missing when gh is not on PATH), but for a reply or
--     resolve whose gh ran (below);
--   * a read, a reply or a resolve past timeouts.gh_ms → fetch_failed{from = "github", op}, its detail
--     naming the timeout;
--   * a failed run is classified by gh_run.failure: gh_unauthenticated{host}, pr_not_found{number} on a
--     PR read, fetch_failed{from = "github"}; a rate limit is rate_limited{reset_at}, its reset read next
--     with `gh api rate_limit` under gh_ms (fetch_failed{op = "rate_limit"} when that read fails). A failed
--     run is a read that exits non-zero, a mutation that exits non-zero without GitHub's `errors`, and one
--     whose `errors` hold RATE_LIMITED and nothing undecided (below): GitHub did not refuse it;
--   * a mutation GitHub refuses (a non-empty `errors` list, none of them transient) → reply_refused{action,
--     reason} for reply and resolve (types/comments.lua), submit_rejected{per_thread, reason?} for a review
--     (types/submit.lua);
--   * an undecided error (INTERNAL, SERVICE_UNAVAILABLE, TIMEOUT, or GitHub's untyped "Something went
--     wrong") leaves a mutation's outcome unknown, whatever else `errors` holds: GitHub may have done it;
--   * a review's outcome is known only from the posted review or submit_rejected; after any other answer the
--     caller keeps the record and the next submit reconciles first (LC-1's lose). submit_unknown{pr, cause} is
--     that answer past timeouts.submit_ms, on an undecided error and on an answer that does not show the
--     posted review; a failed run answers its classified error, which names the cause;
--   * a reply or resolve whose outcome is unknown — past timeouts.gh_ms, an undecided error, a failed run that
--     is neither a rate limit nor a logged-out gh (a lost connection), an answer that does not show what was
--     done, output process could not keep or read, and a defect while the answer is read, which is then
--     surfaced — is fetch_failed whose detail ends saying GitHub may have done it ("the reply may have been
--     posted: check the thread before sending it again"), as the closed set has no unknown-outcome kind for
--     them. core/gh_mutation.thread_outcome decides it;
--   * any other defect in the call itself → local_failed{op}, then surfaced on the next tick (FR-032).
-- Every defect goes to the binding's log too, with its traceback. The health check's two reads have none.
-- auth_status answers fetch_failed{op = "auth_status"} when gh's report names no account it can read.
-- open_prs takes the viewer's login (for review_requested) from that same `gh auth status` read, run
-- beside the first index page, so a refresh runs no GraphQL query but the index's; an auth failure is
-- its answer, as auth_status answers it.
-- Records gh_parse drops are left out of the answer (no record is partly trusted) and reported to the
-- binding's on_dropped with the op that read them: record kind, id and reason, never a body (AD-8).
-- Beside the port, for the health check, two reads bound to no repository: `version(cwd, timeouts, cb)`
-- (`gh --version`) and `auth_status_for(host, cwd, timeouts, cb)`, which answers as auth_status does.

local async = require("lookout.async")
local gh_json = require("lookout.core.gh_json")
local gh_parse = require("lookout.core.gh_parse")
local gh_query = require("lookout.core.gh_query")
local gh_run = require("lookout.core.gh_run")
local number = require("lookout.core.number")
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
---@field log fun(line: string)  given each defect in a call, with its traceback

---@class lookout.GhTimeouts
---@field gh_ms integer      a read, a reply, a resolve
---@field submit_ms integer  a review submission (FR-057)

---The op of each call but the thread mutations' (gh_mutation.THREAD): its GraphQL operationName, else the
---name its error and log entry carry.
local OP = {
  viewer = "LookoutViewer",
  open_prs = "LookoutOpenPrs",
  pr = "LookoutPrDetail",
  threads = "LookoutReviewThreads",
  my_reviews = "LookoutMyReviews",
  commit_prs = "LookoutCommitPrs",
  submit = "LookoutAddPullRequestReview",
  auth_status = "auth_status",
  fork_parent = "fork_parent",
  rate_limit = "rate_limit",
  version = "version",
}

local at, is_name, is_integer, clean = gh_json.at, gh_json.is_name, number.is_integer, text.clean

---core/gh_mutation, loaded on first use: it builds the mutations and classifies how they ended.
local function mutations()
  return require("lookout.core.gh_mutation")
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

-- Shell ------------------------------------------------------------------------------------------------

---The log of the health check's reads: no Session, so none to write to. Its report names the defect.
local function unlogged() end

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
  assert(type(binding.log) == "function", "gh.new: binding.log must be a function")
  check_run("gh.new", binding.cwd, timeouts, { "gh_ms", "submit_ms" })
end

---Inside a flow: one gh run in `cwd`, and whether gh ran at all: then it may have acted, even when the
---answer is an err.
---@param cwd string
---@param op string
---@param argv string[]
---@param stdin string?
---@param ms integer
---@return lookout.Result r  Result<ProcessOutput>
---@return boolean ran
local function run(cwd, op, argv, stdin, ms)
  local gh_ran
  local r = async.await(function(cb)
    process.run({ exe = "gh", argv = argv, cwd = cwd, stdin = stdin, timeout_ms = ms, op = op }, function(answer, ran)
      gh_ran = ran
      cb(answer)
    end)
  end)
  return r, gh_ran
end

---The reads every gh call about `host` shares, run in `cwd` under `gh_ms`: classifying a failed run
---(`failed`, or `completed` for one already classified), a read armed with gh_ms (`read`), and the account
---gh is logged in to (`auth_status`). A GhPort's binding and the health check's auth_status_for, which
---needs no repository, both build on it.
---@param cwd string
---@param host string
---@param gh_ms integer
local function reader(cwd, host, gh_ms)
  ---Inside a flow: the error a classified failure is; a rate limit with its reset time, read from
  ---`gh api rate_limit`.
  ---@param f lookout.GhFailure
  ---@return lookout.Err
  local function completed(f)
    if f.kind == "error" then
      return result.err(f.error)
    end
    local r = run(cwd, OP.rate_limit, { "api", "rate_limit", "--hostname", host }, nil, gh_ms)
    if not r.ok then
      return r
    elseif r.value.timed_out then
      return timed_out(OP.rate_limit, gh_ms)
    elseif r.value.code ~= 0 then
      local again = gh_run.failure(r.value, { op = OP.rate_limit, host = host })
      return again.kind == "error" and result.err(again.error) or fetch_failed(OP.rate_limit, "reading the rate limit was rate limited")
    end
    local limit = gh_run.rate_limit(r.value.stdout) -- ok(the rate_limited error it completes)
    return limit.ok and result.err(limit.value) or limit
  end

  ---Inside a flow: the error a run that exited non-zero ended with.
  ---@param out lookout.ProcessOutput
  ---@param ctx lookout.GhReadContext
  ---@return lookout.Err
  local function failed(out, ctx)
    return completed(gh_run.failure(out, ctx))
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
    local login = gh_run.logged_in_as(r.value.stdout .. "\n" .. r.value.stderr, host)
    return login and result.ok({ host = host, login = login }) or fetch_failed(OP.auth_status, "gh auth status names no account it can read for " .. host)
  end

  return { completed = completed, failed = failed, read = read, auth_status = auth_status }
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
  async.effect(OP.version, function()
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
  end, cb, { log = unlogged })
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
  async.effect(OP.auth_status, reader(cwd, host, timeouts.gh_ms).auth_status, cb, { log = unlogged })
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
  local completed, failed, read, auth_status = reads.completed, reads.failed, reads.read, reads.auth_status

  ---Runs `fn` as the flow of the port's call `op`, answering `cb` with what it returns.
  ---@generic T
  ---@param op string
  ---@param fn fun(): lookout.Result<T>
  ---@param cb lookout.Callback<T>
  local function flow(op, fn, cb)
    async.effect(op, fn, cb, { log = binding.log })
  end

  ---`fn` as a port call, for async.all.
  ---@generic T
  ---@param op string
  ---@param fn fun(): lookout.Result<T>
  ---@return fun(cb: lookout.Callback<T>)
  local function started(op, fn)
    return function(cb)
      flow(op, fn, cb)
    end
  end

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

  ---Inside a flow: a reply or resolve mutation, armed with gh_ms, answered as gh_mutation.thread_outcome
  ---decides. Once gh ran GitHub may have done it, so output process could not keep and a defect while the
  ---answer is read (logged and surfaced) are unknown outcomes too. Reading a rate limit's reset time is outside that
  ---guard: GitHub is then known not to have done it.
  ---@param m lookout.gh.ThreadMutation
  ---@param req lookout.GhRequest
  ---@return lookout.Result
  local function thread_mutation(m, req)
    local gm = mutations()
    local r, ran = run(binding.cwd, m.op, req.argv, req.stdin, timeouts.gh_ms)
    if not r.ok then
      return ran and result.err(gm.unknown(m, r.error.detail)) or r
    end
    local good, outcome = xpcall(function()
      return gm.thread_outcome(m, r.value, { host = host, timeout_ms = timeouts.gh_ms })
    end, function(raised)
      local defect = tostring(raised)
      async.report(binding.log, debug.traceback(defect, 2))
      return vim.split(defect, "\n", { plain = true })[1]
    end)
    if not good then
      return result.err(gm.unknown(m, outcome))
    elseif outcome.kind == "answered" then
      return result.ok(outcome.value)
    elseif outcome.kind == "not_done" then
      return completed(outcome.failure)
    end
    return result.err(outcome.error)
  end

  ---@type lookout.GhPort
  local port = {}

  function port.viewer(cb)
    flow(OP.viewer, function()
      return query(OP.viewer, gh_query.viewer(host), gh_parse.viewer)
    end, cb)
  end

  function port.auth_status(cb)
    flow(OP.auth_status, auth_status, cb)
  end

  function port.fork_parent(cb)
    flow(OP.fork_parent, function()
      local slug = ("%s/%s/%s"):format(host, repo.owner, repo.name)
      local r = read(OP.fork_parent, { "repo", "view", slug, "--json", "parent" })
      return r.ok and gh_parse.fork_parent(r.value.stdout) or r
    end, cb)
  end

  function port.open_prs(max_prs, cb)
    assert(is_integer(max_prs) and max_prs >= 1, "gh.open_prs: max_prs must be a positive integer")
    flow(OP.open_prs, function()
      local function stdout_of(after)
        return function()
          return query(OP.open_prs, gh_query.open_prs(repo, after), result.ok)
        end
      end
      local auth, first = unpack(async.all({ started(OP.auth_status, auth_status), started(OP.open_prs, stdout_of(nil)) }))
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
    end, cb)
  end

  function port.pr(number, cb)
    flow(OP.pr, function()
      return parsed(OP.pr, query(OP.pr, gh_query.pr_detail(repo, number), function(stdout)
        return gh_parse.pr_detail(stdout, number)
      end, number))
    end, cb)
  end

  function port.threads(number, cb)
    flow(OP.threads, function()
      local function page(after)
        return parsed(OP.threads, query(OP.threads, gh_query.threads(repo, number, after), gh_parse.threads_page, number))
      end
      local pages = paged(OP.threads, page(nil), page, function()
        return false
      end)
      if not pages.ok then
        return pages
      end
      local threads, unread = {}, 0
      for _, p in ipairs(pages.value) do
        vim.list_extend(threads, p.threads)
        unread = unread + p.unread
      end
      return result.ok({ threads = threads, unread = unread })
    end, cb)
  end

  function port.my_reviews(number, login, cb)
    flow(OP.my_reviews, function()
      return parsed(OP.my_reviews, query(OP.my_reviews, gh_query.my_reviews(repo, number, login), function(stdout)
        return gh_parse.my_reviews(stdout, login)
      end, number))
    end, cb)
  end

  function port.commit_prs(sha, cb)
    flow(OP.commit_prs, function()
      return parsed(OP.commit_prs, query(OP.commit_prs, gh_query.commit_prs(repo, sha), gh_parse.commit_prs))
    end, cb)
  end

  function port.reply(thread_id, body, cb)
    local gm = mutations()
    local m, req = gm.THREAD.reply, gm.reply(host, thread_id, body)
    flow(m.op, function()
      return thread_mutation(m, req)
    end, cb)
  end

  function port.set_resolved(thread_id, resolved, cb)
    local gm = mutations()
    local req = gm.set_resolved(host, thread_id, resolved) -- raises unless `resolved` is a boolean
    local m = resolved and gm.THREAD.resolve or gm.THREAD.unresolve
    flow(m.op, function()
      return thread_mutation(m, req)
    end, cb)
  end

  function port.submit_review(plan, cb)
    local gm = mutations()
    local req = gm.submit_review(host, plan)
    flow(OP.submit, function()
      local r = run(binding.cwd, OP.submit, req.argv, req.stdin, timeouts.submit_ms)
      if not r.ok then
        return r
      end
      local ending = gm.ending(r.value)
      if ending.kind == "refused" then
        return gm.rejection(ending.errors, plan)
      elseif ending.kind == "rate_limited" or ending.kind == "failed" then
        return failed(ending.out, { op = OP.submit, host = host })
      elseif ending.kind == "answered" then
        local review = gm.posted_review(at(ending.decoded, "data", "addPullRequestReview", "pullRequestReview"), plan)
        if review then
          return result.ok(review)
        end
      end
      return result.err({ kind = "submit_unknown", pr = plan.pr, cause = gm.no_outcome(ending, timeouts.submit_ms) })
    end, cb)
  end

  return port
end

return M
