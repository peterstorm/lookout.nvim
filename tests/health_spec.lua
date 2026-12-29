-- health: `:checkhealth lookout` (FR-155, FR-076, FR-010; AD-12). The report is a pure function of the
-- facts the shell gathers (`report(facts) -> Section[]`), tested here with plain data; a few testcases run
-- `:checkhealth lookout` itself through Neovim's dispatcher, with the stand-in gh on PATH, real git behind
-- the shim and `require("lookout").health_deps` stood in by a plain table (T80 provides the real one).

local world = require("support.world")
local gh = require("support.gh")
local health_report = require("support.health")
local results = require("support.results")

local function health()
  return require("lookout.health")
end

local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local UPSTREAM = { host = "github.com", owner = "acme", name = "upstream" }
local SHA = ("ab"):rep(20)
local NOW = 1765411200
local V = vim.version.parse -- every version fact is a vim.Version, as shell/gh and shell/git answer it
local ok, err = results.ok, results.err

local function index(shown, total)
  local prs = {}
  for i = 1, shown do
    prs[i] = { number = i, head_oid = SHA }
  end
  return { prs = prs, shown = shown, total_open = total }
end

local function chosen(state, choice, kept)
  return {
    kind = "chosen",
    choice = choice or { reason = "origin", repo = REPO, fetch = { kind = "remote", remote = "origin" } },
    state = state or { kind = "fresh", index = index(2, 2), at = NOW - 60, tried_at = NOW - 60 },
    kept = kept or {},
  }
end

---Facts of a correct setup; `over` replaces top-level fields.
local function facts(over)
  return vim.tbl_extend("force", {
    setup = { kind = "ready", repository = chosen() },
    neovim = V("0.10.4"),
    ffi = true,
    gh = ok(V("2.63.0")),
    auth = ok({ host = "github.com", login = "octocat" }),
    git = ok(V("2.47.1")),
    relay = { kind = "absent" },
    fugitive = false,
    telescope = { kind = "absent" },
    log = {},
    now = NOW,
  }, over or {})
end

local function ready(repository)
  return { setup = { kind = "ready", repository = repository } }
end

