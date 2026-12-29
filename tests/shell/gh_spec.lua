-- shell/gh: the GhPort adapter (AD-8, AD-13, NFR-022, FR-071), the anti-corruption layer between gh and
-- lookout, judged over the stand-in gh (tests/support/bin/gh, first on PATH through support.world) and
-- the real event loop. A case of the port builds it with `gh.new({ cwd, repo, on_dropped, log }, timeouts)`;
-- one of version or auth_status_for, which need no repository, calls the module. A case points the
-- stand-in at a scenario and reads the stand-in's call log: what argv and stdin gh was given, and which
-- variables each GraphQL call carried.
--
-- Laws judged here:
--   * every GraphQL call is `gh api graphql --hostname <host> --input -` with the body on stdin, and no
--     value travels in argv (-F, -f, --field, --raw-field);
--   * repository-scoped reads carry the bound repository's owner and name;
--   * reads, reply and resolve are armed with gh_ms (a timeout is fetch_failed{from = "github"} naming
--     it), submit_review with submit_ms (a timeout is submit_unknown{pr}: LC-1's lose);
--   * a failed run is classified: gh_missing, gh_unauthenticated{host}, rate_limited{reset_at} (its reset
--     read with `gh api rate_limit`), pr_not_found{number}, fetch_failed{from = "github"}; each ending
--     core/gh_mutation classifies a mutation's run into is answered as the port promises: refused is its
--     reply_refused or submit_rejected, a rate limit is completed with its reset time, a review that failed
--     without GitHub's `errors` is its classified cause and one otherwise unknown submit_unknown{pr}, and a
--     reply or resolve whose outcome is unknown says GitHub may have done it, gh's lost output included.
--     The classification itself (each ending, a rejection and its reasons, a posted review or comment, what a
--     reply or resolve answers, the account gh auth status names) is judged from plain answers in
--     tests/core/gh_mutation_spec.lua and tests/core/gh_parse_spec.lua (AD-2: replace, don't layer);
--   * every record gh_parse drops reaches the binding's on_dropped with its op, never a body;
--   * each method answers its callback exactly once, after returning (NFR-001);
--   * a defect raised in a flow is answered local_failed{op} once, then surfaced (FR-032): at once when it
--     is raised before gh runs. One raised once gh ran a reply or resolve is answered fetch_failed saying
--     GitHub may have done it, as any unknown outcome of theirs is. No gh can cause a defect, so it is
--     raised in place of a function the flow calls (support.patch).

local world = require("support.world")
local results = require("support.results")
local gh = require("support.gh")
local patch = require("support.patch")

local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local TIMEOUTS = { gh_ms = 4321, submit_ms = 5432 }
local SETTLE_MS = 40 -- after the first answer: long enough for a second one to arrive
local CURSOR_1 = "Y3Vyc29yOnYyOpK5MjAyNi0xMi0xMVQyMTowMzo0N1rOAAAAgw==" -- index_page_1's endCursor
local HEAD = "23889e29b8536efb736f5f379d085dbb9c8cc6ae"

local logged = {} ---@type string[]  what every port here logged since a defect case began

local function log(line)
  logged[#logged + 1] = line
end

---What the latest port reported to on_dropped: { op, dropped } per report, in order.
---@type { op: string, dropped: lookout.GhDropped[] }[]
local drops = {}

---A port over the stand-in, bound to REPO, in a fresh directory; its drops are collected in `drops`.
---@param timeouts table?
---@return lookout.GhPort
local function port(timeouts)
  drops = {}
  local function on_dropped(op, dropped)
    drops[#drops + 1] = { op = op, dropped = dropped }
  end
  return require("lookout.shell.gh").new({ cwd = world.tmpdir("gh"), repo = REPO, on_dropped = on_dropped, log = log }, timeouts or TIMEOUTS)
end

---Runs `fn` with gh off PATH and process and gh loaded afresh, restoring both however `fn` ends.
---@param fn fun()
local function without_gh(fn)
  local function fresh()
    package.loaded["lookout.shell.process"] = nil
    package.loaded["lookout.shell.gh"] = nil
  end
  require("support.fake_git").with_env({ PATH = world.tmpdir("empty") }, function()
    fresh()
    patch.restoring(fresh, fn)
  end)
end

---Starts one port call and answers its single Result: the call must return before it answers, and
---answer exactly once.
---@param start fun(cb: fun(r: lookout.Result))
---@param ms integer?
---@return lookout.Result
local function answer(start, ms)
  local answers = {}
  start(function(r)
    answers[#answers + 1] = r
  end)
  eq(0, #answers, "answered before returning")
  vim.wait(ms or world.WAIT_MS, function()
    return #answers > 0
  end, 5)
  truthy(#answers > 0, "no answer")
  vim.wait(SETTLE_MS, function()
    return false
  end, 5)
  eq(1, #answers, "answered more than once")
  return answers[1]
end

local value_of, error_of = results.value_of, results.error_of

---A fresh port's open_prs(max) answer (default max 5).
---@param max integer?
---@return lookout.Result
local function open_prs_answer(max)
  return answer(function(cb)
    port().open_prs(max or 5, cb)
  end)
end

---A fresh port's answer to a reply of `body` (default "hi") on thread PRRT_open.
---@param body string?
---@return lookout.Result
local function reply_answer(body)
  return answer(function(cb)
    port().reply("PRRT_open", body or "hi", cb)
  end)
end

local calls_of = gh.calls_of

---Every logged call passes no value as a field, and every GraphQL call reads its body from stdin on the
---bound host.
local function assert_argv_clean()
  for _, c in ipairs(gh.calls()) do
    for _, a in ipairs(c.argv) do
      truthy(not vim.tbl_contains({ "-F", "-f", "--field", "--raw-field" }, a), "a value passed as a field: " .. table.concat(c.argv, " "))
    end
    if c.argv[1] == "api" and vim.tbl_contains(c.argv, "graphql") then
      eq({ "api", "graphql", "--hostname", "github.com", "--input", "-" }, c.argv)
    end
  end
end

local viewer_answer = gh.viewer

---The timeouts each logged run of process was armed with, by op.
local function armed()
  local out = {}
  for _, e in ipairs(require("lookout.shell.process").entries()) do
    out[e.op] = e.timeout_ms
  end
  return out
end

-- The viewer, auth and the fork parent ------------------------------------------------------------------------

describe("shell/gh viewer, auth_status and fork_parent", function()
  it("viewer answers the login through api graphql --input -, armed with gh_ms", function()
    gh.scenario({ responses = { LookoutViewer = viewer_answer("octocat") } })
    eq("octocat", value_of(answer(port().viewer)))
    local call = calls_of("LookoutViewer")[1]
    eq("LookoutViewer", vim.json.decode(call.stdin).operationName)
    assert_argv_clean()
    eq(TIMEOUTS.gh_ms, armed().LookoutViewer)
  end)

  it("auth_status asks gh auth status about the host and answers the account it reports, read from stdout and stderr", function()
    gh.scenario({ responses = {} }) -- the stand-in's default: logged in to github.com as octocat
    eq({ host = "github.com", login = "octocat" }, value_of(answer(port().auth_status)))
    eq({ "auth", "status", "--hostname", "github.com" }, calls_of("auth status")[1].argv)
    gh.scenario({ responses = { ["auth status"] = { stderr = "github.com\n  ✓ Logged in to github.com as hubot (oauth_token)\n" } } })
    eq({ host = "github.com", login = "hubot" }, value_of(answer(port().auth_status)))
  end)

  it("auth_status answers fetch_failed when gh's report names no account it can read, and gh_unauthenticated when logged out", function()
    gh.scenario({ responses = { ["auth status"] = { stdout = "github.com\n  - Git operations protocol: https\n" } } })
    local e = error_of(answer(port().auth_status))
    eq({ "fetch_failed", "github", "auth_status" }, { e.kind, e.from, e.op })
    truthy(e.detail:find("github.com", 1, true), e.detail)
    gh.scenario({ responses = { ["auth status"] = { exit = 1, stderr = "You are not logged into any GitHub hosts. To log in, run: gh auth login\n" } } })
    eq({ kind = "gh_unauthenticated", host = "github.com" }, error_of(answer(port().auth_status)))
  end)

  it("fork_parent asks gh about the bound repository: none when it is no fork, else its parent", function()
    gh.scenario({ responses = {} }) -- the stand-in's default: { "parent": null }
    local none = answer(port().fork_parent)
    truthy(none.ok and none.value == nil, vim.inspect(none))
    eq({ "repo", "view", "github.com/lookout/demo", "--json", "parent" }, calls_of("repo view")[1].argv)
    gh.scenario({ responses = { ["repo view"] = { stdout = { parent = { name = "demo", owner = { login = "upstream" } } } } } })
    eq({ owner = "upstream", name = "demo" }, value_of(answer(port().fork_parent)))
  end)

  it("a failed fork_parent read is fetch_failed from github with op fork_parent", function()
    gh.scenario({ responses = { ["repo view"] = { exit = 1, stderr = "HTTP 502: Bad Gateway (https://api.github.com/repos/lookout/demo)\n" } } })
    local e = error_of(answer(port().fork_parent))
    eq("fetch_failed", e.kind)
    eq("github", e.from)
    eq("fork_parent", e.op)
    truthy(e.detail:find("502", 1, true), e.detail)
  end)
end)

-- Reads ------------------------------------------------------------------------------------------------------------

describe("shell/gh reads", function()
  it("open_prs pages the index with the bound repository until it holds max_prs, reading the viewer for review requests", function()
    gh.scenario({
      responses = {
        LookoutOpenPrs = {
          { stdout = fixture("gh/index_page_1.json"), when = { after = vim.NIL }, repeats = true },
          { stdout = fixture("gh/index_page_2.json"), when = { after = CURSOR_1 }, repeats = true },
        },
      },
    })
    local index = value_of(open_prs_answer())
    eq(5, index.total_open)
    eq(5, index.shown)
    eq({ 142, 145, 131, 127, 119 }, vim.tbl_map(function(pr)
      return pr.number
    end, index.prs))
    local pages = calls_of("LookoutOpenPrs")
    eq(2, #pages)
    eq({ owner = "lookout", name = "demo" }, { owner = pages[1].variables.owner, name = pages[1].variables.name })
    eq(nil, pages[1].variables.after)
    eq(CURSOR_1, pages[2].variables.after)
    eq(1, #calls_of("auth status"))
    assert_argv_clean()
  end)

  it("open_prs takes the viewer's login from gh auth status, so a refresh runs only index queries", function()
    gh.scenario({
      responses = {
        ["auth status"] = { stdout = "github.com\n  ✓ Logged in to github.com account dana (keyring)\n  - Active account: true\n" },
        LookoutOpenPrs = { stdout = fixture("gh/index_page_1.json"), repeats = true },
      },
    })
    local index = value_of(answer(function(cb)
      port().open_prs(2, cb)
    end))
    eq({ 142, 145 }, { index.prs[1].number, index.prs[2].number })
    eq(true, index.prs[1].review_requested, "dana, the account gh is logged in to, is asked to review #142")
    eq(1, #calls_of("auth status"))
    eq({ "auth", "status", "--hostname", "github.com" }, calls_of("auth status")[1].argv)
    eq({}, calls_of("LookoutViewer"), "no LookoutViewer query")
    for _, c in ipairs(gh.calls()) do
      if c.argv[1] == "api" then
        eq("LookoutOpenPrs", c.key, "a GitHub API call other than an index query")
      end
    end
    eq(TIMEOUTS.gh_ms, armed().auth_status)
  end)

  it("open_prs answers an auth failure as auth_status does: gh_unauthenticated logged out, fetch_failed{op = auth_status} for no account", function()
    local index_page = { stdout = fixture("gh/index_page_2.json"), repeats = true }
    gh.scenario({
      responses = {
        ["auth status"] = { exit = 1, stderr = "You are not logged into any GitHub hosts. To log in, run: gh auth login\n" },
        LookoutOpenPrs = index_page,
      },
    })
    eq({ kind = "gh_unauthenticated", host = "github.com" }, error_of(open_prs_answer()))
    gh.scenario({ responses = { ["auth status"] = { stdout = "github.com\n  - Git operations protocol: https\n" }, LookoutOpenPrs = index_page } })
    local e = error_of(open_prs_answer())
    eq({ "fetch_failed", "github", "auth_status" }, { e.kind, e.from, e.op })
    eq({}, calls_of("LookoutViewer"), "no LookoutViewer query")
  end)

  it("FR-010: open_prs stops paging once it holds max_prs, keeping the most recently updated", function()
    gh.scenario({
      responses = {
        LookoutOpenPrs = { stdout = fixture("gh/index_page_1.json"), repeats = true },
      },
    })
    local index = value_of(answer(function(cb)
      port().open_prs(2, cb)
    end))
    eq({ prs = 2, shown = 2, total_open = 5 }, { prs = #index.prs, shown = index.shown, total_open = index.total_open })
    eq({ 142, 145 }, { index.prs[1].number, index.prs[2].number })
    eq(1, #calls_of("LookoutOpenPrs"))
  end)

  it("open_prs answers the auth read's failure and the index's failure", function()
    gh.scenario({ responses = { ["auth status"] = fixture("gh/errors.json").network, LookoutOpenPrs = { stdout = fixture("gh/index_page_2.json"), repeats = true } } })
    local e = error_of(open_prs_answer())
    eq({ "fetch_failed", "github", "auth_status" }, { e.kind, e.from, e.op })
    gh.scenario({ responses = { LookoutOpenPrs = fixture("gh/errors.json").server_error } })
    e = error_of(open_prs_answer())
    eq({ "fetch_failed", "github", "LookoutOpenPrs" }, { e.kind, e.from, e.op })
    truthy(e.detail:find("502", 1, true), e.detail)
  end)

  it("pr answers the PR's detail with its node id, the number in variables", function()
    gh.scenario({ responses = { LookoutPrDetail = { stdout = fixture("graphql/review/pr_detail.json") } } })
    local detail = value_of(answer(function(cb)
      port().pr(142, cb)
    end))
    eq("PR_kwDO142", detail.core.id)
    eq(142, detail.core.number)
    eq({ kind = "open" }, detail.state)
    local call = calls_of("LookoutPrDetail")[1]
    eq({ owner = "lookout", name = "demo", number = 142 }, call.variables)
    assert_argv_clean()
  end)

  it("pr answers pr_not_found for a number GitHub does not know", function()
    gh.scenario({ responses = { LookoutPrDetail = fixture("gh/errors.json").not_found } })
    eq({ kind = "pr_not_found", number = 999 }, error_of(answer(function(cb)
      port().pr(999, cb)
    end)))
  end)

  it("a failed pr or commit_prs read is fetch_failed from github naming its op", function()
    local errors = fixture("gh/errors.json")
    gh.scenario({ responses = { LookoutPrDetail = errors.server_error, LookoutCommitPrs = errors.server_error } })
    local e = error_of(answer(function(cb)
      port().pr(142, cb)
    end))
    eq({ "fetch_failed", "github", "LookoutPrDetail" }, { e.kind, e.from, e.op })
    truthy(e.detail:find("502", 1, true), e.detail)
    e = error_of(answer(function(cb)
      port().commit_prs(HEAD, cb)
    end))
    eq({ "fetch_failed", "github", "LookoutCommitPrs" }, { e.kind, e.from, e.op })
  end)

  it("my_reviews answers pr_not_found for a number GitHub does not know", function()
    gh.scenario({ responses = { LookoutMyReviews = fixture("gh/errors.json").not_found } })
    eq({ kind = "pr_not_found", number = 999 }, error_of(answer(function(cb)
      port().my_reviews(999, "bob", cb)
    end)))
  end)

  it("AD-8: every record gh_parse drops from a threads page reaches on_dropped with the op, and no body", function()
    local page = fixture("gh/threads.json")
    local nodes = page.data.repository.pullRequest.reviewThreads.nodes
    local reply_body = nodes[2].comments.nodes[2].body
    nodes[2].comments.nodes[2].createdAt = "not a time"
    nodes[3].path = 42
    gh.scenario({ responses = { LookoutReviewThreads = { stdout = page } } })
    local p = port()
    local read = value_of(answer(function(cb)
      p.threads(142, cb)
    end))
    eq({ 4, 1 }, { #read.threads, read.unread })
    eq(1, #drops)
    eq("LookoutReviewThreads", drops[1].op)
    eq({ { "comment", "PRRC_kwDOHx7Yk85u000004" }, { "thread", "PRRT_kwDOHx7Yk85a000003" } }, vim.tbl_map(function(d)
      return { d.record, d.id }
    end, drops[1].dropped))
    for _, d in ipairs(drops[1].dropped) do
      truthy(type(d.reason) == "string" and d.reason ~= "", vim.inspect(d))
      truthy(not d.reason:find(reply_body, 1, true), d.reason)
    end
  end)

  it("AD-8: a PR dropped from the index reaches on_dropped with op LookoutOpenPrs; a clean answer reports nothing", function()
    local page = fixture("gh/index_page_2.json")
    page.data.repository.pullRequests.nodes[1].number = "x"
    gh.scenario({ responses = { LookoutOpenPrs = { stdout = page, repeats = true } } })
    local p = port()
    value_of(answer(function(cb)
      p.open_prs(5, cb)
    end))
    eq({ "LookoutOpenPrs", 1, "pr" }, { drops[1].op, #drops[1].dropped, drops[1].dropped[1].record })
    gh.scenario({ responses = { LookoutPrDetail = { stdout = fixture("graphql/review/pr_detail.json") } } })
    p = port()
    value_of(answer(function(cb)
      p.pr(142, cb)
    end))
    eq(0, #drops)
  end)

  it("threads answers every thread across pages, oldest first, and how many could not be read", function()
    local page1, page2 = fixture("gh/threads.json"), fixture("gh/threads.json")
    local c1, c2 = page1.data.repository.pullRequest.reviewThreads, page2.data.repository.pullRequest.reviewThreads
    c1.nodes = { c1.nodes[1], c1.nodes[2], c1.nodes[3] }
    c1.pageInfo = { hasNextPage = true, endCursor = "T2" }
    c2.nodes = { c2.nodes[4], c2.nodes[5], vim.NIL }
    table.insert(c1.nodes, 1, vim.NIL)
    gh.scenario({
      responses = {
        LookoutReviewThreads = {
          { stdout = page1, when = { after = vim.NIL } },
          { stdout = page2, when = { after = "T2" } },
        },
      },
    })
    local read = value_of(answer(function(cb)
      port().threads(142, cb)
    end))
    eq(2, read.unread)
    eq({ "PRRT_kwDOHx7Yk85a000001", "PRRT_kwDOHx7Yk85a000002", "PRRT_kwDOHx7Yk85a000003", "PRRT_kwDOHx7Yk85a000004", "PRRT_kwDOHx7Yk85a000005" }, vim.tbl_map(function(t)
      return t.id
    end, read.threads))
    local calls = calls_of("LookoutReviewThreads")
    eq(2, #calls)
    eq(142, calls[1].variables.number)
    eq("T2", calls[2].variables.after)
  end)

  it("threads answers fetch_failed, never an endless read, when GitHub repeats a page's cursor", function()
    local page = fixture("gh/threads.json")
    page.data.repository.pullRequest.reviewThreads.pageInfo = { hasNextPage = true, endCursor = "SAME" }
    gh.scenario({ responses = { LookoutReviewThreads = { stdout = page, repeats = true } } })
    local e = error_of(answer(function(cb)
      port().threads(142, cb)
    end))
    eq({ "fetch_failed", "github", "LookoutReviewThreads" }, { e.kind, e.from, e.op })
    eq(2, #calls_of("LookoutReviewThreads"))
  end)

  it("my_reviews answers the login's reviews, the login in variables", function()
    gh.scenario({ responses = { LookoutMyReviews = { stdout = fixture("gh/my_reviews.json") } } })
    local reviews = value_of(answer(function(cb)
      port().my_reviews(142, "bob", cb)
    end))
    eq({ "PRR_kwDOHx7Yk86A000001", "PRR_kwDOHx7Yk86A000003", "PRR_kwDOHx7Yk86A000004" }, vim.tbl_map(function(r)
      return r.id
    end, reviews.reviews))
    local call = calls_of("LookoutMyReviews")[1]
    eq({ "bob", 142 }, { call.variables.login, call.variables.number })
  end)

  it("commit_prs answers the PRs GitHub associates with the commit, the oid in variables", function()
    local answer_body = fixture("graphql/history/commit_prs.json")
    gh.scenario({ responses = { LookoutCommitPrs = { stdout = answer_body } } })
    local prs = value_of(answer(function(cb)
      port().commit_prs(HEAD, cb)
    end))
    eq(#answer_body.data.repository.object.associatedPullRequests.nodes, #prs)
    eq(HEAD, calls_of("LookoutCommitPrs")[1].variables.oid)
  end)
end)

-- Failures ---------------------------------------------------------------------------------------------------------

describe("shell/gh failures", function()
  it("AD-13: a rate-limited read answers rate_limited with gh api rate_limit's GraphQL reset", function()
    local errors = fixture("gh/errors.json")
    gh.scenario({ responses = { LookoutViewer = errors.rate_limited_graphql, rate_limit = { stdout = errors.rate_limit } } })
    eq({ kind = "rate_limited", reset_at = 1797094200 }, error_of(answer(port().viewer)))
    eq({ "api", "rate_limit", "--hostname", "github.com" }, calls_of("rate_limit")[1].argv)
    eq(TIMEOUTS.gh_ms, armed().rate_limit)
  end)

  it("AD-13: REST's rate limit message is rate_limited too; a failed reset read is fetch_failed with op rate_limit", function()
    local errors = fixture("gh/errors.json")
    gh.scenario({ responses = { LookoutViewer = errors.rate_limited_rest, rate_limit = { stdout = errors.rate_limit } } })
    eq({ kind = "rate_limited", reset_at = 1797094200 }, error_of(answer(port().viewer)))
    gh.scenario({ responses = { LookoutViewer = errors.rate_limited_graphql, rate_limit = errors.server_error } })
    local e = error_of(answer(port().viewer))
    eq({ "fetch_failed", "github", "rate_limit" }, { e.kind, e.from, e.op })
  end)

  it("AD-13: a reset read that is itself rate limited is fetch_failed with op rate_limit, read once", function()
    local errors = fixture("gh/errors.json")
    gh.scenario({ responses = { LookoutViewer = errors.rate_limited_graphql, rate_limit = errors.rate_limited_rest } })
    local e = error_of(answer(port().viewer))
    eq({ "fetch_failed", "github", "rate_limit" }, { e.kind, e.from, e.op })
    truthy(e.detail:find("rate limited", 1, true), e.detail)
    eq(1, #calls_of("rate_limit"))
  end)

  it("gh logged out or a rejected token is gh_unauthenticated for the bound host", function()
    local errors = fixture("gh/errors.json")
    for _, name in ipairs({ "unauthenticated_no_token", "unauthenticated_bad_credentials" }) do
      gh.scenario({ responses = { LookoutViewer = errors[name] } })
      eq({ kind = "gh_unauthenticated", host = "github.com" }, error_of(answer(port().viewer)), name)
    end
  end)

  it("a network failure or a secondary rate limit is fetch_failed from github", function()
    local errors = fixture("gh/errors.json")
    for _, name in ipairs({ "network", "secondary_rate_limited", "server_error" }) do
      gh.scenario({ responses = { LookoutViewer = errors[name] } })
      local e = error_of(answer(port().viewer))
      eq({ "fetch_failed", "github", "LookoutViewer" }, { e.kind, e.from, e.op }, name)
    end
    eq(0, #calls_of("rate_limit"))
  end)

  it("NFR-022: a read past gh_ms is fetch_failed from github naming the timeout", function()
    gh.scenario({ responses = { LookoutViewer = { stdout = { data = { viewer = { login = "octocat" } } }, delay_ms = 1500 } } })
    local t0 = vim.uv.hrtime()
    local e = error_of(answer(port({ gh_ms = 200, submit_ms = 5000 }).viewer))
    local ms = (vim.uv.hrtime() - t0) / 1e6
    eq({ "fetch_failed", "github", "LookoutViewer" }, { e.kind, e.from, e.op })
    truthy(e.detail:find("timed out after 200 ms", 1, true), e.detail)
    truthy(ms < 900, ("answered after %d ms"):format(ms))
    eq(200, armed().LookoutViewer)
  end)

  it("without gh on PATH every method answers gh_missing", function()
    without_gh(function()
      local p = port()
      for name, start in pairs({
        viewer = p.viewer,
        auth_status = p.auth_status,
        fork_parent = p.fork_parent,
        open_prs = function(cb)
          p.open_prs(5, cb)
        end,
        reply = function(cb)
          p.reply("PRRT_1", "hi", cb)
        end,
      }) do
        eq({ kind = "gh_missing" }, error_of(answer(start)), name)
      end
    end)
  end)

  it("new raises on a binding or timeouts outside the contract, a caller's bug", function()
    local new = require("lookout.shell.gh").new
    local function on_dropped() end
    for _, bad in ipairs({
      { { cwd = "/tmp", repo = REPO, log = log }, TIMEOUTS },
      { { cwd = "/tmp", repo = REPO, on_dropped = "log", log = log }, TIMEOUTS },
      { { cwd = "/tmp", repo = REPO, on_dropped = on_dropped }, TIMEOUTS },
      { { cwd = "/tmp", repo = REPO, on_dropped = on_dropped, log = setmetatable({}, { __call = log }) }, TIMEOUTS },
      { { repo = REPO, on_dropped = on_dropped, log = log }, TIMEOUTS },
      { { cwd = "/tmp", repo = { host = "github.com", owner = "lookout" }, on_dropped = on_dropped, log = log }, TIMEOUTS },
      { { cwd = "/tmp", repo = REPO, on_dropped = on_dropped, log = log }, { gh_ms = 100 } },
      { { cwd = "/tmp", repo = REPO, on_dropped = on_dropped, log = log }, { gh_ms = 0, submit_ms = 100 } },
      { { cwd = "/tmp", repo = REPO, on_dropped = on_dropped, log = log }, { gh_ms = 100, submit_ms = 1.5 } },
    }) do
      truthy(not pcall(new, bad[1], bad[2]), vim.inspect(bad))
    end
    truthy(pcall(new, { cwd = "/tmp", repo = REPO, on_dropped = on_dropped, log = log }, TIMEOUTS), "a well-formed binding raised")
  end)
end)

-- gh's version and account, read with no repository (health) ---------------------------------------------------------

local GH_VERSION = "gh version 2.63.0 (2024-11-27)\nhttps://github.com/cli/cli/releases/tag/v2.63.0\n"

---gh.version in a fresh directory in no repository.
---@param timeouts table?
---@return lookout.Result
local function version_of(timeouts)
  return answer(function(cb)
    require("lookout.shell.gh").version(world.tmpdir("no-repo"), timeouts or TIMEOUTS, cb)
  end)
end

---gh.auth_status_for `host` in a fresh directory in no repository.
---@param host string
---@param timeouts table?
---@return lookout.Result
local function auth_for(host, timeouts)
  return answer(function(cb)
    require("lookout.shell.gh").auth_status_for(host, world.tmpdir("no-repo"), timeouts or TIMEOUTS, cb)
  end)
end

describe("shell/gh version and auth_status_for", function()
  it("version answers the version gh --version reports as a vim.Version, run with no repository, armed with gh_ms", function()
    gh.scenario({ responses = { [""] = { stdout = GH_VERSION } } }) -- `gh --version`: no subcommand word
    local v = value_of(version_of())
    truthy(getmetatable(v) == getmetatable(vim.version.parse("0.0.0")), "not a vim.Version: " .. vim.inspect(v))
    eq("2.63.0", tostring(v))
    truthy(v > vim.version.parse("2.62.9") and v < vim.version.parse("2.63.1"), "compares as a version")
    local calls = gh.calls()
    eq(1, #calls, vim.inspect(calls))
    eq({ "--version" }, calls[1].argv)
    eq(TIMEOUTS.gh_ms, armed().version)
  end)

  it("version answers local_failed{op = version} for a report naming no version, a failing exit, and a timeout", function()
    for _, stdout in ipairs({ "", "gh version\n", "version 2.63.0\n", "gh version soon\n" }) do
      gh.scenario({ responses = { [""] = { stdout = stdout } } })
      local e = error_of(version_of())
      eq({ "local_failed", "version" }, { e.kind, e.op }, vim.inspect(stdout))
      truthy(vim.startswith(e.detail, "unexpected gh output: "), e.detail)
    end
    gh.scenario({ responses = { [""] = { exit = 2, stderr = "unknown flag\n" } } })
    local e = error_of(version_of())
    eq({ "local_failed", "version", "gh exited 2: unknown flag" }, { e.kind, e.op, e.detail })
    gh.scenario({ responses = { [""] = { stdout = GH_VERSION, delay_ms = 1500 } } })
    local t0 = vim.uv.hrtime()
    e = error_of(version_of({ gh_ms = 200 }))
    eq({ "local_failed", "version" }, { e.kind, e.op })
    truthy(e.detail:find("timed out after 200 ms", 1, true), e.detail)
    truthy((vim.uv.hrtime() - t0) / 1e6 < 900, "answered at the timeout")
    eq(200, armed().version)
  end)

  it("auth_status_for reads the account for the host it is given, with no repository, as auth_status reads it", function()
    gh.scenario({ responses = {} }) -- the stand-in's default: logged in to github.com as octocat
    eq({ host = "github.com", login = "octocat" }, value_of(auth_for("github.com")))
    eq({ "auth", "status", "--hostname", "github.com" }, calls_of("auth status")[1].argv)
    eq(TIMEOUTS.gh_ms, armed().auth_status)
    local out = table.concat({
      "ghe.example.com",
      "  ✓ Logged in to ghe.example.com account first (keyring)",
      "  - Active account: false",
      "  ✓ Logged in to ghe.example.com account second (keyring)",
      "  - Active account: true",
      "",
    }, "\n")
    gh.scenario({ responses = { ["auth status"] = { stdout = out } } })
    eq({ host = "ghe.example.com", login = "second" }, value_of(auth_for("ghe.example.com")))
    eq({ "auth", "status", "--hostname", "ghe.example.com" }, calls_of("auth status")[1].argv)
  end)

  it("auth_status_for answers as auth_status: gh_unauthenticated logged out, fetch_failed with no account, a timeout", function()
    gh.scenario({ responses = { ["auth status"] = { exit = 1, stderr = "You are not logged into any GitHub hosts. To log in, run: gh auth login\n" } } })
    eq({ kind = "gh_unauthenticated", host = "ghe.example.com" }, error_of(auth_for("ghe.example.com")))
    gh.scenario({ responses = { ["auth status"] = { stdout = "github.com\n  - Git operations protocol: https\n" } } })
    local e = error_of(auth_for("github.com"))
    eq({ "fetch_failed", "github", "auth_status" }, { e.kind, e.from, e.op })
    gh.scenario({ responses = { ["auth status"] = { stdout = "github.com\n", delay_ms = 1500 } } })
    e = error_of(auth_for("github.com", { gh_ms = 200 }))
    eq({ "fetch_failed", "github", "auth_status" }, { e.kind, e.from, e.op })
    truthy(e.detail:find("timed out after 200 ms", 1, true), e.detail)
  end)

  it("FR-150: auth_status_for a GHE host answers gh_unauthenticated for it on gh's host-specific logged-out wording", function()
    gh.scenario({ responses = { ["auth status"] = { exit = 1, stderr = "You are not logged into any accounts on ghe.example.com\n" } } })
    eq({ kind = "gh_unauthenticated", host = "ghe.example.com" }, error_of(auth_for("ghe.example.com")))
    eq({ "auth", "status", "--hostname", "ghe.example.com" }, calls_of("auth status")[1].argv)
  end)

  it("FR-150: open_prs reports gh's host-specific logged-out wording as gh_unauthenticated, querying no viewer", function()
    gh.scenario({
      responses = {
        ["auth status"] = { exit = 1, stderr = "You are not logged into any accounts on github.com\n" },
        LookoutOpenPrs = { stdout = fixture("gh/index_page_2.json"), repeats = true },
      },
    })
    eq({ kind = "gh_unauthenticated", host = "github.com" }, error_of(open_prs_answer()))
    eq({}, calls_of("LookoutViewer"), "no LookoutViewer query")
  end)

  it("without gh on PATH version and auth_status_for answer gh_missing", function()
    without_gh(function()
      eq({ kind = "gh_missing" }, error_of(version_of()), "version")
      eq({ kind = "gh_missing" }, error_of(auth_for("github.com")), "auth_status_for")
    end)
  end)

  it("version and auth_status_for raise on arguments outside the contract, a caller's bug", function()
    local m = require("lookout.shell.gh")
    local function noop() end
    for _, bad in ipairs({ { "", TIMEOUTS }, { nil, TIMEOUTS }, { "/tmp", { submit_ms = 100 } }, { "/tmp", { gh_ms = 0 } }, { "/tmp", nil } }) do
      truthy(not pcall(m.version, bad[1], bad[2], noop), "version " .. vim.inspect(bad))
      truthy(not pcall(m.auth_status_for, "github.com", bad[1], bad[2], noop), "auth_status_for " .. vim.inspect(bad))
    end
    truthy(not pcall(m.auth_status_for, "", "/tmp", TIMEOUTS, noop), "an empty host")
    truthy(not pcall(m.auth_status_for, nil, "/tmp", TIMEOUTS, noop), "no host")
  end)
end)

-- Reply and resolve --------------------------------------------------------------------------------------------------

local REPLY_OP = "LookoutAddPullRequestReviewThreadReply"
local THREADS_FIXTURE = "graphql/comments/threads.json"

describe("shell/gh reply and set_resolved", function()
  it("reply sends the body byte-equal and answers the posted comment", function()
    local body = 'a "quoted" -F field=@/etc/passwd\nsecond line\t$(rm -rf /) `x` 😀'
    gh.scenario({ responses = { [REPLY_OP] = { stdout = fixture(THREADS_FIXTURE)[REPLY_OP] } } })
    local comment = value_of(reply_answer(body))
    eq({
      id = "PRRC_1100",
      database_id = 1100,
      author = { kind = "user", login = "octocat" },
      body = "thanks, done",
      created_at = 1765414800,
      url = "https://github.com/lookout/demo/pull/142#discussion_r1100",
    }, comment)
    local call = calls_of(REPLY_OP)[1]
    eq({ threadId = "PRRT_open", body = body }, call.variables)
    assert_argv_clean()
    eq(TIMEOUTS.gh_ms, armed()[REPLY_OP])
  end)

  it("a reply that times out or answers no JSON is fetch_failed from github", function()
    gh.scenario({ responses = { [REPLY_OP] = fixture("gh/errors.json").network } })
    local e = error_of(reply_answer())
    eq({ "fetch_failed", "github" }, { e.kind, e.from })
    gh.scenario({ responses = { [REPLY_OP] = { stdout = fixture(THREADS_FIXTURE)[REPLY_OP], delay_ms = 1500 } } })
    e = error_of(answer(function(cb)
      port({ gh_ms = 200, submit_ms = 5000 }).reply("PRRT_open", "hi", cb)
    end))
    eq({ "fetch_failed", "github" }, { e.kind, e.from })
    truthy(e.detail:find("timed out", 1, true), e.detail)
  end)

  it("AD-13: a reply GitHub answers RATE_LIMITED is rate_limited with the reset read under gh_ms, never reply_refused", function()
    local errors = fixture("gh/errors.json")
    gh.scenario({ responses = { [REPLY_OP] = errors.rate_limited_graphql, rate_limit = { stdout = errors.rate_limit } } })
    eq({ kind = "rate_limited", reset_at = 1797094200 }, error_of(reply_answer()))
    eq(1, #calls_of("rate_limit"))
    eq(TIMEOUTS.gh_ms, armed().rate_limit)
  end)

  it("a reply that exits non-zero without GitHub's errors is classified: REST's rate limit, gh logged out", function()
    local errors = fixture("gh/errors.json")
    gh.scenario({ responses = { [REPLY_OP] = errors.rate_limited_rest, rate_limit = { stdout = errors.rate_limit } } })
    eq({ kind = "rate_limited", reset_at = 1797094200 }, error_of(reply_answer()))
    eq(1, #calls_of("rate_limit"))
    gh.scenario({ responses = { [REPLY_OP] = errors.unauthenticated_no_token } })
    eq({ kind = "gh_unauthenticated", host = "github.com" }, error_of(reply_answer()))
  end)

  it("a reply or toggle whose GitHub error leaves its outcome undecided is fetch_failed carrying GitHub's message, reading no rate limit", function()
    for _, call in ipairs({
      { op = REPLY_OP, field = "addPullRequestReviewThreadReply", start = function(p, cb)
        p.reply("PRRT_open", "hi", cb)
      end },
      { op = "LookoutResolveReviewThread", field = "resolveReviewThread", start = function(p, cb)
        p.set_resolved("PRRT_open", true, cb)
      end },
    }) do
      local transient = {
        exit = 1,
        stderr = "gh: Something went wrong while executing your query.\n",
        stdout = { data = { [call.field] = vim.NIL }, errors = { { type = "SERVICE_UNAVAILABLE", path = { call.field }, message = "Something went wrong while executing your query." } } },
      }
      gh.scenario({ responses = { [call.op] = transient } })
      local p = port()
      local e = error_of(answer(function(cb)
        call.start(p, cb)
      end))
      eq({ "fetch_failed", "github", call.op }, { e.kind, e.from, e.op })
      truthy(e.detail:find("Something went wrong", 1, true), e.detail)
      eq(0, #calls_of("rate_limit"))
    end
  end)

  it("a reply whose outcome is unknown says in its fetch_failed detail that it may have been posted, so no retry posts it twice", function()
    local MAY = "the reply may have been posted: check the thread before sending it again"
    local f = fixture(THREADS_FIXTURE)
    local cases = {
      { name = "a lost connection", response = fixture("gh/errors.json").network },
      { name = "an undecided GitHub error beside a rate limit", response = {
        exit = 1,
        stderr = "gh: API rate limit exceeded\n",
        stdout = { data = { addPullRequestReviewThreadReply = vim.NIL }, errors = { { type = "RATE_LIMITED", message = "API rate limit exceeded" }, { type = "INTERNAL", message = "Something went wrong" } } },
      } },
      { name = "a transient GitHub error", response = {
        exit = 1,
        stderr = "gh: Something went wrong while executing your query.\n",
        stdout = { data = { addPullRequestReviewThreadReply = vim.NIL }, errors = { { type = "INTERNAL", message = "Something went wrong while executing your query." } } },
      } },
      { name = "an answer without its comment", response = { stdout = { data = { addPullRequestReviewThreadReply = { comment = { id = "PRRC_1" } } } } } },
      { name = "a timeout", response = { stdout = f[REPLY_OP], delay_ms = 1500 }, timeouts = { gh_ms = 200, submit_ms = 5000 } },
    }
    for _, c in ipairs(cases) do
      gh.scenario({ responses = { [REPLY_OP] = c.response } })
      local e = error_of(answer(function(cb)
        port(c.timeouts).reply("PRRT_open", "hi", cb)
      end))
      eq({ "fetch_failed", "github", REPLY_OP }, { e.kind, e.from, e.op }, c.name)
      truthy(vim.endswith(e.detail, "; " .. MAY), c.name .. ": " .. e.detail)
      eq(0, #calls_of("rate_limit"), c.name)
    end
  end)

  it("a reply or toggle whose gh ran but whose output could not be kept says GitHub may have done it; one whose gh never started does not", function()
    local lost = { kind = "local_failed", op = REPLY_OP, detail = "gh's output passed the 64 MiB cap, so it was stopped" }
    local process = require("lookout.shell.process")
    for _, ran in ipairs({ true, false }) do
      patch.with_patched(patch.field(process, "run", function(_, cb)
        vim.schedule(function()
          cb({ ok = false, error = lost }, ran)
        end)
      end), function()
        local unknown = { kind = "fetch_failed", from = "github", op = REPLY_OP, detail = lost.detail .. "; the reply may have been posted: check the thread before sending it again" }
        eq(ran and unknown or lost, error_of(reply_answer()))
        local toggled = error_of(answer(function(cb)
          port().set_resolved("PRRT_open", true, cb)
        end))
        eq(ran and lost.detail .. "; the thread may have been resolved" or lost.detail, toggled.detail)
      end)
    end
  end)

  it("a reply GitHub refused, did not take or never reached says nothing about a posted reply", function()
    local errors = fixture("gh/errors.json")
    local locked = fixture(THREADS_FIXTURE).refusals.locked
    for name, response in pairs({
      refused = { stdout = locked.stdout, stderr = locked.stderr, exit = 1 },
      logged_out = errors.unauthenticated_no_token,
    }) do
      gh.scenario({ responses = { [REPLY_OP] = response } })
      local e = error_of(reply_answer())
      eq(nil, vim.inspect(e):find("may have been posted", 1, true), name)
    end
  end)

  it("a toggle whose outcome is unknown says in its detail that the thread may have been resolved or unresolved", function()
    for resolved, op in pairs({ [true] = "LookoutResolveReviewThread", [false] = "LookoutUnresolveReviewThread" }) do
      gh.scenario({ responses = { [op] = fixture("gh/errors.json").network } })
      local e = error_of(answer(function(cb)
        port().set_resolved("PRRT_open", resolved, cb)
      end))
      eq({ "fetch_failed", "github", op }, { e.kind, e.from, e.op })
      local done = resolved and "resolved" or "unresolved"
      truthy(vim.endswith(e.detail, ("; the thread may have been %s"):format(done)), e.detail)
    end
  end)

  it("set_resolved resolves or unresolves the thread and answers GitHub's state", function()
    local f = fixture(THREADS_FIXTURE)
    gh.scenario({ responses = { LookoutResolveReviewThread = { stdout = f.LookoutResolveReviewThread }, LookoutUnresolveReviewThread = { stdout = f.LookoutUnresolveReviewThread } } })
    eq(true, value_of(answer(function(cb)
      port().set_resolved("PRRT_open", true, cb)
    end)))
    eq(false, value_of(answer(function(cb)
      port().set_resolved("PRRT_done", false, cb)
    end)))
    eq({ threadId = "PRRT_open" }, calls_of("LookoutResolveReviewThread")[1].variables)
    eq({ threadId = "PRRT_done" }, calls_of("LookoutUnresolveReviewThread")[1].variables)
    eq(TIMEOUTS.gh_ms, armed().LookoutResolveReviewThread)
  end)

  it("a toggle GitHub refuses is reply_refused naming the action", function()
    local forbidden = fixture(THREADS_FIXTURE).refusals.forbidden
    gh.scenario({ responses = { LookoutResolveReviewThread = { stdout = forbidden.stdout, stderr = forbidden.stderr, exit = 1 }, LookoutUnresolveReviewThread = { stdout = forbidden.stdout, stderr = forbidden.stderr, exit = 1 } } })
    eq({ kind = "reply_refused", action = "resolve", reason = "Resource not accessible by integration" }, error_of(answer(function(cb)
      port().set_resolved("PRRT_open", true, cb)
    end)))
    eq({ kind = "reply_refused", action = "unresolve", reason = "Resource not accessible by integration" }, error_of(answer(function(cb)
      port().set_resolved("PRRT_open", false, cb)
    end)))
  end)
end)

-- Submission ---------------------------------------------------------------------------------------------------------

local SUBMIT_OP = "LookoutAddPullRequestReview"
local SUBMIT_FIXTURE = "graphql/submit/my_reviews.json"

---A PR's detail read through the port, then a plan of two inline drafts on its head with its node id,
---as Comments builds it: allowed_events, placeable and plan from core/submit.
---@param p lookout.GhPort
---@return lookout.SubmitPlan, lookout.PrDetail
local function plan_from_detail(p)
  local submit = require("lookout.core.submit")
  local detail = value_of(answer(function(cb)
    p.pr(142, cb)
  end))
  local core = detail.core
  local choice
  for _, permitted in ipairs(submit.allowed_events({ kind = "open_pr", pr = core, mode = { kind = "snapshot" } }, "bob")) do
    if permitted.event == "COMMENT" then
      choice = permitted
    end
  end
  local placeable = submit.placeable({ { path = "src/a.lua", hunks = { { old_start = 1, old_count = 3, new_start = 1, new_count = 4, old_lines = { "1", "2", "3" } } } } })
  local drafts = {
    { kind = "line", id = "d1", path = "src/a.lua", side = "RIGHT", commit = core.head_oid, line = 2, snapshot = { "two" }, body = "first" },
    { kind = "range", id = "d2", path = "src/a.lua", side = "RIGHT", commit = core.head_oid, range = { first = 1, last = 3 }, snapshot = { "1", "2", "3" }, body = "second" },
  }
  local at = { login = "bob", pr = core.number, pr_id = core.id, commit = core.head_oid }
  return submit.plan(drafts, placeable, assert(choice), "Looks good", at), detail
end

---The stand-in answering the detail of #142, addPullRequestReview with `submit` and `extra`'s keys.
---@param submit_response table
---@param extra table?
local function submit_world(submit_response, extra)
  local responses = vim.tbl_extend("error", { LookoutPrDetail = { stdout = fixture("graphql/review/pr_detail.json"), repeats = true }, [SUBMIT_OP] = submit_response }, extra or {})
  gh.scenario({ responses = responses })
end

---A review rejection: gh's non-zero exit with GitHub's `errors`.
---@param errors table[]
local function rejected_with(errors)
  return { exit = 1, stderr = "GraphQL: refused\n", stdout = { data = { addPullRequestReview = vim.NIL }, errors = errors } }
end

describe("shell/gh submit_review", function()
  it("CT-4, CT-7: the PR node id parsed from the detail is the pullRequestId sent, with the plan's commit, event, body and threads", function()
    submit_world({ stdout = { data = { addPullRequestReview = { pullRequestReview = { id = "PRR_ct_1", state = "COMMENTED", submittedAt = "2025-12-11T01:00:00Z" } } } } })
    local p = port()
    local plan, detail = plan_from_detail(p)
    eq("PR_kwDO142", detail.core.id)
    local review = value_of(answer(function(cb)
      p.submit_review(plan, cb)
    end))
    eq({
      id = "PRR_ct_1",
      author = { kind = "user", login = "bob" },
      commit = detail.core.head_oid,
      state = "COMMENTED",
      body = plan.body_final,
      inline_count = 2,
      comments = { { path = "src/a.lua", body = "first", edited = false }, { path = "src/a.lua", body = "second", edited = false } },
      submitted_at = 1765414800,
    }, review)
    local sent = calls_of(SUBMIT_OP)
    eq(1, #sent)
    local v = sent[1].variables
    eq({ "PR_kwDO142", detail.core.head_oid, "COMMENT", plan.body_final }, { v.pullRequestId, v.commitOID, v.event, v.body })
    eq({ "d1", "d2" }, vim.tbl_map(function(t)
      return t.draft_id
    end, plan.inline))
    eq({ { path = "src/a.lua", body = "first", line = 2, side = "RIGHT" }, { path = "src/a.lua", body = "second", line = 3, side = "RIGHT", startLine = 1, startSide = "RIGHT" } }, v.threads)
    assert_argv_clean()
    eq(TIMEOUTS.submit_ms, armed()[SUBMIT_OP])
    eq(TIMEOUTS.gh_ms, armed().LookoutPrDetail)
  end)

  it("LC-1: an answer gh_mutation reads no posted review from is submit_unknown, so the next submit reconciles", function()
    submit_world({ stdout = { data = { addPullRequestReview = { pullRequestReview = { id = "PRR_1" } } } } })
    local p = port()
    local plan = plan_from_detail(p)
    eq({ kind = "submit_unknown", pr = 142, cause = "the answer does not show the posted review" }, error_of(answer(function(cb)
      p.submit_review(plan, cb)
    end)))
  end)

  it("a review GitHub rejects as a whole is submit_rejected with GitHub's reason", function()
    submit_world({
      exit = 1,
      stderr = "GraphQL: Can not approve your own pull request (addPullRequestReview)\n",
      stdout = { data = { addPullRequestReview = vim.NIL }, errors = { { type = "UNPROCESSABLE", path = { "addPullRequestReview" }, message = "Can not approve your own pull request" } } },
    })
    local p = port()
    local plan = plan_from_detail(p)
    eq({ kind = "submit_rejected", per_thread = {}, reason = "Can not approve your own pull request" }, error_of(answer(function(cb)
      p.submit_review(plan, cb)
    end)))
  end)

  it("LC-1: a submission that exits non-zero without GitHub's errors answers its cause, never a rejection: the network, a logged-out gh, a rejected token", function()
    local errors = fixture("gh/errors.json")
    local network = { kind = "fetch_failed", from = "github", op = SUBMIT_OP, detail = "error connecting to api.github.com" }
    local logged_out = { kind = "gh_unauthenticated", host = "github.com" }
    for _, case in ipairs({
      { response = fixture(SUBMIT_FIXTURE).lost, expected = network },
      { response = errors.unauthenticated_no_token, expected = logged_out },
      { response = errors.unauthenticated_bad_credentials, expected = logged_out },
    }) do
      submit_world(case.response)
      local p = port()
      local plan = plan_from_detail(p)
      eq(case.expected, error_of(answer(function(cb)
        p.submit_review(plan, cb)
      end)))
    end
  end)

  it("LC-1, NFR-022: a submission past submit_ms is submit_unknown, armed with submit_ms", function()
    submit_world({ stdout = { data = { addPullRequestReview = { pullRequestReview = { id = "PRR_late" } } } }, delay_ms = 1500 })
    local p = port({ gh_ms = 4000, submit_ms = 200 })
    local plan = plan_from_detail(p)
    local t0 = vim.uv.hrtime()
    eq({ kind = "submit_unknown", pr = 142, cause = "timed out after 200 ms" }, error_of(answer(function(cb)
      p.submit_review(plan, cb)
    end)))
    truthy((vim.uv.hrtime() - t0) / 1e6 < 900, "answered at the timeout")
    eq(200, armed()[SUBMIT_OP])
  end)

  it("AD-13, LC-1: a submission GitHub answers RATE_LIMITED is rate_limited, never submit_rejected", function()
    local errors = fixture("gh/errors.json")
    submit_world(errors.rate_limited_graphql, { rate_limit = { stdout = errors.rate_limit } })
    local p = port()
    local plan = plan_from_detail(p)
    eq({ kind = "rate_limited", reset_at = 1797094200 }, error_of(answer(function(cb)
      p.submit_review(plan, cb)
    end)))
    eq(1, #calls_of("rate_limit"))
  end)

  it("LC-1: a submission whose GitHub error leaves its outcome undecided is submit_unknown, never a failure, reading no rate limit", function()
    for _, error_type in ipairs({ "TIMEOUT", "none" }) do
      submit_world(rejected_with({ { type = error_type ~= "none" and error_type or nil, path = { "addPullRequestReview" }, message = "Something went wrong while executing your query." } }), { rate_limit = { stdout = fixture("gh/errors.json").rate_limit } })
      local p = port()
      local plan = plan_from_detail(p)
      eq({ kind = "submit_unknown", pr = 142, cause = "Something went wrong while executing your query." }, error_of(answer(function(cb)
        p.submit_review(plan, cb)
      end)), error_type)
      eq(0, #calls_of("rate_limit"))
    end
  end)

  it("LC-1: without gh on PATH submit_review answers gh_missing, sending nothing", function()
    submit_world({ stdout = { data = vim.NIL } })
    local plan = plan_from_detail(port())
    without_gh(function()
      eq({ kind = "gh_missing" }, error_of(answer(function(cb)
        port().submit_review(plan, cb)
      end)))
    end)
    eq(0, #calls_of(SUBMIT_OP))
  end)
end)

-- Defects ------------------------------------------------------------------------------------------------------------

local broken = require("shell.support.broken_process")

local outcome = broken.outcome

---`start` answered `expected` once, and surfaced `surfaced` "boom" defects (default 1), each with its
---traceback, as the port's log was given them. `unlogged`: a read of no port, which has no log.
---@param start fun(cb: fun(r: lookout.Result))
---@param expected lookout.Error
---@param surfaced integer?
---@param unlogged boolean?
local function answers_and_surfaces(start, expected, surfaced, unlogged)
  logged = {}
  local seen = outcome(start, "the port")
  eq(unlogged and {} or seen.surfaced, logged, "logged")
  eq({ { ok = false, error = expected } }, seen.answers)
  eq(surfaced or 1, #seen.surfaced, "surfaced " .. vim.inspect(seen.surfaced))
  for _, msg in ipairs(seen.surfaced) do
    truthy(msg:find("boom", 1, true) and msg:find("stack traceback", 1, true), msg)
  end
end

---`start` answered local_failed{op} with "boom" once, and surfaced `surfaced` defects (default 1).
---@param start fun(cb: fun(r: lookout.Result))
---@param op string
---@param surfaced integer?
---@param unlogged boolean?
local function answers_defect(start, op, surfaced, unlogged)
  answers_and_surfaces(start, { kind = "local_failed", op = op, detail = "boom" }, surfaced, unlogged)
end

local with_broken_process = broken.with_broken_process

local with_unreadable_output = broken.with_unreadable_output

---Calls of the port that run gh once, each with the method it calls and the op it carries.
---@type { method: string, op: string, call: fun(p: lookout.GhPort, cb: fun(r: lookout.Result)) }[]
local CALLS = {
  { method = "viewer", op = "LookoutViewer", call = function(p, cb) p.viewer(cb) end },
  { method = "auth_status", op = "auth_status", call = function(p, cb) p.auth_status(cb) end },
  { method = "fork_parent", op = "fork_parent", call = function(p, cb) p.fork_parent(cb) end },
  { method = "pr", op = "LookoutPrDetail", call = function(p, cb) p.pr(142, cb) end },
  { method = "threads", op = "LookoutReviewThreads", call = function(p, cb) p.threads(142, cb) end },
  { method = "my_reviews", op = "LookoutMyReviews", call = function(p, cb) p.my_reviews(142, "bob", cb) end },
  { method = "commit_prs", op = "LookoutCommitPrs", call = function(p, cb) p.commit_prs(HEAD, cb) end },
  { method = "reply", op = "LookoutAddPullRequestReviewThreadReply", call = function(p, cb) p.reply("PRRT_open", "hi", cb) end },
  { method = "set_resolved", op = "LookoutResolveReviewThread", call = function(p, cb) p.set_resolved("PRRT_open", true, cb) end },
  { method = "set_resolved", op = "LookoutUnresolveReviewThread", call = function(p, cb) p.set_resolved("PRRT_open", false, cb) end },
}

describe("shell/gh failures in words", function()
  ---The line a user is shown for what `start` answers with `op` failing.
  local function line_of(op, start)
    local e = error_of(answer(start))
    eq({ "fetch_failed", op }, { e.kind, e.op })
    return require("lookout.core.result").describe(e)
  end
  ---`line` says what lookout was doing: not by its own name for it, and not by the sentence for an op without words.
  local function in_words(op, line)
    truthy(not line:find(op, 1, true), line)
    truthy(not vim.startswith(line, "lookout: reading from GitHub failed"), op .. " has no words in core/op_words: " .. line)
  end

  it("every call of the port says what it was doing when GitHub cannot be reached", function()
    local lost = fixture("gh/errors.json").network
    local responses = { ["auth status"] = lost, ["repo view"] = lost, LookoutOpenPrs = lost }
    for _, case in ipairs(CALLS) do
      responses[case.op] = lost
    end
    gh.scenario({ responses = responses })
    local seen = {}
    for _, case in ipairs(CALLS) do
      local line = line_of(case.op, function(cb)
        case.call(port(), cb)
      end)
      in_words(case.op, line)
      truthy(not seen[line], case.op .. " says what another call says: " .. line)
      seen[line] = true
    end
    responses["auth status"] = nil -- open_prs answers its failure first
    gh.scenario({ responses = responses })
    in_words("LookoutOpenPrs", line_of("LookoutOpenPrs", function(cb)
      port().open_prs(5, cb)
    end))
  end)

  it("a submission and the read of a rate limit do too", function()
    local errors = fixture("gh/errors.json")
    submit_world(fixture(SUBMIT_FIXTURE).lost)
    local p = port()
    local plan = plan_from_detail(p)
    in_words(SUBMIT_OP, line_of(SUBMIT_OP, function(cb)
      p.submit_review(plan, cb)
    end))
    gh.scenario({ responses = { LookoutViewer = errors.rate_limited_graphql, rate_limit = errors.server_error } })
    in_words("rate_limit", line_of("rate_limit", port().viewer))
  end)
end)

describe("shell/gh defects", function()
  for _, case in ipairs(CALLS) do
    it(("FR-032: a defect in %s is answered local_failed{op = %s} once, then surfaced"):format(case.method, case.op), function()
      local p = port()
      with_broken_process(function()
        answers_defect(function(cb)
          case.call(p, cb)
        end, case.op)
      end)
    end)
  end

  it("FR-032, LC-1: a defect in submit_review is answered local_failed, never submit_rejected, once, then surfaced", function()
    submit_world({ stdout = { data = vim.NIL } })
    local p = port()
    local plan = plan_from_detail(p)
    with_broken_process(function()
      answers_defect(function(cb)
        p.submit_review(plan, cb)
      end, SUBMIT_OP)
    end)
  end)

  for op, case in pairs({
    [REPLY_OP] = {
      may = "the reply may have been posted: check the thread before sending it again",
      call = function(p, cb) p.reply("PRRT_open", "hi", cb) end,
    },
    LookoutResolveReviewThread = {
      may = "the thread may have been resolved",
      call = function(p, cb) p.set_resolved("PRRT_open", true, cb) end,
    },
    LookoutUnresolveReviewThread = {
      may = "the thread may have been unresolved",
      call = function(p, cb) p.set_resolved("PRRT_open", false, cb) end,
    },
  }) do
    it(("FR-032: a defect while %s's answer is read says GitHub may have done it, once, then surfaces"):format(op), function()
      local p = port()
      with_unreadable_output("graphql", function()
        answers_and_surfaces(function(cb)
          case.call(p, cb)
        end, { kind = "fetch_failed", from = "github", op = op, detail = "boom; " .. case.may })
      end)
    end)
  end

  it("FR-032, LC-1: a defect while submit_review's answer is read is answered local_failed once, then surfaced", function()
    submit_world({ stdout = { data = vim.NIL } })
    local p = port()
    local plan = plan_from_detail(p)
    with_unreadable_output("graphql", function()
      answers_defect(function(cb)
        p.submit_review(plan, cb)
      end, SUBMIT_OP)
    end)
  end)

  ---Runs `fn` with every mutation rate limited by GitHub, and the read of the reset time answered by `reset`.
  ---@param reset fun(cb: fun(r: lookout.Result, ran: boolean))
  ---@param fn fun()
  local function with_rate_limited_mutations(reset, fn)
    patch.with_patched(patch.field(require("lookout.shell.process"), "run", function(spec, cb)
      if spec.op == "rate_limit" then
        return reset(cb)
      end
      local limited = vim.json.encode({ errors = { { type = "RATE_LIMITED", message = "API rate limit exceeded" } } })
      cb({ ok = true, value = { code = 1, stdout = limited, stderr = "", timed_out = false } }, true)
    end), fn)
  end

  ---The reply and both toggles, each started on a fresh port.
  local THREAD_CALLS = {
    [REPLY_OP] = function(cb) port().reply("PRRT_open", "hi", cb) end,
    LookoutResolveReviewThread = function(cb) port().set_resolved("PRRT_open", true, cb) end,
    LookoutUnresolveReviewThread = function(cb) port().set_resolved("PRRT_open", false, cb) end,
  }

  it("a rate-limited reply or toggle whose rate_limit read fails is that read's failure alone: GitHub did not do it", function()
    local cannot_run = { kind = "local_failed", op = "rate_limit", detail = "gh could not start" }
    local lost = { code = 1, stdout = "", stderr = "error connecting to api.github.com\n", timed_out = false }
    for _, case in ipairs({
      { answer = { ok = false, error = cannot_run }, ran = false, expected = cannot_run },
      { answer = { ok = true, value = lost }, ran = true, expected = { kind = "fetch_failed", from = "github", op = "rate_limit", detail = "error connecting to api.github.com" } },
      {
        answer = { ok = true, value = vim.tbl_extend("force", lost, { timed_out = true }) },
        ran = true,
        expected = { kind = "fetch_failed", from = "github", op = "rate_limit", detail = "timed out after 4321 ms" },
      },
    }) do
      with_rate_limited_mutations(function(cb)
        cb(case.answer, case.ran)
      end, function()
        for op, call in pairs(THREAD_CALLS) do
          eq({ answers = { { ok = false, error = case.expected } }, surfaced = {} }, outcome(call, op), op)
        end
      end)
    end
  end)

  it("FR-032: a defect while a rate-limited mutation's reset time is read is local_failed, surfaced: GitHub did not do it", function()
    with_rate_limited_mutations(function(cb)
      cb({ ok = true, value = setmetatable({}, { __index = broken.boom }) }, true)
    end, function()
      for op, call in pairs(THREAD_CALLS) do
        answers_defect(call, op)
      end
    end)
  end)

  it("the defect cases here call every method of the port", function()
    local called = { open_prs = true, submit_review = true }
    for _, case in ipairs(CALLS) do
      called[case.method] = true
    end
    for method in pairs(port()) do
      truthy(called[method], method .. " has no defect case")
    end
  end)

  it("FR-032: a defect in version is answered local_failed naming it once, then surfaced", function()
    with_broken_process(function()
      answers_defect(function(cb)
        require("lookout.shell.gh").version(world.tmpdir("no-repo"), TIMEOUTS, cb)
      end, "version", 1, true)
    end)
  end)

  it("FR-032: a defect in auth_status_for is answered local_failed{op = auth_status} once, then surfaced", function()
    with_broken_process(function()
      answers_defect(function(cb)
        require("lookout.shell.gh").auth_status_for("github.com", world.tmpdir("no-repo"), TIMEOUTS, cb)
      end, "auth_status", 1, true)
    end)
  end)

  it("FR-032: a defect raised after gh answered (an on_dropped that raises) is answered once, then surfaced", function()
    local page = fixture("gh/threads.json")
    page.data.repository.pullRequest.reviewThreads.nodes[3].path = 42
    gh.scenario({ responses = { LookoutReviewThreads = { stdout = page } } })
    local p = require("lookout.shell.gh").new({ cwd = world.tmpdir("gh"), repo = REPO, on_dropped = broken.boom, log = log }, TIMEOUTS)
    answers_defect(function(cb)
      p.threads(142, cb)
    end, "LookoutReviewThreads")
  end)

  for _, case in ipairs({
    { where = "its auth read", word = "auth", op = "auth_status" },
    { where = "its first index page's read", word = "graphql", op = "LookoutOpenPrs" },
  }) do
    it(("FR-032: open_prs answers a defect in %s once, then surfaces it"):format(case.where), function()
      gh.scenario({ responses = { LookoutOpenPrs = { stdout = fixture("gh/index_page_2.json"), repeats = true } } })
      with_unreadable_output(case.word, function()
        answers_defect(function(cb)
          port().open_prs(5, cb)
        end, case.op)
      end)
    end)
  end

  it("FR-032: open_prs answers a defect in the flow that joins its reads once, then surfaces it", function()
    local page = fixture("gh/index_page_2.json")
    page.data.repository.pullRequests.nodes[1].number = "x"
    gh.scenario({ responses = { LookoutOpenPrs = { stdout = page, repeats = true } } })
    local p = require("lookout.shell.gh").new({ cwd = world.tmpdir("gh"), repo = REPO, on_dropped = broken.boom, log = log }, TIMEOUTS)
    answers_defect(function(cb)
      p.open_prs(5, cb)
    end, "LookoutOpenPrs")
  end)

  it("FR-032: open_prs answers once when both reads it runs side by side break, surfacing each defect", function()
    with_broken_process(function()
      answers_defect(function(cb)
        port().open_prs(5, cb)
      end, "auth_status", 2)
    end)
  end)

  it("FR-032: a caller that raises on its answer is surfaced, and answered no second time", function()
    gh.scenario({ responses = { LookoutViewer = viewer_answer("octocat") } })
    local seen = outcome(port().viewer, "viewer", broken.boom)
    eq({ { ok = true, value = "octocat" } }, seen.answers)
    eq(1, #seen.surfaced)
    truthy(seen.surfaced[1]:find("boom", 1, true), seen.surfaced[1])
  end)
end)
