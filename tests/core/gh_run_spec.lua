-- core/gh_run: what a gh run says of itself (AD-7, AD-13). A run that exited non-zero is classified into the closed
-- error set (rate limit, auth, not found, fetch failure); the rate limit's reset time and the account `gh auth status`
-- reports are read; and an answer without its data becomes an error. None raises on anything gh can print.

local gh_answers = require("core.support.gh_answers")
local gh_run = require("lookout.core.gh_run")
local results = require("support.results")
local value_of, error_of = results.value_of, results.error_of

local HOST = "github.com"

describe("gh_run.logged_in_as", function()
  it("reads the account in gh's current report (`account <login>`) and its older one (`as <login>`)", function()
    eq("octocat", gh_run.logged_in_as("github.com\n  ✓ Logged in to github.com account octocat (keyring)\n  - Active account: true\n", HOST))
    eq("hubot", gh_run.logged_in_as("github.com\n  ✓ Logged in to github.com as hubot (oauth_token)\n", HOST))
  end)

  it("names the active account when gh holds several for the host, else the first named", function()
    local function report(active_first, active_second)
      return table.concat({
        "github.com",
        "  ✓ Logged in to github.com account first (keyring)",
        "  - Active account: " .. tostring(active_first),
        "",
        "  ✓ Logged in to github.com account second (keyring)",
        "  - Active account: " .. tostring(active_second),
        "",
      }, "\n")
    end
    eq("second", gh_run.logged_in_as(report(false, true), HOST))
    eq("first", gh_run.logged_in_as(report(true, false), HOST))
    eq("first", gh_run.logged_in_as(report(false, false), HOST))
  end)

  it("reads only the host asked about, its name matched literally", function()
    local out = "ghe.example.com\n  ✓ Logged in to ghe.example.com account enterprise (keyring)\n  - Active account: true\n"
      .. "github.com\n  ✓ Logged in to github.com account octocat (keyring)\n  - Active account: true\n"
    eq("enterprise", gh_run.logged_in_as(out, "ghe.example.com"))
    eq("octocat", gh_run.logged_in_as(out, HOST))
    eq(nil, gh_run.logged_in_as("  ✓ Logged in to gheXexample.com account mallory (keyring)\n", "ghe.example.com"))
  end)

  it("reads a login in GitHub's shape and stops at the first character outside it", function()
    eq("octo-cat.bot[1]", gh_run.logged_in_as("  ✓ Logged in to github.com account octo-cat.bot[1] (keyring)\n", HOST))
    eq("dana_", gh_run.logged_in_as("  ✓ Logged in to github.com account dana_\27[2J\n", HOST))
  end)

  it("answers nil when the report names no account it can read for the host", function()
    for _, out in ipairs({
      "",
      "github.com\n  - Git operations protocol: https\n",
      "You are not logged into any GitHub hosts. To log in, run: gh auth login\n",
      "  ✓ Logged in to github.com account -dash (keyring)\n",
      "  - Active account: true\n",
    }) do
      eq(nil, gh_run.logged_in_as(out, HOST), out)
    end
  end)
end)