---Every entry of a report, flattened, each with its section's title.
local function entries(sections)
  local out = {}
  for _, s in ipairs(sections) do
    for _, e in ipairs(s.entries) do
      out[#out + 1] = vim.tbl_extend("force", e, { section = s.title })
    end
  end
  return out
end

local function report(f)
  return entries(health().report(f))
end

local function has(s, needle)
  return s:lower():find(needle:lower(), 1, true) ~= nil
end

local function at(list, levels)
  return vim.tbl_filter(function(e)
    return vim.tbl_contains(levels, e.level)
  end, list)
end

local function find(list, levels, needle)
  for _, e in ipairs(list) do
    if (levels == nil or vim.tbl_contains(levels, e.level)) and has(e.text, needle) then
      return e
    end
  end
  return nil
end

local function expect(list, levels, needle)
  local e = find(list, levels, needle)
  truthy(e ~= nil, ("an entry at %s naming %q in %s"):format(table.concat(levels, "/"), needle, vim.inspect(list)))
  return e
end

local function advises(e, needle)
  return vim.iter(e.advice or {}):any(function(a)
    return has(a, needle)
  end)
end

local function problems(list)
  return at(list, { "error", "warn" })
end

---An entry is one of two shapes: ok and info carry no advice; warn and error carry a non-empty list of
---advice lines.
local function well_formed(e)
  if e.level == "ok" or e.level == "info" then
    return e.advice == nil
  end
  return (e.level == "warn" or e.level == "error") and type(e.advice) == "table" and #e.advice > 0
end

describe("health.report: a correct setup", function()
  it("reports gh's version, the account, the repository in use, Neovim, git and ffi as OK, with no error or warning", function()
    local r = report(facts())
    expect(r, { "ok" }, "2.63.0")
    expect(r, { "ok" }, "octocat")
    expect(r, { "ok" }, "lookout/demo")
    expect(r, { "ok" }, "0.10.4")
    expect(r, { "ok" }, "2.47.1")
    expect(r, { "ok" }, "ffi")
    eq({}, problems(r), "no error or warning")
  end)

  it("every entry is one line of text at one of vim.health's levels, each advice a list of lines", function()
    for _, e in ipairs(report(facts({ log = { { at = NOW - 5, op = "x", argv_summary = "git x", ms = 1, timeout_ms = 10, outcome = "failed" } } }))) do
      truthy(vim.tbl_contains({ "ok", "warn", "error", "info" }, e.level), vim.inspect(e))
      truthy(well_formed(e), "advice only and always on a warning or an error: " .. vim.inspect(e))
      truthy(type(e.text) == "string" and e.text ~= "" and not e.text:find("[%c]"), vim.inspect(e))
      for _, a in ipairs(e.advice or {}) do
        truthy(type(a) == "string" and not a:find("[%c]"), vim.inspect(e))
      end
    end
  end)

  it("titles each section after lookout", function()
    for _, s in ipairs(health().report(facts())) do
      truthy(vim.startswith(s.title, "lookout"), s.title)
      truthy(#s.entries > 0, "no empty section: " .. s.title)
    end
  end)
end)

describe("health.report: setup", function()
  it("setup() not run is exactly one error, advising setup(), and the environment is still reported", function()
    local r = report(facts({ setup = { kind = "not_run" } }))
    local errors = at(r, { "error" })
    eq(1, #errors, vim.inspect(errors))
    truthy(advises(errors[1], 'require("lookout").setup'), vim.inspect(errors[1]))
    expect(r, { "ok" }, "2.63.0")
    expect(r, { "ok" }, "2.47.1")
    eq(nil, find(r, nil, "lookout/demo"), "no repository without setup")
  end)

  it("lookout failing to load is exactly one error naming the failure, cleaned to one line", function()
    local r = report(facts({ setup = { kind = "load_failed", detail = "boom\n\27[31mstack traceback" } }))
    local errors = at(r, { "error" })
    eq(1, #errors, vim.inspect(errors))
    truthy(has(errors[1].text, "boom"), errors[1].text)
    truthy(not errors[1].text:find("%c"), errors[1].text)
  end)
end)

describe("health.report: the GitHub CLI and its authentication", function()
  it("gh missing is an error naming gh whose advice is where to install it, and no second error for the account", function()
    local missing = err({ kind = "gh_missing" })
    local r = report(facts({ gh = missing, auth = missing }))
    local e = expect(r, { "error" }, "gh")
    truthy(advises(e, "https://cli.github.com"), vim.inspect(e))
    eq(1, #at(r, { "error" }), "one error for the missing gh: " .. vim.inspect(r))
  end)

  it("gh present but its version unreadable is an error naming what failed", function()
    local r = report(facts({ gh = err({ kind = "local_failed", op = "version", detail = "gh exited 2" }) }))
    expect(r, { "error" }, "gh exited 2")
  end)

  it("not logged in is an error advising gh auth login for the host, and no OK entry claims an account", function()
    local r = report(facts({ auth = err({ kind = "gh_unauthenticated", host = "github.com" }) }))
    local e = expect(r, { "error" }, "github.com")
    truthy(advises(e, "gh auth login --hostname github.com"), vim.inspect(e))
    eq(nil, find(r, { "ok" }, "octocat"))
    expect(r, { "ok" }, "2.63.0")
  end)

  it("an account gh cannot read is an error advising gh auth status and gh auth login", function()
    local r = report(facts({ auth = err({ kind = "fetch_failed", from = "github", op = "auth_status", detail = "gh auth status names no account it can read for github.com" }) }))
    local e = expect(r, { "error" }, "names no account")
    truthy(advises(e, "gh auth status"), vim.inspect(e))
    truthy(advises(e, "gh auth login"), vim.inspect(e))
  end)

  it("a host gh knows with no login is a warning", function()
    local r = report(facts({ auth = ok({ host = "ghe.corp.example" }) }))
    expect(r, { "warn" }, "ghe.corp.example")
  end)

  it("names the account and the host it is logged in to", function()
    local e = expect(report(facts({ auth = ok({ host = "ghe.corp.example", login = "hubot" }) })), { "ok" }, "hubot")
    truthy(has(e.text, "ghe.corp.example"), e.text)
  end)
end)

describe("health.report: the repository in use (FR-076)", function()
  it("names how the repository was chosen: origin, the fork parent's remote, or the repos setting", function()
    local origin = expect(report(facts()), { "ok" }, "lookout/demo")
    truthy(has(origin.text, "origin"), origin.text)
    local parent = chosen(nil, { reason = "fork_parent", repo = UPSTREAM, fetch = { kind = "remote", remote = "upstream" } })
    local p = expect(report(facts(ready(parent))), { "ok" }, "acme/upstream")
    truthy(has(p.text, "fork") and has(p.text, "upstream"), p.text)
    local override = chosen(nil, { reason = "override", repo = UPSTREAM, fetch = { kind = "remote", remote = "upstream" } })
    local o = expect(report(facts(ready(override))), { "ok" }, "acme/upstream")
    truthy(has(o.text, "repos"), o.text)
  end)

  it("names a GitHub Enterprise host", function()
    local ghe = { host = "ghe.corp.example", owner = "team", name = "svc" }
    local e = expect(report(facts(ready(chosen(nil, { reason = "origin", repo = ghe, fetch = { kind = "remote", remote = "origin" } })))), { "ok" }, "team/svc")
    truthy(has(e.text, "ghe.corp.example"), e.text)
  end)

  it("no GitHub remote is an error naming the missing GitHub remote and advising git remote and the repos setting", function()
    for _, remotes in ipairs({ {}, { "origin" } }) do
      local r = report(facts(ready({ kind = "unchosen", error = { kind = "no_github_remote", remotes = remotes } })))
      local e = expect(r, { "error" }, "GitHub remote")
      truthy(advises(e, "git remote"), vim.inspect(e))
      truthy(advises(e, "repos"), vim.inspect(e))
    end
  end)

  it("not a git repository is an error advising where to run the check", function()
    local r = report(facts(ready({ kind = "unchosen", error = { kind = "not_git_repo", cwd = "/tmp/x" } })))
    local e = expect(r, { "error" }, "/tmp/x")
    truthy(advises(e, "git"), vim.inspect(e))
  end)

  it("a choice that failed loud is an error naming its line, advising the log", function()
    local r = report(facts(ready({ kind = "unchosen", error = { kind = "fetch_failed", from = "github", op = "fork_parent", detail = "HTTP 502" } })))
    local e = expect(r, { "error" }, "HTTP 502")
    truthy(advises(e, ":Lookout log"), vim.inspect(e))
  end)

  it("a Session that cannot say what it chose is an error naming the failure, cleaned to one line", function()
    local r = report(facts(ready({ kind = "unreadable", detail = "session.lua:9: boom\n\27[31mtraceback" })))
    local e = expect(r, { "error" }, "boom")
    truthy(not e.text:find("%c"), e.text)
    truthy(advises(e, ":Lookout log"), vim.inspect(e))
  end)

  it("a wait for the choice the user broke off is a warning saying so, never a time that passed", function()
    local e = expect(report(facts(ready({ kind = "interrupted" }))), { "warn" }, "interrupted")
    eq(nil, e.text:find("within", 1, true), e.text)
  end)

  it("no Session for the directory, or a choice still running, is a warning naming it", function()
    expect(report(facts(ready({ kind = "no_session", dir = "/tmp/elsewhere" }))), { "warn" }, "/tmp/elsewhere")
    local e = expect(report(facts(ready({ kind = "pending", waited_ms = 1234 }))), { "warn" }, "1234")
    truthy(advises(e, ":checkhealth lookout"), vim.inspect(e))
  end)
end)

describe("health.report: private checkouts kept (FR-106)", function()
  local DIR = "/repo/.git/lookout/worktrees/github.com_lookout_demo-"
  local OID = ("ab"):rep(20)

  it("FR-106: each private checkout kept is one warning naming its directory and what it holds, advising how to keep that and let it go", function()
    local r = report(facts(ready(chosen(nil, nil, {
      { kind = "uncommitted", dir = DIR .. "142" },
      { kind = "commits", dir = DIR .. "151", head = OID },
      { kind = "unsaved", dir = DIR .. "160" },
      { kind = "ignored", dir = DIR .. "171" },
    }))))
    local warnings = at(r, { "warn" })
    eq(4, #warnings, vim.inspect(warnings))
    for i, want in ipairs({
      { dir = DIR .. "142", why = "uncommitted changes", cure = "commit them on a branch" },
      { dir = DIR .. "151", why = "its commits up to abababa are on no branch", cure = "git branch <name> " .. OID },
      { dir = DIR .. "160", why = "unsaved edits in this or another Neovim, or in the swap file of one that died", cure = "`:recover`" },
      { dir = DIR .. "171", why = "files git ignores (such as a `.env`", cure = "move what you want to keep" },
    }) do
      local e = warnings[i]
      truthy(has(e.text, want.dir) and has(e.text, want.why), e.text)
      eq("lookout: repository", e.section, "listed with the repository in use")
      truthy(advises(e, want.cure) and advises(e, "git worktree remove --force " .. want.dir), vim.inspect(e))
    end
  end)

  it("FR-106: the command that removes one names its directory as one shell word, whatever is in it", function()
    local function removal(dir)
      local r = report(facts(ready(chosen(nil, nil, { { kind = "uncommitted", dir = dir } }))))
      return at(r, { "warn" })[1].advice[2]
    end
    truthy(has(removal(DIR .. "142"), "`git worktree remove --force " .. DIR .. "142`"), "a plain path stays as it is")
    for _, dir in ipairs({ "/my  repos/x-142", "/it's/x-142", "/a;b/$HOME/(x)-142", "/ærlig/x-142" }) do
      local command = removal(dir):match("`git worktree remove %-%-force (.*)`$")
      eq(dir, vim.fn.system({ "sh", "-c", "printf %s " .. command }), "what a shell reads of " .. command)
    end
  end)

  it("FR-106: no kept checkout adds no entry, and a kept directory is cleaned to one line", function()
    eq({}, problems(report(facts(ready(chosen(nil, nil, {}))))))
    local e = expect(report(facts(ready(chosen(nil, nil, { { kind = "uncommitted", dir = "/x/wt-142\n\27[31m" } })))), { "warn" }, "wt-142")
    truthy(not e.text:find("%c"), e.text)
  end)
end)

describe("health.report: the open-PR index (FR-010)", function()
  it("names the PRs max_prs hides with target's sentence, never as an error or warning", function()
    local r = report(facts(ready(chosen({ kind = "fresh", index = index(2, 3), at = NOW, tried_at = NOW }))))
    local e = expect(r, { "info" }, "showing 2 of 3 open PRs")
    truthy(has(e.text, "max_prs"), e.text)
    eq({}, problems(r))
  end)

  it("has no hidden-PR line when the limit hides none", function()
    for _, e in ipairs(report(facts())) do
      truthy(not e.text:find("showing %d+ of %d+ open PRs"), e.text)
    end
  end)

  it("a stale index names its hidden PRs and warns with the failure that left it stale", function()
    local state = { kind = "stale", index = index(200, 340), at = NOW - 600, tried_at = NOW, error = { kind = "rate_limited", reset_at = NOW + 60 } }
    local r = report(facts(ready(chosen(state))))
    expect(r, { "info" }, "showing 200 of 340 open PRs")
    expect(r, { "warn" }, "rate limit")
  end)

  it("a failing index warns with its failure", function()
    local state = { kind = "failing", tried_at = NOW, error = { kind = "fetch_failed", from = "github", op = "LookoutOpenPrs", detail = "HTTP 502" } }
    local e = expect(report(facts(ready(chosen(state)))), { "warn" }, "HTTP 502")
    truthy(advises(e, ":Lookout log"), vim.inspect(e))
  end)

  it("an index that failed as git has no login advises the command that gives it gh's, not the log", function()
    local login = { host = "ghe.example.com", state = "missing" }
    local failure = { kind = "fetch_failed", from = "remote", op = "fetch", detail = "git exited 128", git_login = login }
    local e = expect(report(facts(ready(chosen({ kind = "failing", tried_at = NOW, error = failure })))), { "warn" }, "git has no login for ghe.example.com")
    truthy(advises(e, "gh auth setup-git --hostname ghe.example.com"), vim.inspect(e))
    truthy(advises(e, ":Review refresh"), vim.inspect(e))
    truthy(not advises(e, ":Lookout log"), vim.inspect(e))
  end)

  it("an overlay switched off after the choice is an error naming why", function()
    local state = { kind = "off", reason = { kind = "gh_missing" } }
    local e = expect(report(facts(ready(chosen(state)))), { "error" }, "off")
    truthy(advises(e, "https://cli.github.com"), vim.inspect(e))
  end)

  it("an index not read yet is information, not a problem", function()
    local r = report(facts(ready(chosen({ kind = "empty" }))))
    expect(r, { "info" }, "not read yet")
    eq({}, problems(r))
  end)
end)

describe("health.report: Neovim, git and LuaJIT ffi", function()
  it("git 2.40.0, the threshold, is OK; 2.39.5 is the report's only warning and its only entry naming 2.39.5", function()
    expect(report(facts({ git = ok(V("2.40.0")) })), { "ok" }, "2.40.0")
    local r = report(facts({ git = ok(V("2.39.5")) }))
    local e = expect(r, { "warn" }, "2.39.5")
    truthy(advises(e, "2.40"), vim.inspect(e))
    eq({ e }, problems(r))
    eq(nil, find(r, { "ok", "info", "error" }, "2.39.5"))
  end)

  it("git 2.100.0 compares by number, not by text", function()
    expect(report(facts({ git = ok(V("2.100.0")) })), { "ok" }, "2.100.0")
  end)

  it("git that cannot run is an error naming why", function()
    expect(report(facts({ git = err({ kind = "local_failed", op = "version", detail = "git is not on PATH" }) })), { "error" }, "git is not on PATH")
  end)

  it("Neovim older than 0.10 is an error naming its version; 0.10 and later are OK naming theirs", function()
    local e = expect(report(facts({ neovim = V("0.9.5") })), { "error" }, "0.9.5")
    truthy(advises(e, "0.10"), vim.inspect(e))
    expect(report(facts({ neovim = V("0.10.0") })), { "ok" }, "0.10.0")
    expect(report(facts({ neovim = V("0.11.2") })), { "ok" }, "0.11.2")
  end)

  it("Neovim compares by version, not by text: 0.100.0 is OK, a 0.10.0 prerelease is older than 0.10", function()
    expect(report(facts({ neovim = V("0.100.0") })), { "ok" }, "0.100.0")
    expect(report(facts({ neovim = V("0.10.0-dev") })), { "error" }, "0.10.0-dev")
  end)

  it("without LuaJIT ffi the report names ffi in an error and no OK entry claims it", function()
    local r = report(facts({ ffi = false }))
    expect(r, { "error" }, "ffi")
    eq(nil, find(r, { "ok" }, "ffi"))
  end)
end)

describe("health.report: integrations", function()
  local function integration(r, name)
    for _, e in ipairs(r) do
      local rest = e.text:match("^" .. vim.pesc(name) .. ":%s*(.*)$")
      if rest then
        return rest, e
      end
    end
    error("no entry for " .. name .. ": " .. vim.inspect(r))
  end

  it("reports relay.nvim and vim-fugitive as not active, without a problem, when they are not loaded", function()
    local r = report(facts())
    for _, name in ipairs({ "relay.nvim", "vim-fugitive" }) do
      local rest, e = integration(r, name)
      truthy(vim.startswith(rest, "not active"), rest)
      truthy(e.level == "info" or e.level == "ok", vim.inspect(e))
    end
  end)

  it("reports both as active and OK when loaded", function()
    local r = report(facts({ relay = { kind = "active", keys = {} }, fugitive = true }))
    for _, name in ipairs({ "relay.nvim", "vim-fugitive" }) do
      local rest, e = integration(r, name)
      truthy(vim.startswith(rest, "active"), rest)
      eq("ok", e.level)
    end
  end)

  it("FR-151: relay.nvim active names relay's own keys that send review context, each lhs once, and that no agent's text becomes a comment", function()
    local keys = {
      { lhs = "\\as", action = "draft" },
      { lhs = "\\as", action = "draft" }, -- the same key in Visual mode
      { lhs = "\\aa", action = "ask" },
      { lhs = "\\ab", action = "add" },
    }
    local r = report(facts({ relay = { kind = "active", keys = keys } }))
    local detail = expect(r, { "info" }, "\\as draft, \\aa ask, \\ab add")
    truthy(vim.startswith(detail.text, "relay.nvim: "), detail.text)
    truthy(has(detail.text, "review files and thread floats"), detail.text)
    truthy(has(detail.text, "never posts or drafts"), "FR-153 said: " .. detail.text)
    eq(1, select(2, detail.text:gsub("\\as", "")), "each key once: " .. detail.text)
    eq({}, problems(r), "no problem")
  end)

  it("FR-151: relay.nvim active with none of its selection keys mapped is information naming the missing keys, no problem", function()
    local r = report(facts({ relay = { kind = "active", keys = {} } }))
    expect(r, { "info" }, "none of relay's selection keys is mapped")
    eq({}, problems(r), "no problem")
  end)

  it("relay's key text from the editor is cleaned to one line", function()
    local r = report(facts({ relay = { kind = "active", keys = { { lhs = "\\a\27[31m\n", action = "draft" } } } }))
    for _, e in ipairs(r) do
      truthy(not e.text:find("[%c]"), vim.inspect(e))
    end
  end)

  it("reports telescope.nvim active as OK, not active as information naming vim.ui.select, and failing to load as a warning", function()
    local _, active = integration(report(facts({ telescope = { kind = "active" } })), "telescope.nvim")
    eq("ok", active.level)
    truthy(has(active.text, "telescope.nvim: active"), active.text)
    local rest, absent = integration(report(facts({ telescope = { kind = "absent" } })), "telescope.nvim")
    truthy(vim.startswith(rest, "not active"), rest)
    eq("info", absent.level)
    truthy(has(absent.text, "vim.ui.select"), absent.text)
    local broken_rest, broken = integration(report(facts({ telescope = { kind = "broken", detail = "telescope/init.lua:9: boom" } })), "telescope.nvim")
    truthy(vim.startswith(broken_rest, "not active"), broken_rest)
    eq("warn", broken.level)
    truthy(has(broken.text, "boom"), broken.text)
  end)

  it("vim-fugitive active names the read-only review files it serves with :Gdiffsplit and :GBrowse", function()
    local _, e = integration(report(facts({ fugitive = true })), "vim-fugitive")
    truthy(has(e.text, ":Gdiffsplit") and has(e.text, ":GBrowse"), e.text)
  end)

  it("vim-fugitive active says lookout's blame key in its blame buffers shows the line's pull request, and not active offers it", function()
    local _, active = integration(report(facts({ fugitive = true })), "vim-fugitive")
    truthy(has(active.text, "blame buffers") and has(active.text, "keys.blame_pr") and has(active.text, "pull request"), active.text)
    local _, absent = integration(report(facts({ fugitive = false })), "vim-fugitive")
    truthy(has(absent.text, "blame buffers") and has(absent.text, "pull request"), absent.text)
  end)

  it("relay.nvim failing to load is not active, a warning naming the failure", function()
    local rest, e = integration(report(facts({ relay = { kind = "broken", detail = "relay/init.lua:3: oops" } })), "relay.nvim")
    truthy(vim.startswith(rest, "not active"), rest)
    eq("warn", e.level)
    truthy(has(e.text, "oops"), e.text)
  end)
end)

describe("health.report: the last failure per kind (AD-12)", function()
  local function entry(over)
    return vim.tbl_extend("force", { at = NOW - 30, op = "op", argv_summary = "git op", ms = 5, timeout_ms = 10000, outcome = "ok" }, over)
  end

  it("lists the newest failed run of each kind, newest first, as information, and no run that ended ok", function()
    local log = { -- oldest first, as the ring holds them
      entry({ at = NOW - 7200, op = "merge-base", argv_summary = "git merge-base", outcome = "failed" }),
      entry({ at = NOW - 300, op = "fetch", argv_summary = "git fetch old", outcome = "timed_out" }),
      entry({ at = NOW - 200, op = "LookoutOpenPrs", argv_summary = "gh api graphql old", outcome = "failed", error_kind = "gh_missing" }),
      entry({ at = NOW - 100, op = "fetch", argv_summary = "git fetch new", outcome = "timed_out" }),
      entry({ at = NOW - 50, op = "ok-run", argv_summary = "git ok-run", outcome = "ok" }),
    }
    local sections = health().report(facts({ log = log }))
    local failures
    for _, s in ipairs(sections) do
      if has(s.title, "failure") then
        failures = s.entries
      end
    end
    truthy(failures, "a failures section: " .. vim.inspect(sections))
    eq(3, #failures, vim.inspect(failures))
    for _, e in ipairs(failures) do
      eq("info", e.level)
    end
    truthy(has(failures[1].text, "git fetch new") and has(failures[1].text, "timed out"), failures[1].text)
    truthy(has(failures[1].text, "100 s ago"), failures[1].text)
    truthy(has(failures[2].text, "gh_missing") and has(failures[2].text, "gh api graphql old"), failures[2].text)
    truthy(has(failures[3].text, "git merge-base") and has(failures[3].text, "2 h ago"), failures[3].text)
    truthy(has(failures[3].text, "non-zero exit") and has(failures[3].text, "after 5 ms"), failures[3].text)
    eq(nil, find(failures, nil, "git fetch old"))
    eq(nil, find(failures, nil, "ok-run"))
  end)

  it("names a non-zero exit by how long the run took", function()
    local r = report(facts({ log = { entry({ at = NOW - 300, op = "rev-parse", argv_summary = "git rev-parse", ms = 42, outcome = "failed" }) } }))
    local e = expect(r, { "info" }, "git rev-parse")
    eq("last non-zero exit: git rev-parse (rev-parse), 5 min ago, after 42 ms", e.text)
  end)

  it("files a non-zero exit under its operation, so one's never hides another's", function()
    local r = report(facts({
      log = {
        entry({ at = NOW - 90, op = "fetch", argv_summary = "git fetch", outcome = "failed" }),
        entry({ at = NOW - 80, op = "delete_ref", argv_summary = "git update-ref old", outcome = "failed" }),
        entry({ at = NOW - 10, op = "delete_ref", argv_summary = "git update-ref new", outcome = "failed" }),
      },
    }))
    expect(r, { "info" }, "last non-zero exit: git fetch (fetch)")
    expect(r, { "info" }, "last non-zero exit: git update-ref new (delete_ref)")
    eq(nil, find(r, nil, "git update-ref old"), "one per operation")
  end)

  it("says how long ago in seconds below 2 min, in minutes below 2 h, in hours from there", function()
    local function ago(seconds)
      local r = report(facts({ log = { entry({ at = NOW - seconds, outcome = "timed_out" }) } }))
      return expect(r, { "info" }, "git op").text:match(", (%d+ %a+ ago),")
    end
    eq("0 s ago", ago(0))
    eq("0 s ago", ago(-5), "a run stamped after now is not in the future")
    eq("119 s ago", ago(119))
    eq("2 min ago", ago(120))
    eq("119 min ago", ago(7199))
    eq("2 h ago", ago(7200))
    eq("27 h ago", ago(27 * 3600 + 59))
  end)

  it("says so when no run failed", function()
    local r = report(facts({ log = { entry({}) } }))
    expect(r, { "info" }, "no failed run")
  end)
end)

describe("health.report: properties", function()
  it("is total and single-lined over any failure detail, error kind and version text", function()
    local KINDS = {
      { kind = "gh_missing" },
      { kind = "gh_unauthenticated", host = "h\nx" },
      { kind = "local_failed", op = "version", detail = "" },
      { kind = "fetch_failed", from = "github", op = "o", detail = "d" },
      { kind = "no_github_remote", remotes = { "a\27b" } },
      { kind = "not_git_repo", cwd = "/x\ny" },
      { kind = "rate_limited", reset_at = NOW },
    }
    local function text(rand)
      local cs = {}
      for i = 1, rand(0, 12) do
        cs[i] = string.char(rand(0, 255))
      end
      return table.concat(cs)
    end
    property(function(rand)
      return {
        gh = rand() < 0.5 and ok(V(("%d.%d.%d"):format(rand(0, 3), rand(0, 99), rand(0, 9)))) or err(KINDS[rand(#KINDS)]),
        auth = rand() < 0.5 and ok({ host = "github.com", login = rand() < 0.5 and text(rand) or nil }) or err(KINDS[rand(#KINDS)]),
        git = rand() < 0.5 and ok(V(("%d.%d.%d"):format(rand(0, 3), rand(0, 60), rand(0, 9)))) or err(KINDS[rand(#KINDS)]),
        neovim = V(("%d.%d.%d"):format(rand(0, 1), rand(0, 20), rand(0, 9))),
        repository = ({
          { kind = "unchosen", error = KINDS[rand(#KINDS)] },
          { kind = "no_session", dir = text(rand) },
          { kind = "unreadable", detail = text(rand) },
          { kind = "pending", waited_ms = rand(0, 20000) },
        })[rand(4)],
        relay = { kind = "broken", detail = text(rand) },
      }
    end, function(c)
      local r = report(facts({ gh = c.gh, auth = c.auth, git = c.git, neovim = c.neovim, relay = c.relay, setup = { kind = "ready", repository = c.repository } }))
      for _, e in ipairs(r) do
        truthy(well_formed(e), "advice only and always on a warning or an error: " .. vim.inspect(e))
        truthy(not e.text:find("[\r\n]") and not e.text:find("\27", 1, true), vim.inspect(e))
        for _, a in ipairs(e.advice or {}) do
          truthy(not a:find("[\r\n]"), vim.inspect(e))
        end
      end
    end)
  end)

  it("does not change the facts it is given", function()
    local f = facts({ log = { { at = NOW, op = "o", argv_summary = "git o", ms = 1, timeout_ms = 2, outcome = "failed" } } })
    local before = vim.deepcopy(f)
    health().report(f)
    eq(before, f)
  end)
end)

-- :checkhealth lookout -------------------------------------------------------------------------------------------

local GH_VERSION = { stdout = "gh version 2.63.0 (2024-11-27)\nhttps://github.com/cli/cli/releases/tag/v2.63.0\n", repeats = true }
local CONFIG = { max_prs = 200, ttl_s = 120, timeouts = { gh_ms = 5000, fetch_ms = 5000, git_ms = 5000, submit_ms = 5000 } }

---A Session stand-in that chose origin's repository `chosen_after_ms` (default 0) after it was made:
---until then choice() is pending and index_state() is empty, as the real one before for_dir chose.
local function session(state, chosen_after_ms)
  local github = { reason = "origin", repo = REPO, fetch = { kind = "remote", remote = "origin" } }
  local ready_at = vim.uv.now() + (chosen_after_ms or 0)
  local s = {}
  function s:index_state()
    if vim.uv.now() < ready_at then
      return { kind = "empty" }
    end
    return state
  end
  function s:choice()
    if vim.uv.now() >= ready_at then
      return { kind = "chosen", facts = { toplevel = "/x", github = github } }
    end
    return { kind = "pending" }
  end
  return s
end

---Stands `require("lookout")` in with a module whose health_deps answers `deps` (world.restart unloads it);
---a `deps` without kept_checkouts keeps none.
local function stand_in_lookout(deps)
  local full = deps and vim.tbl_extend("keep", deps, {
    kept_checkouts = function()
      return {}
    end,
  })
  package.loaded["lookout"] = {
    health_deps = function()
      return full
    end,
  }
end

---Stands lookout in with CONFIG and a Session whose index is empty.
local function stand_in_empty_session()
  stand_in_lookout({ config = CONFIG, session_for = function()
    return session({ kind = "empty" })
  end })
end

---Runs `:checkhealth lookout` and answers the report buffer's lines once complete (support.health).
local function checkhealth()
  return health_report.run(10000)
end

local function line_with(lines, level, needle)
  for _, l in ipairs(lines) do
    if l:find(level, 1, true) and has(l, needle) then
      return l
    end
  end
  return nil
end

local function expect_line(lines, level, needle)
  local l = line_with(lines, level, needle)
  truthy(l, ("a %s line naming %q in\n%s"):format(level, needle, table.concat(lines, "\n")))
  return l
end

describe(":checkhealth lookout", function()
  it("reports gh, the account, the repository the Session chose, Neovim, git and ffi from the running editor", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    vim.api.nvim_set_current_dir(world.tmpdir("health-cwd"))
    local asked = {}
    stand_in_lookout({
      config = CONFIG,
      session_for = function(dir)
        asked[#asked + 1] = dir
        return session({ kind = "fresh", index = index(2, 5), at = NOW, tried_at = NOW })
      end,
    })
    local lines = checkhealth()
    expect_line(lines, "OK", "2.63.0")
    expect_line(lines, "OK", "octocat")
    expect_line(lines, "OK", "lookout/demo")
    local v = vim.version()
    expect_line(lines, "OK", ("%d.%d.%d"):format(v.major, v.minor, v.patch))
    expect_line(lines, "OK", "ffi")
    truthy(line_with(lines, "", "showing 2 of 5 open PRs"), table.concat(lines, "\n"))
    eq({ vim.fn.getcwd() }, asked, "the Session of the current directory")
    eq(nil, line_with(lines, "ERROR", ""), "no error:\n" .. table.concat(lines, "\n"))
  end)

  it("FR-106: lists the private checkouts the current directory's Session keeps", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    local s = session({ kind = "fresh", index = index(2, 2), at = NOW, tried_at = NOW })
    local asked = {}
    stand_in_lookout({
      config = CONFIG,
      session_for = function()
        return s
      end,
      kept_checkouts = function(of)
        asked[#asked + 1] = of
        return { { kind = "uncommitted", dir = "/x/.git/lookout/worktrees/github.com_lookout_demo-142" } }
      end,
    })
    local lines = checkhealth()
    expect_line(lines, "WARNING", "github.com_lookout_demo-142")
    eq(1, #asked, "asked once")
    eq(true, asked[1] == s, "of the current directory's Session")
  end)

  it("waits for a Session still choosing its repository", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    stand_in_lookout({
      config = CONFIG,
      session_for = function()
        return session({ kind = "empty" }, 200)
      end,
    })
    expect_line(checkhealth(), "OK", "lookout/demo")
  end)

  it("Ctrl-C ends the wait for the choice, and is told as an interrupt", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    stand_in_lookout({
      config = CONFIG,
      session_for = function()
        vim.defer_fn(function()
          vim.api.nvim_input("<C-c>")
        end, 100)
        return session({ kind = "empty" }, 60000)
      end,
    })
    local started = vim.uv.now()
    local lines = checkhealth()
    truthy(vim.uv.now() - started < 9000, "the check did not wait on")
    expect_line(lines, "WARN", "the wait for the repository choice was interrupted")
    expect_line(lines, "OK", "gh 2.63.0") -- the reads after it had their own wait
  end)

  it("reports a Session switched off before it chose a repository, and a directory with no Session", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    local off = {
      index_state = function()
        return { kind = "off", reason = { kind = "no_github_remote", remotes = { "origin" } } }
      end,
      choice = function()
        return { kind = "failed", error = { kind = "no_github_remote", remotes = { "origin" } } }
      end,
    }
    stand_in_lookout({ config = CONFIG, session_for = function()
      return off
    end })
    expect_line(checkhealth(), "ERROR", "GitHub remote")
    stand_in_lookout({ config = CONFIG, session_for = function()
      return nil
    end })
    expect_line(checkhealth(), "WARNING", "no session")
  end)

  it("reports a Session whose choice() raises, a defect, at once, as an error naming it", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    local broken = {
      index_state = function()
        return { kind = "empty" }
      end,
      choice = function()
        error("session: the facts table is gone", 2)
      end,
    }
    stand_in_lookout({ config = CONFIG, session_for = function()
      return broken
    end })
    local started = vim.uv.now()
    local lines = checkhealth()
    expect_line(lines, "ERROR", "the facts table is gone")
    eq(nil, line_with(lines, "WARNING", "did not finish"), table.concat(lines, "\n"))
    truthy(vim.uv.now() - started < 3000, "no wait for a choice that will never come")
  end)

  it("reports a read that never answers as an error naming it and the time it was given", function()
    stand_in_lookout({
      config = { max_prs = 200, ttl_s = 120, timeouts = { gh_ms = 50, fetch_ms = 50, git_ms = 50, submit_ms = 50 } },
      session_for = function()
        return session({ kind = "empty" })
      end,
    })
    package.loaded["lookout.shell.gh"] = { -- world.restart unloads both stand-ins
      version = function() end, -- never answers
      auth_status_for = function(host, _, _, cb)
        cb(ok({ host = host, login = "octocat" }))
      end,
    }
    package.loaded["lookout.shell.git"] = {
      version = function(_, _, cb)
        cb(ok(V("2.47.1")))
      end,
    }
    local lines = checkhealth()
    local l = expect_line(lines, "ERROR", "gave no answer")
    truthy(has(l, "gh") and has(l, "1100 ms"), l) -- max(2 * gh_ms, git_ms) + 1000 ms of slack
    expect_line(lines, "OK", "octocat")
    expect_line(lines, "OK", "git 2.47.1")
  end)

  it("FR-151: with relay.nvim set up, names relay's own selection keys from the running editor", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    world.use_deps({ "relay.nvim" })
    require("relay").setup({ replies = { enabled = false } })
    stand_in_empty_session()
    local lines = checkhealth()
    expect_line(lines, "OK", "relay.nvim: active")
    local leader = vim.fn.keytrans(vim.g.mapleader or "\\")
    expect_line(lines, "", ("%sas draft"):format(leader))
    expect_line(lines, "", ("%sab add"):format(leader))
    eq(nil, line_with(lines, "", ("%sat"):format(leader)), "relay's keys that send no selection (its target picker) are not named")
  end)

  it("FR-151: names relay's keys with Ctrl, Alt or a function key as they are pressed", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    world.use_deps({ "relay.nvim" })
    require("relay").setup({ replies = { enabled = false } })
    stand_in_empty_session()
    local draft = vim.iter(vim.api.nvim_get_keymap("n")):find(function(m)
      return require("lookout.shell.relay").action_of(m.desc) == "draft"
    end)
    for _, lhs in ipairs({ "<C-X>a", "<M-r>", "<F5>" }) do
      vim.keymap.set("n", lhs, "<Nop>", { desc = draft.desc })
    end
    local lines = checkhealth()
    for _, lhs in ipairs({ "<C-X>a", "<M-r>", "<F5>" }) do
      vim.keymap.del("n", lhs)
      expect_line(lines, "", lhs .. " draft")
    end
  end)

  it("reports telescope.nvim as active once it loads, and as not active without it", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    stand_in_empty_session()
    expect_line(checkhealth(), "", "telescope.nvim: not active")
    world.use_deps({ "plenary.nvim", "telescope.nvim" })
    expect_line(checkhealth(), "OK", "telescope.nvim: active")
  end)

  it("reports a telescope.nvim that raises while it loads as a warning naming its error, as shell/optional_plugin detects it", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    stand_in_empty_session()
    package.loaded.telescope = nil
    package.preload.telescope = function()
      error("telescope/init.lua:9: boom from the stand-in", 0)
    end
    local ok_run, lines = pcall(checkhealth)
    package.preload.telescope = nil
    package.loaded.telescope = nil
    assert(ok_run, lines)
    local l = expect_line(lines, "WARNING", "telescope.nvim: not active")
    truthy(has(l, "boom from the stand-in"), l)
  end)

  it("reports the missing GitHub CLI as an error with where to get it", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    local bin = world.tmpdir("health-no-gh")
    assert(vim.uv.fs_symlink(world.BIN .. "/git", bin .. "/git"))
    assert(vim.uv.fs_symlink(vim.fn.exepath("bash"), bin .. "/bash"))
    local path = vim.env.PATH
    vim.env.PATH = bin
    local ok_run, lines = pcall(function()
      stand_in_empty_session()
      return checkhealth()
    end)
    vim.env.PATH = path
    truthy(ok_run, lines)
    expect_line(lines, "ERROR", "gh")
    expect_line(lines, "", "https://cli.github.com") -- a host name: its case carries no meaning
  end)

  it("without setup reports one error advising setup() and still reports the GitHub CLI", function()
    gh.scenario({ responses = { [""] = GH_VERSION } })
    stand_in_lookout(nil)
    local lines = checkhealth()
    local errors = vim.tbl_filter(function(l)
      return l:find("ERROR", 1, true) ~= nil
    end, lines)
    eq(1, #errors, table.concat(lines, "\n"))
    -- Matched with its case (line_with ignores case): Lua's require is case-sensitive, so the advice
    -- must name the module exactly.
    truthy(vim.iter(lines):any(function(l)
      return l:find('require("lookout").setup', 1, true) ~= nil
    end), table.concat(lines, "\n"))
    expect_line(lines, "OK", "2.63.0")
  end)
end)
