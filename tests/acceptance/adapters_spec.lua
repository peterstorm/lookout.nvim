-- CT-16: adapter timeouts and non-blocking calls (NFR-022, NFR-001), judged in CT-15's world below
-- `setup` (AD-15, AD-16). Each testcase builds the Session as `setup` will:
--
--   Session.for_dir(root, ports.session_ports(config), cb)    -- the real GitPort and GhPort
--
-- over real git behind the logging shim (tests/support/bin/git), the stand-in gh (tests/support/bin/gh)
-- and the event loop (vim.wait). There are no fake ports. Timeouts are configured in hundreds of
-- milliseconds and the stand-in delays are at most 1,500 ms, so no case waits out a real default: the
-- defaults are read from the ring log's `timeout_ms` (AD-12).
--
-- The world (one template, copied per testcase):
--   * work: main holds src/app.lua. Its remote `origin` is GitHub's https URL for lookout/adapters,
--     and the repository config sends git there through `url.<bare origin>.insteadOf`. lookout
--     identifies the GitHub repository from the remote's configured URL, while git reaches the local
--     bare origin.
--   * origin (bare, uploadpack.allowAnySHA1InWant): PR #7's head commit, changing src/app.lua, at
--     refs/pull/7/head. The working repository lacks that commit until lookout fetches it.
--   * stand-in gh: the open-PR index is the GraphQL operation `LookoutOpenPrs` (types/overlay; page
--     cursor variable `after`) in GitHub's shape, one page holding PR #7. `auth status` and
--     `repo view` get the stand-in's defaults (logged in, no fork parent).
--
-- The surface these cases call, beyond the plan's interfaces:
--   * `ports.session_ports(config).log.entries()` lists the ring log's entries, oldest first
--     (core/log's LogEntry: op, argv_summary, ms, timeout_ms, outcome, error_kind?).
--   * `objects:reads(need).show(rev, path, cb)` uses GitPort's signature, with the callback last.
--   * `HunkCache.new(session):hunks(pr, path, cb)` takes PR #7's lookout.PrSummary from the Session's
--     index, as Overlay hands it (CT-15).
-- Every call answers its callback once with a lookout.Result.

local world = require("support.world")
local gh = require("support.gh")

local PR = 7
local FILE = "src/app.lua"
local SLUG = "lookout/adapters"
local GITHUB_URL = ("https://github.com/%s.git"):format(SLUG)
local INDEX_OP = "LookoutOpenPrs"

local DELAY_MS = 1000 -- the stand-in's or the shim's delay in the non-blocking cases
-- NFR-001: a call returns within RETURN_MS, and the repeating TICK_MS timer never goes GAP_MS without
-- firing while it is in flight (both scaled for a loaded host, capped below DELAY_MS: support/budget.lua;
-- 50 ms and 100 ms on an idle editor, the bounds the testcase titles name)
local LIMITS = require("support.budget").nfr001(DELAY_MS)
local RETURN_MS, GAP_MS = LIMITS.return_ms, LIMITS.gap_ms
local TICK_MS = 10
local SETTLE_MS = 250 -- after the first answer: long enough for a second one to arrive

-- The world -------------------------------------------------------------------------------------------

local function numbered(n, tag)
  local out = {}
  for i = 1, n do
    out[i] = ("local %s%02d = %d"):format(tag, i, i)
  end
  return out
end

local BASE_LINES = numbered(40, "v")
local BASE_TEXT = table.concat(BASE_LINES, "\n") .. "\n"
local PR_TEXT = (function()
  local out = {}
  for i, line in ipairs(BASE_LINES) do
    out[#out + 1] = (i >= 10 and i <= 12) and (line .. " -- tuned by #7") or line
    if i == 12 then
      out[#out + 1] = "local timeout_ms = 300"
    end
  end
  return table.concat(out, "\n") .. "\n"
end)()

local function build(r)
  r:commit({ [FILE] = BASE_TEXT }, "add the app")
  r:push("main")
  r:git({ "remote", "set-url", "origin", GITHUB_URL })
  r:git({ "config", ("url.%s.insteadOf"):format(r.origin), GITHUB_URL })
  r:pr_head(PR, { files = { [FILE] = PR_TEXT }, message = "tune the timeouts", branch = "feature/timeouts" })
end

---The open-PR index page answering `LookoutOpenPrs`: PR #7 at `head` on main.
local function index_page(head, base)
  local node = {
    number = PR,
    title = "Tune the timeouts",
    url = ("https://github.com/%s/pull/%d"):format(SLUG, PR),
    author = { login = "alice" },
    isDraft = false,
    isCrossRepository = false,
    headRefName = "feature/timeouts",
    headRefOid = head,
    baseRefName = "main",
    baseRefOid = base,
    updatedAt = "2026-12-12T10:00:00Z",
    viewerDidAuthor = false,
    viewerLatestReviewRequest = vim.NIL,
    files = {
      totalCount = 1,
      pageInfo = { hasNextPage = false, endCursor = vim.NIL },
      nodes = { { path = FILE, additions = 4, deletions = 3, changeType = "MODIFIED" } },
    },
  }
  return {
    data = {
      repository = {
        pullRequests = {
          totalCount = 1,
          pageInfo = { hasNextPage = false, endCursor = vim.NIL },
          nodes = { node },
        },
      },
    },
  }
end

---Waits on the event loop until `pred` holds (support.driver: bounded, failing the testcase naming `what`).
local wait_for = require("support.driver").wait_for

---A Config from `config.parse`, with `timeouts` (partial) over the defaults; nil: `parse({})`.
local function config_with(timeouts)
  local parsed = require("lookout.core.config").parse(timeouts and { timeouts = timeouts } or {})
  truthy(type(parsed) == "table" and parsed.ok == true, "config.parse refused: " .. vim.inspect(parsed))
  return parsed.value
end

---@class ct16.World
---@field repo lookout.test.Repo
---@field ports table     the SessionPorts the Session was built with
---@field session table   from Session.for_dir
---@field head string     PR #7's head (in the origin only until lookout fetches it)
---@field base string     main

---A fresh copy of the world, a stand-in gh scenario (the index delayed `index_delay_ms`), a fresh shim
---log and a Session built through `ports.session_ports` and `Session.for_dir`, its facts loaded.
---@param timeouts table?  config `timeouts`, over the defaults
---@param index_delay_ms integer?
---@return ct16.World
local function new_world(timeouts, index_delay_ms)
  local r = world.template("ct16", build)
  local head = vim.trim(r:origin_git({ "rev-parse", ("refs/pull/%d/head"):format(PR) }))
  local base = r:rev("main")
  gh.scenario({
    responses = { [INDEX_OP] = { stdout = index_page(head, base), delay_ms = index_delay_ms, repeats = true } },
  })
  world.git_log()
  local ports = require("lookout.shell.ports")
  local Session = require("lookout.orchestrator.session")
  local session_ports = ports.session_ports(config_with(timeouts))
  local opened
  local session = Session.for_dir(r.dir, session_ports, function(res)
    opened = res
  end)
  wait_for("Session.for_dir's answer", function()
    return opened ~= nil
  end, world.WAIT_MS)
  truthy(type(opened) == "table" and opened.ok == true, "Session.for_dir answered " .. vim.inspect(opened))
  truthy(session, "Session.for_dir returned no Session")
  return { repo = r, ports = session_ports, session = session, head = head, base = base }
end

-- Observing a call ----------------------------------------------------------------------------------

---@class ct16.Observation
---@field returned_ms number        how long the call took to return
---@field answered_ms number?       from just before the call to its first answer (nil: none within the cap)
---@field answers { result: any, fast: boolean }[]   every answer, through SETTLE_MS after the first
---@field max_gap_ms number         the longest the 10 ms timer went without firing until the first answer

---Runs `call(cb)` with a 10 ms repeating timer going, and waits up to `cap_ms` for the first answer,
---then SETTLE_MS more for a second one.
---@param call fun(cb: fun(res: any))
---@param cap_ms integer
---@return ct16.Observation
local function observe(call, cap_ms)
  local ticks, answers = {}, {}
  local timer = assert(vim.uv.new_timer())
  local t0 = vim.uv.hrtime()
  timer:start(TICK_MS, TICK_MS, function()
    ticks[#ticks + 1] = vim.uv.hrtime()
  end)
  local called, call_error = pcall(call, function(res)
    answers[#answers + 1] = { result = res, fast = vim.in_fast_event(), at = vim.uv.hrtime() }
  end)
  local returned = vim.uv.hrtime()
  if not called then
    timer:stop()
    timer:close()
    error(call_error, 0)
  end
  local answered = vim.wait(cap_ms, function()
    return #answers > 0
  end, 5)
  local until_ns = answered and answers[1].at or vim.uv.hrtime()
  vim.wait(SETTLE_MS, function()
    return false
  end, 5)
  timer:stop()
  timer:close()
  local gap, last = 0, t0
  for _, t in ipairs(ticks) do
    if t > until_ns then
      break
    end
    gap = math.max(gap, t - last)
    last = t
  end
  gap = math.max(gap, until_ns - last)
  return {
    returned_ms = (returned - t0) / 1e6,
    answered_ms = answered and (until_ns - t0) / 1e6 or nil,
    answers = vim.tbl_map(function(a)
      return { result = a.result, fast = a.fast }
    end, answers),
    max_gap_ms = gap / 1e6,
  }
end

---The one answer of an observed call.
---@param o ct16.Observation
---@param what string
---@param cap_ms integer
local function only_answer(o, what, cap_ms)
  truthy(o.answered_ms ~= nil, ("%s did not answer within %d ms"):format(what, cap_ms))
  eq(1, #o.answers, what .. ": answers (each callback runs once)")
  return o.answers[1].result
end

local function assert_ok(res, what)
  truthy(type(res) == "table" and res.ok == true, what .. " answered " .. vim.inspect(res))
  return res.value
end

---`res` is a failure of `kind` (from `from`, when given) whose detail names the timeout.
local function assert_timed_out(res, kind, from, what)
  truthy(type(res) == "table" and res.ok == false and type(res.error) == "table", what .. " answered " .. vim.inspect(res))
  eq(kind, res.error.kind, what .. ": error kind")
  if from then
    eq(from, res.error.from, what .. ": from")
  end
  local detail = type(res.error.detail) == "string" and res.error.detail:lower() or ""
  truthy(detail:find("timed? ?out") ~= nil, what .. ": the error does not name the timeout: " .. vim.inspect(res.error))
end

---NFR-001: the call returned at once, the timer kept firing until it answered, and its callback ran
---once, outside a fast event.
local function assert_non_blocking(o, what, cap_ms)
  only_answer(o, what, cap_ms)
  truthy(o.returned_ms <= RETURN_MS, ("%s took %.1f ms to return (at most %d)"):format(what, o.returned_ms, RETURN_MS))
  truthy(o.max_gap_ms <= GAP_MS, ("the %d ms timer went %.1f ms without firing while %s was in flight (at most %d)"):format(TICK_MS, o.max_gap_ms, what, GAP_MS))
  eq(false, o.answers[1].fast, what .. "'s callback ran inside a fast event")
  truthy(o.answered_ms >= DELAY_MS, ("%s answered after %.1f ms: it never waited on the %d ms delayed process"):format(what, o.answered_ms, DELAY_MS))
end

-- Calls -------------------------------------------------------------------------------------------------

local function refresh(w)
  return function(cb)
    w.session:refresh("manual", cb)
  end
end

local function fetch_pr(w)
  return function(cb)
    w.session:objects():fetch_pr(PR, { head = w.head, base = w.base }, cb)
  end
end

local function show_at_head(w)
  return function(cb)
    local need = require("lookout.core.object_need")
    w.session:objects():reads(need.pr(PR)).show(w.head, FILE, cb)
  end
end

---PR #7's lookout.PrSummary in the Session's index (what Overlay hands hunk_cache:hunks).
---@return lookout.PrSummary
local function summary(w)
  local state = w.session:index_state()
  for _, pr in ipairs(state.index and state.index.prs or {}) do
    if pr.number == PR then
      return pr
    end
  end
  error(("PR %d is not in the Session's index (%s)"):format(PR, tostring(state.kind)), 2)
end

local function hunks(w)
  local pr = summary(w)
  return function(cb)
    local HunkCache = require("lookout.orchestrator.hunk_cache")
    HunkCache.new(w.session):hunks(pr, FILE, cb)
  end
end

---A call that must succeed before the case under test (undelayed).
local function settled(call, what)
  local o = observe(call, world.WAIT_MS)
  return assert_ok(only_answer(o, what, world.WAIT_MS), what)
end

-- The ring log -----------------------------------------------------------------------------------------

---The ring log's entries, oldest first.
local function log_entries(w)
  return w.ports.log.entries()
end

---Every process lookout ran was logged armed with its kind's timeout: each gh call with `want.gh`,
---each `git fetch` with `want.fetch`, each other git call with `want.git`, and each kind ran at least once.
---@param w ct16.World
---@param want { gh: integer, fetch: integer, git: integer }
local function assert_armed(w, want)
  local entries = {}
  vim.wait(world.WAIT_MS, function() -- until every process that ran has its entry
    entries = log_entries(w)
    return #entries == #gh.calls() + #world.git_calls()
  end, 5)
  local ran = { gh = #gh.calls(), fetch = #world.git_calls("fetch") }
  ran.git = #world.git_calls() - ran.fetch
  local described = vim.tbl_map(function(e)
    return ("%s %s timeout_ms=%s"):format(e.op, e.argv_summary, tostring(e.timeout_ms))
  end, entries)
  local context = ("runs: %s\nlog:\n  %s"):format(vim.inspect(ran), table.concat(described, "\n  "))
  truthy(ran.gh > 0 and ran.fetch > 0 and ran.git > 0, "each kind runs at least once; " .. context)
  local per_timeout = {}
  for _, e in ipairs(entries) do
    per_timeout[e.timeout_ms] = (per_timeout[e.timeout_ms] or 0) + 1
  end
  eq({ [want.gh] = ran.gh, [want.fetch] = ran.fetch, [want.git] = ran.git }, per_timeout, "logged runs per armed timeout_ms; " .. context)
end

---One manual refresh answering ok, and its changed-head fetch done: PR #7 is indexed and its head is local.
local function refreshed(w)
  settled(refresh(w), "session:refresh(\"manual\")")
  wait_for("the refresh's changed-head fetch", function()
    return #world.git_calls("fetch") > 0
  end, world.WAIT_MS)
end

---One manual refresh (its changed-head fetch included) and one object read, each answering ok.
local function refresh_fetch_and_read(w)
  refreshed(w)
  settled(show_at_head(w), "objects:reads(need.pr(7)).show")
end

---FR-074 under NFR-022: with the shim delaying `delays` past `git_ms`, `call` answers once with
---local_failed naming the timeout within git_ms + 400 ms, and runs no git fetch: a timeout is not a
---missing object.
---@param w ct16.World
---@param git_ms integer   the configured local git timeout
---@param delays table<string, integer>
---@param call fun(cb: fun(res: any))
---@param what string
local function assert_local_timeout_without_refetch(w, git_ms, delays, call, what)
  world.git_log()
  world.slow_git(delays)
  local cap = git_ms + 500
  local o = observe(call, cap)
  local res = only_answer(o, what, cap)
  assert_timed_out(res, "local_failed", nil, what)
  truthy(o.answered_ms <= git_ms + 400, ("%s answered after %.1f ms (at most %d)"):format(what, o.answered_ms, git_ms + 400))
  vim.wait(SETTLE_MS, function() -- a refetch, if one starts, shows up here
    return #world.git_calls("fetch") > 0
  end, 5)
  eq({}, world.git_calls("fetch"), "git fetch calls after the timed-out " .. what)
end

-- Testcases ---------------------------------------------------------------------------------------------

describe("CT-16 adapter timeouts", function()
  it("FR-103: NFR-022 with config.parse({}), a manual refresh, its changed-head fetch and an object read are armed with 30000 ms (gh), 120000 ms (git fetch) and 10000 ms (local git), as the ring log records", function()
    local w = new_world(nil)
    refresh_fetch_and_read(w)
    assert_armed(w, { gh = 30000, fetch = 120000, git = 10000 })
  end)

  it("FR-103: NFR-022 with timeouts = { gh_ms = 1234, fetch_ms = 2345, git_ms = 3456 }, the same calls are armed with those values, as the ring log records", function()
    local w = new_world({ gh_ms = 1234, fetch_ms = 2345, git_ms = 3456 })
    refresh_fetch_and_read(w)
    assert_armed(w, { gh = 1234, fetch = 2345, git = 3456 })
  end)

  it("FR-103: NFR-022 with gh_ms = 300 and the index answer delayed 1500 ms, session:refresh(\"manual\") answers once with fetch_failed from github naming the timeout within 700 ms, and LC-2 is failing", function()
    local gh_ms = 300
    local w = new_world({ gh_ms = gh_ms }, 1500)
    local cap = gh_ms + 500
    local o = observe(refresh(w), cap)
    local res = only_answer(o, "session:refresh(\"manual\")", cap)
    assert_timed_out(res, "fetch_failed", "github", "session:refresh(\"manual\")")
    truthy(o.answered_ms <= 700, ("session:refresh answered after %.1f ms (at most 700)"):format(o.answered_ms))
    local state = w.session:index_state()
    eq("failing", state.kind, "LC-2 state")
    eq("fetch_failed", state.error and state.error.kind, "LC-2 state's error")
  end)

  it("FR-103: NFR-022 with fetch_ms = 400 and the shim delaying fetch 1500 ms, objects:fetch_pr answers once with fetch_failed from remote naming the timeout within 800 ms", function()
    local fetch_ms = 400
    local w = new_world({ fetch_ms = fetch_ms })
    world.slow_git({ fetch = 1500 })
    local cap = fetch_ms + 500
    local o = observe(fetch_pr(w), cap)
    local res = only_answer(o, "objects:fetch_pr", cap)
    assert_timed_out(res, "fetch_failed", "remote", "objects:fetch_pr")
    truthy(o.answered_ms <= 800, ("objects:fetch_pr answered after %.1f ms (at most 800)"):format(o.answered_ms))
  end)

  it("FR-074: NFR-022 with git_ms = 200 and the shim delaying show 1000 ms, objects:reads(need.pr(n)).show answers once with local_failed naming the timeout within 600 ms, and runs no git fetch: a timeout is not a missing object", function()
    local git_ms = 200
    local w = new_world({ git_ms = git_ms })
    settled(fetch_pr(w), "objects:fetch_pr")
    assert_local_timeout_without_refetch(w, git_ms, { show = 1000 }, show_at_head(w), "objects:reads(need.pr(7)).show")
  end)

  it("FR-074: NFR-022 with git_ms = 200 and the shim delaying diff 1000 ms, hunk_cache:hunks answers once with local_failed naming the timeout within 600 ms, and runs no git fetch: a timeout is not a missing object", function()
    local git_ms = 200
    local w = new_world({ git_ms = git_ms })
    refreshed(w)
    assert_local_timeout_without_refetch(w, git_ms, { diff = 1000 }, hunks(w), "hunk_cache:hunks")
  end)

  it("FR-074: NFR-022 with git_ms = 200 and the shim delaying merge-base 1000 ms, hunk_cache:hunks answers once with local_failed naming the timeout within 600 ms, and runs no git fetch: a timeout is not a missing object", function()
    local git_ms = 200
    local w = new_world({ git_ms = git_ms })
    refreshed(w)
    assert_local_timeout_without_refetch(w, git_ms, { ["merge-base"] = 1000 }, hunks(w), "hunk_cache:hunks")
  end)
end)

describe("CT-16 non-blocking calls", function()
  it("FR-103: NFR-001 with the stand-in gh delaying the index 1000 ms, session:refresh(\"manual\") returns within the NFR-001 return bound (50 ms on an idle editor), a 10 ms timer fires with no gap over the NFR-001 gap bound (100 ms on an idle editor) while it waits, and its callback runs once outside a fast event", function()
    local w = new_world(nil, DELAY_MS)
    local cap = DELAY_MS + world.WAIT_MS
    local o = observe(refresh(w), cap)
    assert_non_blocking(o, "session:refresh(\"manual\")", cap)
    assert_ok(o.answers[1].result, "session:refresh(\"manual\")")
  end)

  it("FR-103: NFR-001 with the shim delaying fetch 1000 ms, objects:fetch_pr returns within the NFR-001 return bound (50 ms on an idle editor), a 10 ms timer fires with no gap over the NFR-001 gap bound (100 ms on an idle editor) while it waits, and its callback runs once outside a fast event", function()
    local w = new_world(nil)
    world.slow_git({ fetch = DELAY_MS })
    local cap = DELAY_MS + world.WAIT_MS
    local o = observe(fetch_pr(w), cap)
    assert_non_blocking(o, "objects:fetch_pr", cap)
    assert_ok(o.answers[1].result, "objects:fetch_pr")
  end)

  it("FR-074: NFR-001 with the shim delaying show 1000 ms, objects:reads(need.pr(n)).show returns within the NFR-001 return bound (50 ms on an idle editor), a 10 ms timer fires with no gap over the NFR-001 gap bound (100 ms on an idle editor) while it waits, and its callback runs once outside a fast event", function()
    local w = new_world(nil)
    settled(fetch_pr(w), "objects:fetch_pr")
    world.slow_git({ show = DELAY_MS })
    local cap = DELAY_MS + world.WAIT_MS
    local o = observe(show_at_head(w), cap)
    assert_non_blocking(o, "objects:reads(need.pr(7)).show", cap)
    assert_ok(o.answers[1].result, "objects:reads(need.pr(7)).show")
  end)

  it("FR-074: NFR-001 with the shim delaying merge-base, diff and show 1000 ms, hunk_cache:hunks returns within the NFR-001 return bound (50 ms on an idle editor), a 10 ms timer fires with no gap over the NFR-001 gap bound (100 ms on an idle editor) while it waits, and its callback runs once outside a fast event", function()
    local w = new_world(nil)
    refreshed(w)
    world.slow_git({ ["merge-base"] = DELAY_MS, diff = DELAY_MS, show = DELAY_MS })
    local cap = 3 * DELAY_MS + world.WAIT_MS
    local o = observe(hunks(w), cap)
    assert_non_blocking(o, "hunk_cache:hunks", cap)
    assert_ok(o.answers[1].result, "hunk_cache:hunks")
  end)
end)