describe("gh_run.failure", function()
  ---A recorded failure from errors.json as process.run answers it.
  local function run(name)
    local c = fixture("gh/errors.json")[name]
    assert(c, "no case " .. name)
    return {
      code = c.exit,
      stdout = type(c.stdout) == "table" and vim.json.encode(c.stdout) or c.stdout,
      stderr = c.stderr,
    }
  end

  local function failure(name, ctx)
    return gh_run.failure(run(name), vim.tbl_extend("force", { op = "LookoutOpenPrs", host = HOST }, ctx or {}))
  end

  it("AD-13: GitHub's RATE_LIMITED answer is rate_limited, its reset read next", function()
    eq({ kind = "rate_limited" }, failure("rate_limited_graphql"))
    eq({ kind = "rate_limited" }, failure("rate_limited_rest"))
  end)

  it("AD-13: the reset time is rate_limit's resources.graphql.reset", function()
    local text = vim.json.encode(fixture("gh/errors.json").rate_limit)
    eq({ kind = "rate_limited", reset_at = 1797094200 }, value_of(gh_run.rate_limit(text)))
    local e = error_of(gh_run.rate_limit('{"resources":{"graphql":{"reset":"soon"}}}'))
    eq("fetch_failed", e.kind)
    eq("rate_limit", e.op)
  end)

  it("a secondary rate limit is a fetch failure: rate_limit's reset does not apply to it", function()
    local f = failure("secondary_rate_limited")
    eq("error", f.kind)
    eq("fetch_failed", f.error.kind)
  end)

  it("gh logged out or a revoked token is gh_unauthenticated for the host", function()
    eq({ kind = "error", error = { kind = "gh_unauthenticated", host = HOST } }, failure("unauthenticated_no_token"))
    eq({ kind = "error", error = { kind = "gh_unauthenticated", host = "ghe.example.com" } }, failure("unauthenticated_bad_credentials", { host = "ghe.example.com" }))
  end)

  it("FR-150: gh auth status's host-specific logged-out wording (exit 1, no 'gh auth login') is gh_unauthenticated for that host", function()
    for _, host in ipairs({ "ghe.example.com", HOST }) do
      local logged_out = { code = 1, stdout = "", stderr = ("You are not logged into any accounts on %s\n"):format(host) }
      eq({ kind = "error", error = { kind = "gh_unauthenticated", host = host } }, gh_run.failure(logged_out, { op = "auth_status", host = host }), host)
    end
    local any_host = { code = 1, stdout = "", stderr = "You are not logged into any GitHub hosts. To log in, run: gh auth login\n" }
    eq({ kind = "error", error = { kind = "gh_unauthenticated", host = HOST } }, gh_run.failure(any_host, { op = "auth_status", host = HOST }))
  end)

  it("GitHub's NOT_FOUND for a PR read is pr_not_found", function()
    eq({ kind = "error", error = { kind = "pr_not_found", number = 999 } }, failure("not_found", { op = "LookoutPrDetail", number = 999 }))
    eq("fetch_failed", failure("not_found").error.kind, "no PR named: not a PR read")
  end)

  it("anything else is fetch_failed from GitHub naming the op, its detail one clean line", function()
    eq({
      kind = "error",
      error = { kind = "fetch_failed", from = "github", op = "LookoutOpenPrs", detail = "HTTP 502: Bad Gateway (https://api.github.com/graphql)" },
    }, failure("server_error"))
    local f = failure("network", { op = "LookoutReviewThreads" })
    eq("error connecting to api.github.com", f.error.detail)
    eq("LookoutReviewThreads", f.error.op)
  end)

  it("cuts a long detail to 300 bytes on a character boundary, keeping a whole character at the cut", function()
    local function detail(stderr)
      return gh_run.failure({ code = 1, stdout = "", stderr = stderr }, { op = "LookoutOpenPrs", host = HOST }).error.detail
    end
    local a = function(n)
      return ("a"):rep(n)
    end
    eq(a(298) .. "é", detail(a(298) .. "é" .. "x"), "a whole two-byte character ends at the cut")
    eq(a(299), detail(a(299) .. "é"), "a two-byte character straddles the cut")
    eq(a(297), detail(a(297) .. "😀"), "a four-byte character straddles the cut")
    eq(a(296) .. "😀", detail(a(296) .. "😀" .. "x"), "a whole four-byte character ends at the cut")
    eq(a(300), detail(a(400)))
  end)

  it("every recorded failure lands in the closed set with its kind's fields", function()
    for name in pairs(fixture("gh/errors.json")) do
      if name ~= "rate_limit" then
        local f = failure(name, { number = 5 })
        if f.kind == "error" then
          gh_answers.well_formed(f.error, name)
        else
          eq({ kind = "rate_limited" }, f, name)
        end
      end
    end
  end)
end)

describe("gh_run.answer_error", function()
  local function decoded(kind)
    return { errors = { { type = kind, message = "said\nGitHub" } } }
  end

  it("is GitHub's NOT_FOUND for the PR that was read, else its first message, else what is missing", function()
    eq({ kind = "pr_not_found", number = 7 }, gh_run.answer_error(decoded("NOT_FOUND"), "Op", "data", 7))
    eq({ kind = "fetch_failed", from = "github", op = "Op", detail = "said GitHub" }, gh_run.answer_error(decoded("NOT_FOUND"), "Op", "data"))
    eq({ kind = "fetch_failed", from = "github", op = "Op", detail = "the answer holds no data.x" }, gh_run.answer_error(nil, "Op", "data.x", 7))
  end)
end)

describe("gh_run never throws", function()
  it("property: rate_limit and failure answer one of their own outcomes for any output", function()
    property(200, function(rand)
      local ok, s = pcall(vim.json.encode, gh_answers.json_value(rand, 0))
      local noise = gh_answers.NOISE
      return {
        text = rand(1, 3) == 1 and noise[rand(1, #noise)] or (ok and s or ""),
        stderr = rand(1, 2) == 1 and "gh: API rate limit exceeded (HTTP 403)\n" or noise[rand(1, #noise)],
        code = rand(0, 5),
      }
    end, function(case)
      local r = gh_run.rate_limit(case.text)
      if not r.ok then
        gh_answers.well_formed(r.error, "rate_limit")
      end
      local f = gh_run.failure({ code = case.code, stdout = case.text, stderr = case.stderr }, { op = "LookoutOpenPrs", host = HOST, number = 3 })
      if f.kind == "error" then
        gh_answers.well_formed(f.error, "failure")
      else
        eq({ kind = "rate_limited" }, f)
      end
    end)
  end)
end)
