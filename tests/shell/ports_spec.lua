-- shell/ports: the real SessionPorts `setup` builds (AD-1, AD-8, AD-12, AD-13, AD-22, NFR-022) and the
-- LocalGitPort every module but the ObjectStore holds. Judged over the real git behind the logging shim,
-- the stand-in gh and the event loop; how each adapter was armed is read from the ring log's
-- `timeout_ms` (AD-12), so no case waits out a timeout.
--
-- Laws judged here:
--   * session_ports binds notify.line as `notify` and notify.background as `background` (the owned
--     notification rules), `now` reads os.time at each call, and `config` is the config it was given;
--   * session_ports has no directory: `bind_dir` points `git` at one, `gh_for(repo)` answers a GhPort over
--     any repository in it (the fork-parent lookup on origin) and `bind_repo` points `gh` at the chosen
--     one; each binds once, again with the same value is a no-op, another value or a use before the
--     binding is the caller's bug, raised;
--   * every adapter is armed with config.timeouts: git with git_ms and fetch_ms, gh with gh_ms and
--     submit_ms;
--   * `log` is callable with a line, kept clean and bounded beside the ring log; records gh_parse drops
--     and diff sections core/hunks drops reach it as notes, never a body;
--   * local_git(git) answers exactly LocalGitPort's methods: no object read and no fetch (AD-22);
--   * the port surface has one shape in three places: the late git and gh, the real adapters and the
--     GitPort, GhPort and LocalGitPort types/overlay.lua declares; an adapter lacking a method raises at
--     its binding.

local world = require("support.world")
local gh = require("support.gh")

local TIMEOUTS = { gh_ms = 1111, fetch_ms = 2222, git_ms = 3333, submit_ms = 4444 }
local ORIGIN = { host = "github.com", owner = "lookout", name = "fork" }
local PARENT = { host = "github.com", owner = "upstream", name = "ports" }
local LOCAL_METHODS = {
  "delete_ref",
  "facts",
  "hash_object",
  "on_a_ref",
  "read_ref",
  "resolve_rev",
  "update_ref",
  "worktree_add",
  "worktree_list",
  "worktree_remove",
  "worktree_state",
}
local GIT_METHODS = {
  "blame_line", "check_attr", "delete_ref", "diff", "diff_files", "facts", "fetch", "hash_object", "is_ancestor",
  "list_refs", "log", "merge_base", "on_a_ref", "read_ref", "resolve_rev", "rev_list_count", "show", "update_ref",
  "worktree_add", "worktree_list", "worktree_remove", "worktree_state",
}
local GH_METHODS = {
  "auth_status", "commit_prs", "fork_parent", "my_reviews", "open_prs", "pr", "reply", "set_resolved",
  "submit_review", "threads", "viewer",
}

-- Helpers -------------------------------------------------------------------------------------------

local function ports()
  return require("lookout.shell.ports")
end

---A Config from config.parse with TIMEOUTS.
---@return lookout.Config
local function config()
  local parsed = require("lookout.core.config").parse({ timeouts = TIMEOUTS })
  truthy(parsed.ok, "config.parse refused: " .. vim.inspect(parsed))
  return parsed.value
end

local function build(r)
  r:commit({ ["src/app.lua"] = "return 1\n" }, "add the app")
  r:push("main")
  r:pr_head(1, { files = { ["src/app.lua"] = "return 2\n" }, message = "PR one" })
end

---A fresh repository whose origin holds PR #1's head (absent locally); answers it and that head.
---@return lookout.test.Repo, string
local function new_repo()
  local r = world.template("shell-ports", build)
  return r, vim.trim(r:origin_git({ "rev-parse", "refs/pull/1/head" }))
end

---Calls `start(cb)` and answers its single Result, checking it came after the call returned.
---@param start fun(cb: fun(r: lookout.Result))
---@param what string
---@return lookout.Result
local function answer(start, what)
  local answers = {}
  start(function(r)
    answers[#answers + 1] = r
  end)
  eq(0, #answers, what .. ": answered before returning")
  await(function()
    return #answers > 0
  end, world.WAIT_MS, what)
  eq(1, #answers, what .. ": answers")
  return answers[1]
end

local value_of = require("support.results").value_of

---The timeout each run logged after the first `since` entries was armed with, by op.
---@param p table  SessionPorts
---@param since integer
---@return table<string, integer>
local function armed_since(p, since)
  local out = {}
  for i, e in ipairs(p.log.entries()) do
    if i > since then
      out[e.op] = e.timeout_ms
    end
  end
  return out
end

---The fields types/overlay.lua declares for `class` (`---@class <class>` then its `---@field` lines), sorted.
---@param class string
---@return string[]
local function declared(class)
  local types = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")) .. "/lua/lookout/types/overlay.lua"
  local fields, inside = {}, false
  for _, line in ipairs(vim.fn.readfile(types)) do
    local opened = line:match("^%-%-%-@class ([%w_.]+)")
    if opened then
      inside = opened == class
    elseif inside then
      local field = line:match("^%-%-%-@field ([%w_]+)")
      if field then
        fields[#fields + 1] = field
      elseif not vim.startswith(line, "---") then
        inside = false
      end
    end
  end
  truthy(#fields > 0, "types/overlay.lua declares " .. class)
  table.sort(fields)
  return fields
end

local sorted_keys = require("support.sorted").keys

local with_git_answering = require("support.fake_git").with_git_answering

---Fails unless `fn` raises an error whose message holds `needle`.
local function raises(needle, fn)
  local ok, e = pcall(fn)
  truthy(not ok, "expected an error naming " .. needle)
  truthy(tostring(e):find(needle, 1, true), ("error %q does not name %q"):format(tostring(e), needle))
end

local viewer_answer = gh.viewer

local calls_of = gh.calls_of

---A plan of one inline draft on the fixture PR's head, as Comments builds it (core/submit).
---@param p table  SessionPorts with gh bound
---@return lookout.SubmitPlan
local function plan_for(p)
  local submit = require("lookout.core.submit")
  local core = value_of(answer(function(cb)
    p.gh.pr(142, cb)
  end, "gh.pr"), "gh.pr").core
  local choice
  for _, permitted in ipairs(submit.allowed_events({ kind = "open_pr", pr = core, mode = { kind = "snapshot" } }, "bob")) do
    if permitted.event == "COMMENT" then
      choice = permitted
    end
  end
  local placeable = submit.placeable({ { path = "src/a.lua", hunks = { { old_start = 1, old_count = 3, new_start = 1, new_count = 4, old_lines = { "1", "2", "3" } } } } })
  local drafts = {
    { kind = "line", id = "d1", path = "src/a.lua", side = "RIGHT", commit = core.head_oid, line = 2, snapshot = { "two" }, body = "first" },
  }
  local at = { login = "bob", pr = core.number, pr_id = core.id, commit = core.head_oid }
  return submit.plan(drafts, placeable, assert(choice), "Looks good", at)
end

-- session_ports: what it binds -------------------------------------------------------------------------

describe("shell/ports session_ports", function()
  it("AD-8, AD-13: binds notify.line as notify and notify.background as background, and keeps the config it was given", function()
    local notify = require("lookout.shell.notify")
    local cfg = config()
    local p = ports().session_ports(cfg)
    truthy(p.notify == notify.line, "notify is not notify.line")
    truthy(p.background == notify.background, "background is not notify.background")
    truthy(p.config == cfg, "config is not the config given")
    p.notify("one\ntwo\27[31m", vim.log.levels.WARN)
    local shown = world.notifications()
    eq(1, #shown)
    eq(nil, shown[1].msg:find("%c"), "a control character reached vim.notify: " .. vim.inspect(shown[1].msg))
  end)

  it("now answers os.time, looked up at each call", function()
    local p = ports().session_ports(config())
    world.set_time(1000)
    eq(1000, p.now())
    world.set_time(2000)
    eq(2000, p.now())
    local saved = os.time
    os.time = function()
      return 42
    end
    local ok, got = pcall(p.now)
    os.time = saved
    eq({ true, 42 }, { ok, got }, "now captured os.time instead of reading it at the call")
  end)

  it("FR-103: NFR-022 git runs in the bound directory, local commands armed with git_ms and git fetch with fetch_ms", function()
    local r, pr = new_repo()
    local p = ports().session_ports(config())
    p.bind_dir(r.dir)
    local since = #p.log.entries()
    eq(r:rev("main"), value_of(answer(function(cb)
      p.git.resolve_rev("HEAD", cb)
    end, "git.resolve_rev"), "git.resolve_rev"))
    value_of(answer(function(cb)
      p.git.fetch("origin", { { oid = pr, ref = "refs/lookout/pr/1" } }, cb)
    end, "git.fetch"), "git.fetch")
    eq(pr, vim.trim(r:git({ "rev-parse", "refs/lookout/pr/1" })))
    eq({ resolve_rev = TIMEOUTS.git_ms, fetch = TIMEOUTS.fetch_ms }, armed_since(p, since))
  end)

  it("FR-103: NFR-022 gh reads are armed with gh_ms and a review submission with submit_ms", function()
    gh.scenario({
      responses = {
        LookoutViewer = viewer_answer("bob"),
        LookoutPrDetail = { stdout = fixture("graphql/review/pr_detail.json"), repeats = true },
        LookoutAddPullRequestReview = {
          stdout = { data = { addPullRequestReview = { pullRequestReview = { id = "PRR_1", state = "COMMENTED", submittedAt = "2025-12-11T01:00:00Z" } } } },
        },
      },
    })
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-gh"))
    p.bind_repo(PARENT)
    local since = #p.log.entries()
    eq("bob", value_of(answer(p.gh.viewer, "gh.viewer"), "gh.viewer"))
    local plan = plan_for(p)
    value_of(answer(function(cb)
      p.gh.submit_review(plan, cb)
    end, "gh.submit_review"), "gh.submit_review")
    eq({
      LookoutViewer = TIMEOUTS.gh_ms,
      LookoutPrDetail = TIMEOUTS.gh_ms,
      LookoutAddPullRequestReview = TIMEOUTS.submit_ms,
    }, armed_since(p, since))
  end)

  it("gh_for answers a GhPort over the repository it names (the fork parent on origin); bind_repo points gh at the chosen one", function()
    gh.scenario({
      responses = {
        ["repo view"] = { stdout = { parent = { name = "ports", owner = { login = "upstream" } } } },
        LookoutViewer = viewer_answer("octocat"),
        LookoutOpenPrs = { stdout = fixture("gh/index_page_2.json"), repeats = true },
      },
    })
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-fork"))
    local parent = value_of(answer(p.gh_for(ORIGIN).fork_parent, "fork_parent"), "fork_parent")
    eq({ owner = "upstream", name = "ports" }, { owner = parent.owner, name = parent.name })
    eq({ "repo", "view", "github.com/lookout/fork", "--json", "parent" }, calls_of("repo view")[1].argv)
    p.bind_repo(PARENT)
    value_of(answer(function(cb)
      p.gh.open_prs(5, cb)
    end, "gh.open_prs"), "gh.open_prs")
    local index_calls = calls_of("LookoutOpenPrs")
    truthy(#index_calls > 0, "open_prs made no LookoutOpenPrs call")
    for _, c in ipairs(index_calls) do
      eq({ "upstream", "ports" }, { c.variables.owner, c.variables.name })
    end
  end)

  it("AD-8, AD-12: every record gh_parse drops reaches the log as a note naming the op and the record, never a body", function()
    local page = fixture("gh/index_page_2.json")
    page.data.repository.pullRequests.nodes[1].number = "x"
    gh.scenario({ responses = { LookoutViewer = viewer_answer("octocat"), LookoutOpenPrs = { stdout = page, repeats = true } } })
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-drop"))
    p.bind_repo(PARENT)
    eq(0, #p.log.notes())
    value_of(answer(function(cb)
      p.gh.open_prs(5, cb)
    end, "gh.open_prs"), "gh.open_prs")
    local notes = p.log.notes()
    eq(1, #notes, vim.inspect(notes))
    truthy(notes[1].line:find("LookoutOpenPrs", 1, true), notes[1].line)
    truthy(notes[1].line:find("dropped pr", 1, true), notes[1].line)
  end)

  it("AD-8, AD-12: a dropped record without an id reaches the log as a (no id) note", function()
    local page = fixture("gh/index_page_2.json")
    page.data.repository.pullRequests.nodes[1].number = nil
    gh.scenario({ responses = { LookoutViewer = viewer_answer("octocat"), LookoutOpenPrs = { stdout = page, repeats = true } } })
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-drop-no-id"))
    p.bind_repo(PARENT)
    value_of(answer(function(cb)
      p.gh.open_prs(5, cb)
    end, "gh.open_prs"), "gh.open_prs")
    local notes = p.log.notes()
    eq(1, #notes, vim.inspect(notes))
    truthy(notes[1].line:find("gh LookoutOpenPrs dropped pr (no id): ", 1, true), notes[1].line)
  end)

  it("AD-8, AD-12: every diff section git's diff drops reaches the log as a note naming the op and the section, never a body", function()
    local SHA = ("ab"):rep(20)
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-git-drop"))
    local diff = table.concat({
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1 +1 @@",
      "-a",
      "+b",
      'diff --git "unclosed\27[31m',
      "+a secret body line",
    }, "\n")
    with_git_answering(diff, function()
      local files = value_of(answer(function(cb)
        p.git.diff(SHA, SHA, {}, 0, cb)
      end, "git.diff"), "git.diff")
      eq({ "x" }, vim.tbl_map(function(f)
        return f.path
      end, files))
    end)
    eq({ 'git diff dropped section 2 (diff --git "unclosed[31m): names no path' }, vim.tbl_map(function(n)
      return n.line
    end, p.log.notes()))
  end)

  it("AD-8, AD-12: a hunk git's diff cuts short reaches the log by its line number, never its text", function()
    local SHA = ("ab"):rep(20)
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-git-cut"))
    local diff = table.concat({
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1,3 +1,3 @@ secret_function()",
      "-a",
      "+b",
      "+a secret body line",
    }, "\n")
    with_git_answering(diff, function()
      local files = value_of(answer(function(cb)
        p.git.diff(SHA, SHA, {}, 0, cb)
      end, "git.diff"), "git.diff")
      eq({ "x" }, vim.tbl_map(function(f)
        return f.path
      end, files))
    end)
    eq({ "git diff section 1 (diff --git a/x b/x) line 4: hunk cut short" }, vim.tbl_map(function(n)
      return n.line
    end, p.log.notes()))
  end)

  it("NFR-022, AD-8: gh_for's GhPort is armed with gh_ms and routes its dropped records to the log", function()
    local page = fixture("gh/index_page_2.json")
    page.data.repository.pullRequests.nodes[1].number = "x"
    gh.scenario({ responses = { LookoutViewer = viewer_answer("octocat"), LookoutOpenPrs = { stdout = page, repeats = true } } })
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-gh-for"))
    local since = #p.log.entries()
    value_of(answer(function(cb)
      p.gh_for(PARENT).open_prs(5, cb)
    end, "gh_for.open_prs"), "gh_for.open_prs")
    local armed = armed_since(p, since)
    eq(TIMEOUTS.gh_ms, armed.LookoutOpenPrs, vim.inspect(armed))
    for op, ms in pairs(armed) do
      eq(TIMEOUTS.gh_ms, ms, op .. " was armed with " .. tostring(ms))
    end
    for _, c in ipairs(calls_of("LookoutOpenPrs")) do
      eq({ "upstream", "ports" }, { c.variables.owner, c.variables.name })
    end
    local notes = p.log.notes()
    eq(1, #notes, vim.inspect(notes))
    truthy(notes[1].line:find("gh LookoutOpenPrs dropped pr x: ", 1, true), notes[1].line)
  end)

  it("AD-12: log(line) keeps one clean line per note with its time, the newest CAPACITY, answering copies; entries() is the process ring", function()
    local log = require("lookout.core.log")
    local p = ports().session_ports(config())
    world.set_time(5000)
    p.log("refetch\nfailed\27[2J for #7")
    local first = p.log.notes()
    eq(1, #first)
    eq(5000, first[1].at)
    eq(nil, first[1].line:find("[%c]"), "a control character kept: " .. vim.inspect(first[1].line))
    truthy(first[1].line:find("refetch failed", 1, true), first[1].line)
    for i = 1, log.CAPACITY + 4 do
      p.log("note " .. i)
    end
    local notes = p.log.notes()
    eq(log.CAPACITY, #notes)
    eq("note 5", notes[1].line)
    eq("note " .. (log.CAPACITY + 4), notes[#notes].line)
    notes[1].line = "changed"
    eq("note 5", p.log.notes()[1].line)
    eq(require("lookout.shell.process").entries(), p.log.entries())
  end)

  it("FR-032: a defect in a call of git or gh is one note, with its traceback", function()
    local broken = require("shell.support.broken_process")
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-defect"))
    p.bind_repo(PARENT)
    broken.with_broken_process(function()
      broken.outcome(p.git.worktree_list, "worktree_list")
      broken.outcome(p.gh.viewer, "viewer")
    end)
    local notes = p.log.notes()
    eq(2, #notes, vim.inspect(notes))
    for _, n in ipairs(notes) do
      truthy(n.line:find("boom", 1, true) and n.line:find("stack traceback", 1, true), n.line)
    end
  end)

  it("line_log makes a plain function of a LogPort", function()
    local p = ports().session_ports(config())
    local log = ports().line_log(p.log)
    eq("function", type(log))
    log("one")
    eq({ "one" }, vim.tbl_map(function(n)
      return n.line
    end, p.log.notes()))
  end)

  it("each SessionPorts keeps its own notes", function()
    local a, b = ports().session_ports(config()), ports().session_ports(config())
    a.log("only in a")
    eq(1, #a.log.notes())
    eq(0, #b.log.notes())
  end)
end)

-- session_ports: binding -------------------------------------------------------------------------------

describe("shell/ports binding", function()
  it("a port used before its binding is the caller's bug, raised naming the binding", function()
    local p = ports().session_ports(config())
    raises("bind_dir", function()
      p.git.facts(function() end)
    end)
    raises("bind_dir", function()
      p.gh_for(ORIGIN)
    end)
    raises("bind_dir", function()
      p.bind_repo(PARENT)
    end)
    p.bind_dir(world.tmpdir("ports-early"))
    raises("bind_repo", function()
      p.gh.viewer(function() end)
    end)
  end)

  it("bind_dir and bind_repo bind once: the same value again is a no-op, another raises", function()
    local r = new_repo()
    local p = ports().session_ports(config())
    p.bind_dir(r.dir)
    p.bind_dir(r.dir)
    raises("already bound", function()
      p.bind_dir(world.tmpdir("elsewhere"))
    end)
    p.bind_repo(PARENT)
    p.bind_repo(vim.deepcopy(PARENT))
    raises("already bound", function()
      p.bind_repo(ORIGIN)
    end)
    eq(r:rev("main"), value_of(answer(function(cb)
      p.git.resolve_rev("HEAD", cb)
    end, "git.resolve_rev"), "git.resolve_rev"))
  end)

  it("bind_dir keys the directory itself: a trailing slash, a `..` detour or a symlink to it is the same directory", function()
    local r = new_repo()
    local p = ports().session_ports(config())
    p.bind_dir(r.dir .. "/")
    p.bind_dir(r.dir)
    p.bind_dir(vim.fs.joinpath(r.dir, "src", ".."))
    local link = vim.fs.joinpath(world.tmpdir("ports-link"), "repo")
    truthy(vim.uv.fs_symlink(r.dir, link), "could not create a symlink")
    p.bind_dir(link)
    raises("already bound", function()
      p.bind_dir(vim.fs.joinpath(r.dir, "src"))
    end)
    eq(r:rev("main"), value_of(answer(function(cb)
      p.git.resolve_rev("HEAD", cb)
    end, "git.resolve_rev"), "git.resolve_rev"))
  end)

  it("bind_repo keys the repository case-insensitively, as GitHub names it", function()
    local p = ports().session_ports(config())
    p.bind_dir(world.tmpdir("ports-case"))
    p.bind_repo(PARENT)
    p.bind_repo({ host = "GitHub.com", owner = "Upstream", name = "PORTS" })
    raises("already bound", function()
      p.bind_repo(ORIGIN)
    end)
  end)

  it("two SessionPorts bind two directories independently", function()
    local r1, r2 = new_repo(), new_repo()
    r2:commit({ ["b.txt"] = "b\n" }, "only in the second")
    local a, b = ports().session_ports(config()), ports().session_ports(config())
    a.bind_dir(r1.dir)
    b.bind_dir(r2.dir)
    eq(r1:rev("main"), value_of(answer(function(cb)
      a.git.resolve_rev("HEAD", cb)
    end, "a: resolve_rev"), "a: resolve_rev"))
    eq(r2:rev("main"), value_of(answer(function(cb)
      b.git.resolve_rev("HEAD", cb)
    end, "b: resolve_rev"), "b: resolve_rev"))
  end)

  it("git and gh carry every GitPort and GhPort method from the start, for the binding to answer", function()
    local p = ports().session_ports(config())
    local git_keys, gh_keys = vim.tbl_keys(p.git), vim.tbl_keys(p.gh)
    table.sort(git_keys)
    table.sort(gh_keys)
    eq(GIT_METHODS, git_keys)
    eq(GH_METHODS, gh_keys)
  end)

  it("git and gh carry exactly the real adapters' methods, so none is out of reach once bound", function()
    local p = ports().session_ports(config())
    local dir = world.tmpdir("ports-shape")
    local real_git = require("lookout.shell.git").new(dir, TIMEOUTS, function() end, function() end)
    local real_gh = require("lookout.shell.gh").new({ cwd = dir, repo = PARENT, on_dropped = function() end, log = function() end }, TIMEOUTS)
    eq(sorted_keys(real_git), sorted_keys(p.git))
    eq(sorted_keys(real_gh), sorted_keys(p.gh))
  end)

  it("git, gh and local_git carry exactly the GitPort, GhPort and LocalGitPort types/overlay.lua declares", function()
    local p = ports().session_ports(config())
    eq(declared("lookout.GitPort"), sorted_keys(p.git), "GitPort")
    eq(declared("lookout.GhPort"), sorted_keys(p.gh), "GhPort")
    eq(declared("lookout.LocalGitPort"), sorted_keys(ports().local_git(p.git)), "LocalGitPort")
    eq(GIT_METHODS, declared("lookout.GitPort"), "this spec's GIT_METHODS")
    eq(GH_METHODS, declared("lookout.GhPort"), "this spec's GH_METHODS")
    eq(LOCAL_METHODS, declared("lookout.LocalGitPort"), "this spec's LOCAL_METHODS")
  end)

  it("an adapter lacking a port method is the caller's bug, raised at the binding naming it, not at a later call", function()
    local real = require("lookout.shell.git")
    package.loaded["lookout.shell.git"] = {
      new = function(...)
        local adapter = real.new(...)
        adapter.rev_list_count = nil
        return adapter
      end,
    }
    package.loaded["lookout.shell.ports"] = nil
    local done, e = xpcall(function()
      local p = require("lookout.shell.ports").session_ports(config())
      raises("shell/ports: git has no method rev_list_count", function()
        p.bind_dir(world.tmpdir("ports-drift"))
      end)
    end, debug.traceback)
    package.loaded["lookout.shell.git"] = nil
    package.loaded["lookout.shell.ports"] = nil
    if not done then
      error(e, 0)
    end
  end)
end)

-- local_git ----------------------------------------------------------------------------------------

describe("shell/ports local_git", function()
  it("AD-22: answers exactly LocalGitPort's methods, each the given git's, so no object read or fetch is reachable", function()
    local fake = {}
    for _, m in ipairs(GIT_METHODS) do
      fake[m] = function() end
    end
    local lg = ports().local_git(fake)
    local keys = vim.tbl_keys(lg)
    table.sort(keys)
    eq(LOCAL_METHODS, keys)
    for _, m in ipairs(LOCAL_METHODS) do
      truthy(lg[m] == fake[m], m .. " is not the given git's")
    end
  end)

  it("a git lacking one of LocalGitPort's methods is the caller's bug, raised naming it", function()
    local fake = {}
    for _, m in ipairs(LOCAL_METHODS) do
      fake[m] = function() end
    end
    fake.hash_object = nil
    raises("hash_object", function()
      ports().local_git(fake)
    end)
  end)

  it("over session_ports' git, facts answers the bound repository's GitFacts", function()
    local r = new_repo()
    local p = ports().session_ports(config())
    local lg = ports().local_git(p.git)
    p.bind_dir(r.dir)
    local facts = value_of(answer(lg.facts, "facts"), "facts")
    eq(vim.uv.fs_realpath(r.dir), facts.toplevel)
    eq({ kind = "branch", name = "main", oid = r:rev("main") }, facts.head)
  end)
end)
