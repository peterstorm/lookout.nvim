-- shell/git: the GitPort adapter (AD-8, AD-22, NFR-022, FR-074's classification half) over the real git,
-- behind the logging shim (tests/support/bin/git), in temp repositories whose bare origin carries
-- refs/pull/<n>/head. A case of the port builds it with `git.new(dir, timeouts, on_dropped, log)`; one of version,
-- which needs no repository, calls the module. Every call answers its callback once with a lookout.Result
-- and runs only argv that core/gitcmd builds.
--
-- The world (one template, copied per testcase):
--   * work, branch main: `base` adds src/app.lua (10 lines), gen.lua and lock.json (their
--     linguist-generated attribute set and unset by .gitattributes) and old.txt; `tip` changes line 3
--     of src/app.lua, renames old.txt to new.txt and adds added.txt. main is pushed; origin/HEAD names
--     main. A second remote, `up.stream`, follows origin.
--   * origin: PR #1's head on `tip`, changing src/app.lua's line 5, at refs/pull/1/head. The working
--     repository lacks it until the adapter fetches it, so a read naming it is a missing object.
--
-- How git's output and exits are read (framing, CRLF, NUL fields, renames and copies, unborn and detached
-- HEAD, version reports, a commit probe's exit, malformed output) is core/git_parse's, decided from plain
-- strings in tests/core/git_parse_spec.lua (AD-2). This spec covers what only a process shows: the exits
-- real git gives, timeouts, object_missing probes, and each method's effect on a real repository.
--
-- Output git never prints (a diff section naming no path) comes from a stand-in executable the shim runs in
-- place of the real git (`with_git_answering`). A slow git comes from the shim delaying the real git
-- (`world.slow_git`) or, for version, from a stand-in (`with_git_running`). A refusal git does print comes
-- from the real git, told by its own test switch that the repository belongs to another user, or from a
-- repository whose format it does not know. A defect, which no git can cause, is raised in place of a
-- function the flow calls (support.patch).

local patch = require("support.patch")
local world = require("support.world")
local repo = require("support.repo")

local WAIT = world.WAIT_MS
local TIMEOUTS = { fetch_ms = 4321, git_ms = 3210 }

local function app_lines(changed)
  local out = {}
  for i = 1, 10 do
    out[i] = changed[i] or ("line %d"):format(i)
  end
  return out
end

local function text(lines)
  return table.concat(lines, "\n") .. "\n"
end

local BASE_APP = app_lines({})
local TIP_APP = app_lines({ [3] = "line 3 at tip" })
local PR_APP = app_lines({ [3] = "line 3 at tip", [5] = "line 5 in PR #1" })

local function build(r)
  r:commit({
    ["src/app.lua"] = text(BASE_APP),
    ["gen.lua"] = "return {}\n",
    ["lock.json"] = "{}\n",
    ["old.txt"] = "a file that moves\nwith two lines\n",
    [".gitattributes"] = "gen.lua linguist-generated\nlock.json -linguist-generated\n",
  }, "base")
  r:git({ "mv", "old.txt", "new.txt" })
  r:commit({ ["src/app.lua"] = text(TIP_APP), ["added.txt"] = "new\n" }, "tip of main")
  r:push("main")
  r:git({ "remote", "set-head", "origin", "main" })
  r:add_remote("up.stream")
  r:pr_head(1, { base = "main", files = { ["src/app.lua"] = text(PR_APP) }, message = "PR one" })
end

---@class git_spec.World
---@field r lookout.test.Repo
---@field base string
---@field tip string
---@field pr string   PR #1's head, in the origin only
---@field common string  the git common directory, resolved

---@return git_spec.World
local function new_world()
  local r = world.template("shell-git", build)
  return {
    r = r,
    base = r:rev("main~1"),
    tip = r:rev("main"),
    pr = vim.trim(r:origin_git({ "rev-parse", "refs/pull/1/head" })),
    common = assert(vim.uv.fs_realpath(r.dir .. "/.git")),
  }
end

local logged = {} ---@type string[]  what every port here logged since a defect case began

---@param dir string
---@param timeouts { fetch_ms: integer, git_ms: integer }?
---@param on_dropped lookout.GitOnDropped?  default: ignored (only the dropped-section case reads it)
---@return lookout.GitPort
local function port(dir, timeouts, on_dropped)
  return require("lookout.shell.git").new(dir, timeouts or TIMEOUTS, on_dropped or function() end, function(line)
    logged[#logged + 1] = line
  end)
end

---Calls `start(cb)`, waits for its answer and checks it was the only one so far, given outside a fast
---event; returns the lookout.Result.
---@param start fun(cb: fun(r: lookout.Result))
---@param what string
---@param ms integer?
---@return lookout.Result
local function answer(start, what, ms)
  local answers = {}
  start(function(r)
    answers[#answers + 1] = { result = r, fast = vim.in_fast_event() }
  end)
  await(function()
    return #answers > 0
  end, ms or WAIT, what)
  eq(1, #answers, what .. ": answers")
  eq(false, answers[1].fast, what .. ": answered inside a fast event")
  return answers[1].result
end

---`r`'s value; fails naming `what` unless `r` is an ok Result.
local ok = require("support.results").value_of

-- NFR-001 and NFR-022 bounds, scaled for a loaded host (support/budget.lua)
local budget = require("support.budget")

---@param r lookout.Result
---@param kind lookout.ErrorKind
---@param what string
---@return lookout.Error
local function failed(r, kind, what)
  truthy(type(r) == "table" and r.ok == false, what .. " answered " .. vim.inspect(r))
  eq(kind, r.error.kind, what .. ": error kind (" .. vim.inspect(r.error) .. ")")
  return r.error
end

---`start`'s one answer, shown to be ok: its value. (A call with a timeout of its own uses `answer`.)
---@param start fun(cb: fun(r: lookout.Result))
---@param what string
---@return any
local function ok_of(start, what)
  return ok(answer(start, what), what)
end

---`start`'s one answer, shown to be an error of `kind`: the error.
---@param start fun(cb: fun(r: lookout.Result))
---@param kind lookout.ErrorKind
---@param what string
---@return lookout.Error
local function failed_of(start, kind, what)
  return failed(answer(start, what), kind, what)
end

local function real(dir)
  return assert(vim.uv.fs_realpath(dir))
end

local function ref_of(r, ref)
  local out = r:query({ "for-each-ref", "--format=%(objectname)", ref })
  local oid = vim.trim(out)
  return oid ~= "" and oid or nil
end

---The blob id git stores for `file` in commit `rev`.
---@param r lookout.test.Repo
---@param rev string
---@param file string
---@return string
local function stored(r, rev, file)
  return vim.trim(r:query({ "rev-parse", "--verify", rev .. ":" .. file }))
end

---The diff_files answer from `base` to `head` (nil: the working tree), sorted by path.
---@param dir string
---@param base string
---@param head string?
---@return lookout.FileChange[]
local function changed_files(dir, base, head)
  local changes = ok_of(function(cb)
    port(dir).diff_files(base, head, cb)
  end, ("diff_files %s..%s"):format(base, head or "working tree"))
  table.sort(changes, function(a, b)
    return a.path < b.path
  end)
  return changes
end

-- The stand-in git harness (support.fake_git): the environment set and restored however a body ends
-- (before the after-each checks run git themselves), and the shim's LOOKOUT_REAL_GIT stand-ins.
local fake_git = require("support.fake_git")
local with_env, with_git_answering, with_git_running = fake_git.with_env, fake_git.with_git_answering, fake_git.with_git_running

local REVIEWED = "refs/lookout/reviewed/1"

---Runs `body` with the port of a server on this machine that answers every HTTP request 401, as GitHub does
---without a login.
---@param body fun(port: integer)
local function with_login_server(body)
  local server = assert(vim.uv.new_tcp())
  local clients = {}
  assert(server:bind("127.0.0.1", 0))
  assert(server:listen(8, function()
    local client = assert(vim.uv.new_tcp())
    clients[#clients + 1] = client
    server:accept(client)
    local got = ""
    client:read_start(function(_, data)
      got = got .. (data or "")
      if data and got:find("\r\n\r\n", 1, true) then
        got = ""
        client:write('HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm="GitHub"\r\nContent-Length: 0\r\n\r\n')
      end
    end)
  end))
  local done, raised = xpcall(body, debug.traceback, assert(server:getsockname()).port)
  for _, handle in ipairs(vim.list_extend({ server }, clients)) do
    handle:close()
  end
  assert(done, raised)
end

---update_ref of REVIEWED through `git`: `update(new, old)` answers the raw lookout.Result, for the caller
---to read with ok or failed.
---@param git lookout.GitPort
---@return fun(new: string, old: string?): lookout.Result
local function updater(git)
  return function(new, old)
    return answer(function(cb)
      git.update_ref(REVIEWED, new, old, cb)
    end, ("update_ref %s from %s"):format(new, old or "nothing"))
  end
end

---A refusal carrying git's exit status and what it said.
---@param e lookout.Error
---@param what string
local function carries_exit(e, what)
  truthy(vim.startswith(e.detail, "git exited 128: ") and #e.detail > #"git exited 128: ", what .. ": detail " .. e.detail)
end

-- facts ------------------------------------------------------------------------------------------------

describe("shell/git facts", function()
  it("answers GitFacts on a branch: real toplevel and common dir, HEAD, remotes in config order, remote HEADs", function()
    local w = new_world()
    local facts = ok_of(function(cb)
      port(w.r.dir .. "/src").facts(cb)
    end, "facts")
    eq(real(w.r.dir), facts.toplevel, "toplevel, from a subdirectory")
    eq(w.common, facts.common_dir, "common_dir")
    eq({ kind = "branch", name = "main", oid = w.tip }, facts.head, "head")
    eq({ { name = "origin", url = w.r.origin }, { name = "up.stream", url = w.r.root .. "/up.stream.git" } }, facts.remotes, "remotes")
    eq({ origin = "main" }, facts.remote_heads, "remote_heads")
  end)

  it("answers a repository with no commit and no remote: git's exit 1 from those reads is no failure", function()
    local r = repo.new({ initial = false })
    r:git({ "remote", "remove", "origin" })
    local facts = ok_of(function(cb)
      port(r.dir).facts(cb)
    end, "facts")
    eq({ kind = "unborn", name = "main" }, facts.head)
    eq({}, facts.remotes)
    eq({}, facts.remote_heads)
  end)

  it("a detached HEAD and a commit the repository lacks are answers: neither is logged as a failed run", function()
    local w = new_world()
    local wt = w.r:add_worktree("detached", w.base)
    local process = require("lookout.shell.process")
    local before = #process.entries()
    ok_of(function(cb)
      port(wt.dir).facts(cb)
    end, "facts")
    failed_of(function(cb)
      port(wt.dir).resolve_rev("no-such-branch", cb)
    end, "local_failed", "resolve_rev")
    local failed = vim.tbl_filter(function(e)
      return e.outcome ~= "ok"
    end, vim.list_slice(process.entries(), before + 1))
    eq({}, failed)
  end)

  it("answers a linked worktree's own toplevel and the shared common dir", function()
    local w = new_world()
    local wt = w.r:add_worktree("linked", w.base)
    local facts = ok_of(function(cb)
      port(wt.dir).facts(cb)
    end, "facts")
    eq(real(wt.dir), facts.toplevel)
    eq(w.common, facts.common_dir)
    eq({ kind = "detached", oid = w.base }, facts.head)
  end)

  it("answers not_git_repo for a directory outside any repository and for one that does not exist", function()
    local outside = world.tmpdir("not-a-repo")
    eq({ kind = "not_git_repo", cwd = outside }, failed_of(function(cb)
      port(outside).facts(cb)
    end, "not_git_repo", "facts outside"))
    local gone = outside .. "/missing"
    eq({ kind = "not_git_repo", cwd = gone }, failed_of(function(cb)
      port(gone).facts(cb)
    end, "not_git_repo", "facts in a missing directory"))
  end)

  it("answers not_git_repo inside a git directory and in a bare repository: neither is a work tree", function()
    local w = new_world()
    for _, dir in ipairs({ w.common, w.common .. "/refs", w.r.origin }) do
      eq({ kind = "not_git_repo", cwd = dir }, failed_of(function(cb)
        port(dir).facts(cb)
      end, "not_git_repo", "facts in " .. dir))
    end
  end)

  it("answers local_failed with git's exit, not not_git_repo, when git refuses the repository it found (safe.directory)", function()
    local w = new_world()
    local git = port(w.r.dir)
    with_env({ GIT_TEST_ASSUME_DIFFERENT_OWNER = "1" }, function()
      local e = failed_of(function(cb)
        git.facts(cb)
      end, "local_failed", "facts in a repository of another owner")
      eq("facts", e.op)
      carries_exit(e, "facts")
      for _, op in ipairs({ "worktree_state", "worktree_remove" }) do
        e = failed_of(function(cb)
          git[op](w.common .. "/lookout/worktrees/x-1", cb)
        end, "local_failed", op .. " in a repository of another owner")
        eq(op, e.op)
        carries_exit(e, op)
      end
    end)
  end)

  it("answers local_failed with git's exit for a repository git cannot read", function()
    local r = repo.new({ register = false })
    r:git({ "config", "core.repositoryformatversion", "99" })
    local e = failed_of(function(cb)
      port(r.dir).facts(cb)
    end, "local_failed", "facts in a repository of an unknown format")
    eq("facts", e.op)
    carries_exit(e, "facts")
  end)
end)

-- fetch and refs ---------------------------------------------------------------------------------------

describe("shell/git fetch and refs", function()
  it("fetches an object by id into refs/lookout/, then read_ref and list_refs see it", function()
    local w = new_world()
    local git = port(w.r.dir)
    ok_of(function(cb)
      git.fetch("origin", { { oid = w.pr, ref = "refs/lookout/pr/1" }, { oid = w.tip, ref = "refs/lookout/base/1" } }, cb)
    end, "fetch")
    eq(w.pr, ref_of(w.r, "refs/lookout/pr/1"), "the fetched ref")
    eq(w.pr, ok_of(function(cb)
      git.read_ref("refs/lookout/pr/1", cb)
    end, "read_ref"))
    eq({ { ref = "refs/lookout/base/1", oid = w.tip }, { ref = "refs/lookout/pr/1", oid = w.pr } }, ok_of(function(cb)
      git.list_refs("refs/lookout/", cb)
    end, "list_refs"))
    eq(nil, ok_of(function(cb)
      git.read_ref("refs/lookout/pr/10", cb)
    end, "read_ref absent"), "an absent ref reads as nil, never a ref under it")
  end)

  it("answers fetch_failed from the remote when the remote cannot serve the object", function()
    local w = new_world()
    local e = failed_of(function(cb)
      port(w.r.dir).fetch("origin", { { oid = ("ab"):rep(20), ref = "refs/lookout/pr/9" } }, cb)
    end, "fetch_failed", "fetch of an unknown object")
    eq("remote", e.from)
    eq("fetch", e.op)
    truthy(e.detail ~= "", "the detail says why")
    eq(nil, ref_of(w.r, "refs/lookout/pr/9"))
  end)

  it("says when git had no login for the remote's host, or was refused with it", function()
    local w = new_world()
    ---The failed fetch from a remote at `url`, git's output being `stderr` when given, else the real git's.
    local function failed_fetch(url, stderr)
      w.r:git({ "remote", "set-url", "origin", url })
      local function fetch()
        return failed_of(function(cb)
          port(w.r.dir).fetch("origin", { { oid = w.pr, ref = "refs/lookout/pr/1" } }, cb)
        end, "fetch_failed", "fetch from " .. url)
      end
      if not stderr then
        return fetch()
      end
      local process = require("lookout.shell.process")
      local e
      patch.with_patched(patch.field(process, "run", function(_, cb)
        vim.schedule(function()
          cb({ ok = true, value = { code = 128, stdout = "", stderr = stderr, timed_out = false } })
        end)
      end), function()
        e = fetch()
      end)
      return e
    end
    with_login_server(function(tcp_port)
      local here = ("127.0.0.1:%d"):format(tcp_port)
      for user, state in pairs({ [""] = "missing", ["bob@"] = "missing", ["bob:wrong@"] = "refused" }) do
        -- the real git's words, which name this machine's http URL
        local real = failed_fetch(("http://%s%s/lookout/demo.git"):format(user, here))
        eq(nil, real.git_login, "not an https remote")
        -- the same words about GitHub
        local said = real.detail:gsub("http://", "https://"):gsub(vim.pesc(here), "github.com")
        local e = failed_fetch("https://github.com/lookout/demo.git", said)
        eq({ host = "github.com", state = state }, e.git_login, said)
        truthy(e.detail:find("github.com", 1, true), "git's own words are kept: " .. e.detail)
      end
    end)
  end)

  it("NFR-022: a fetch past fetch_ms answers fetch_failed from the remote naming the timeout", function()
    local w = new_world()
    world.slow_git({ fetch = 1500 })
    local t0 = vim.uv.hrtime()
    local e = failed(answer(function(cb)
      port(w.r.dir, { fetch_ms = 300, git_ms = 3000 }).fetch("origin", { { oid = w.pr, ref = "refs/lookout/pr/1" } }, cb)
    end, "fetch", 2000), "fetch_failed", "a slow fetch")
    local ms = (vim.uv.hrtime() - t0) / 1e6
    eq("remote", e.from)
    truthy(e.detail:find("timed out after 300 ms", 1, true), "detail names the timeout: " .. e.detail)
    truthy(ms < budget.answer_bound(300, 600, 1500), ("answered after %.0f ms"):format(ms))
  end)

  it("update_ref creates, moves by compare-and-swap, and answers where the ref was when the swap misses", function()
    local w = new_world()
    local update = updater(port(w.r.dir))
    eq({ moved = true }, ok(update(w.base, nil), "created"))
    eq({ moved = false, now = w.base }, ok(update(w.tip, nil), "create when it exists"))
    eq({ moved = false, now = w.base }, ok(update(w.tip, w.tip), "old does not match"))
    eq({ moved = true }, ok(update(w.tip, w.base), "moved"))
    eq(w.tip, ref_of(w.r, REVIEWED))
  end)

  it("update_ref of an absent ref expected at old answers moved = false with no value now", function()
    local w = new_world()
    eq({ moved = false }, ok(updater(port(w.r.dir))(w.tip, w.base), "update_ref of an absent ref"))
    eq(nil, ref_of(w.r, REVIEWED))
  end)

  it("update_ref compares old in any case: a miss answers where the ref is, a refusal at old is local_failed", function()
    local w = new_world()
    local update = updater(port(w.r.dir))
    eq({ moved = true }, ok(update(w.base, nil), "created"))
    eq({ moved = false, now = w.base }, ok(update(w.tip, w.tip:upper()), "a miss"))
    eq({ moved = true }, ok(update(w.tip, w.base:upper()), "moved"))
    local e = failed(update(w.pr, w.tip:upper()), "local_failed", "update_ref to a missing object at old")
    eq("update_ref", e.op)
    eq(w.tip, ref_of(w.r, REVIEWED))
  end)

  it("update_ref answers local_failed when git refuses although the ref is at old", function()
    local w = new_world()
    local e = failed(updater(port(w.r.dir))(w.pr, nil), "local_failed", "update_ref to an object this repository lacks")
    eq("update_ref", e.op)
    eq(nil, ref_of(w.r, REVIEWED))
  end)

  it("delete_ref deletes at old, is done when the ref is already gone, and refuses another value", function()
    local w = new_world()
    local git = port(w.r.dir)
    w.r:git({ "update-ref", "refs/lookout/pr/1", w.tip })
    local e = failed_of(function(cb)
      git.delete_ref("refs/lookout/pr/1", w.base, cb)
    end, "local_failed", "delete_ref at another value")
    eq("delete_ref", e.op)
    eq(w.tip, ref_of(w.r, "refs/lookout/pr/1"), "kept")
    ok_of(function(cb)
      git.delete_ref("refs/lookout/pr/1", w.tip, cb)
    end, "delete_ref")
    eq(nil, ref_of(w.r, "refs/lookout/pr/1"), "deleted")
    ok_of(function(cb)
      git.delete_ref("refs/lookout/pr/1", w.tip, cb)
    end, "delete_ref of a ref already gone")
  end)

  it("refuses a ref outside refs/lookout/ as gitcmd's local_failed without running git", function()
    local w = new_world()
    world.git_log()
    local git = port(w.r.dir)
    local e = failed_of(function(cb)
      git.update_ref("refs/heads/main", w.base, w.tip, cb)
    end, "local_failed", "update_ref of a branch")
    eq("gitcmd.update_ref", e.op)
    e = failed_of(function(cb)
      git.fetch("origin", { { oid = w.pr, ref = "refs/heads/pr" } }, cb)
    end, "local_failed", "fetch into a branch")
    eq("gitcmd.fetch", e.op)
    eq({}, world.git_calls(), "git calls")
    eq(w.tip, w.r:rev("main"))
  end)

  it("resolve_rev resolves a branch or a full id to the commit, and answers local_failed naming one it cannot", function()
    local w = new_world()
    local git = port(w.r.dir)
    eq(w.tip, ok_of(function(cb)
      git.resolve_rev("main", cb)
    end, "resolve_rev main"))
    eq(w.base, ok_of(function(cb)
      git.resolve_rev(w.base:upper(), cb)
    end, "resolve_rev full"))
    eq(w.base, ok_of(function(cb)
      git.resolve_rev(w.base:sub(1, 10), cb)
    end, "resolve_rev short"))
    local e = failed_of(function(cb)
      git.resolve_rev("no-such-branch", cb)
    end, "local_failed", "resolve_rev unknown")
    eq("resolve_rev", e.op)
    truthy(e.detail:find("no-such-branch", 1, true), "names the revision: " .. e.detail)
    e = failed_of(function(cb)
      git.resolve_rev("--upload-pack=x", cb)
    end, "local_failed", "resolve_rev of an option")
    eq("resolve_rev", e.op)
  end)
end)

-- object reads -------------------------------------------------------------------------------------------

describe("shell/git object reads", function()
  it("merge_base, rev_list_count and is_ancestor answer the commit graph", function()
    local w = new_world()
    local git = port(w.r.dir)
    w.r:git({ "update-ref", "refs/lookout/pr/1", w.tip })
    eq(w.base, ok_of(function(cb)
      git.merge_base(w.base, w.tip, cb)
    end, "merge_base"))
    eq(1, ok_of(function(cb)
      git.rev_list_count(w.base, w.tip, cb)
    end, "rev_list_count"))
    eq(true, ok_of(function(cb)
      git.is_ancestor(w.base, w.tip, cb)
    end, "is_ancestor"))
    eq(false, ok_of(function(cb)
      git.is_ancestor(w.tip, w.base, cb)
    end, "is_ancestor reversed"))
  end)

  it("diff answers FileDiffs between commits and against the working tree", function()
    local w = new_world()
    local git = port(w.r.dir)
    local files = ok_of(function(cb)
      git.diff(w.base, w.tip, { "src/app.lua" }, 0, cb)
    end, "diff")
    eq(1, #files)
    eq("src/app.lua", files[1].path)
    eq("M", files[1].status)
    eq({ { old_start = 3, old_count = 1, new_start = 3, new_count = 1, old_lines = { "line 3" }, new_lines = { "line 3 at tip" } } }, files[1].hunks)
    w.r:write({ ["src/app.lua"] = text(app_lines({ [3] = "line 3 at tip", [9] = "unsaved nine" })) })
    local worktree = ok_of(function(cb)
      git.diff(w.tip, nil, {}, 3, cb)
    end, "diff to the working tree")
    eq(1, #worktree)
    eq({ "line 9" }, vim.tbl_filter(function(l)
      return l == "line 9"
    end, worktree[1].hunks[1].old_lines))
  end)

  it("diff_files answers each changed file with its status and blob at head, a rename naming where it came from", function()
    local w = new_world()
    eq({
      { path = "added.txt", status = "A", blob = stored(w.r, w.tip, "added.txt") },
      { path = "new.txt", previous_path = "old.txt", status = "R", blob = stored(w.r, w.tip, "new.txt") },
      { path = "src/app.lua", status = "M", blob = stored(w.r, w.tip, "src/app.lua") },
    }, changed_files(w.r.dir, w.base, w.tip))
  end)

  it("diff_files names the blob git stores for a file without a final newline, with CRLF endings and binary", function()
    local r = repo.new()
    local base = r:commit({ ["crlf.txt"] = "one\r\n", ["kept.txt"] = "kept\n" }, "base")
    local bytes = {
      ["no-newline.txt"] = "the last line has no newline",
      ["crlf.txt"] = "one\r\ntwo\r\n",
      ["image.bin"] = "\137PNG\r\n\26\n\0\0\0\rIHDR\0\255\254",
    }
    local head = r:commit(bytes, "bytes git stores as they are")
    local changes = changed_files(r.dir, base, head)
    eq({ "crlf.txt", "image.bin", "no-newline.txt" }, vim.tbl_map(function(c)
      return c.path
    end, changes))
    for _, change in ipairs(changes) do
      eq(stored(r, head, change.path), change.blob, change.path .. ": the blob git stores")
      local of_bytes = vim.trim(r:query({ "hash-object", "--stdin" }, { stdin = bytes[change.path] }))
      eq(of_bytes, change.blob, change.path .. ": the id of its exact bytes")
    end
  end)

  it("diff_files names the head side's blob for an edited rename and a copy, and no blob for a deleted file", function()
    local r = repo.new()
    local function numbered(prefix, extra)
      return table.concat(vim.tbl_map(function(i)
        return prefix .. i
      end, vim.fn.range(1, 20)), "\n") .. "\n" .. (extra or "")
    end
    local base = r:commit({ ["old.txt"] = numbered("old "), ["src.txt"] = numbered("src "), ["gone.txt"] = "gone\n" }, "base")
    r:git({ "mv", "old.txt", "moved.txt" })
    local head = r:commit({
      ["moved.txt"] = numbered("old ", "edited after the move\n"),
      ["copy.txt"] = numbered("src "),
      ["src.txt"] = numbered("src ", "edited, so it can be a copy's source\n"),
      ["gone.txt"] = false,
    }, "move, copy, delete")
    eq({
      { path = "copy.txt", previous_path = "src.txt", status = "C", blob = stored(r, head, "copy.txt") },
      { path = "gone.txt", status = "D" },
      { path = "moved.txt", previous_path = "old.txt", status = "R", blob = stored(r, head, "moved.txt") },
      { path = "src.txt", status = "M", blob = stored(r, head, "src.txt") },
    }, changed_files(r.dir, base, head))
    truthy(stored(r, head, "moved.txt") ~= stored(r, base, "old.txt"), "the rename's two sides differ")
  end)

  it("diff_files names no blob against the working tree, also for a staged file git prints an id for", function()
    local w = new_world()
    w.r:write({ ["src/app.lua"] = "unsaved\n", ["added.txt"] = "staged\n", ["gen.lua"] = false })
    w.r:git({ "add", "added.txt" })
    local raw = w.r:query({ "diff", "--raw", "--no-abbrev", w.tip, "--", "added.txt" })
    local printed = raw:match("^:%d+ %d+ %x+ (%x+) M\t")
    truthy(printed and not printed:find("^0+$"), "git names the staged file's id: " .. raw)
    eq({
      { path = "added.txt", status = "M" },
      { path = "gen.lua", status = "D" },
      { path = "src/app.lua", status = "M" },
    }, changed_files(w.r.dir, w.tip, nil))
  end)

  it("show answers a file's lines at a commit, and local_failed for a path the commit lacks", function()
    local w = new_world()
    local git = port(w.r.dir)
    eq(BASE_APP, ok_of(function(cb)
      git.show(w.base, "src/app.lua", cb)
    end, "show"))
    local e = failed_of(function(cb)
      git.show(w.base, "added.txt", cb)
    end, "local_failed", "show of a path the commit lacks")
    eq("show", e.op)
  end)

  it("show reads the blob with git show --no-textconv, its bytes unfiltered by a textconv or smudge driver", function()
    local w = new_world()
    w.r:write({ [".git/info/attributes"] = "* diff=shout filter=shout\n" })
    w.r:git({ "config", "diff.shout.textconv", "sed s/^/TEXTCONV:/" })
    w.r:git({ "config", "filter.shout.smudge", "sed s/^/SMUDGE:/" })
    world.git_log()
    eq(BASE_APP, ok_of(function(cb)
      port(w.r.dir).show(w.base, "src/app.lua", cb)
    end, "show"))
    local reads = vim.tbl_filter(function(c)
      return vim.tbl_contains(c.argv, w.base .. ":src/app.lua")
    end, world.git_calls())
    eq(1, #reads, "one blob read: " .. vim.inspect(reads))
    eq("show", reads[1].sub, "the blob read runs as git show")
    truthy(vim.tbl_contains(reads[1].argv, "--no-textconv"), vim.inspect(reads[1].argv))
    eq({}, world.git_calls("cat-file"), "no cat-file run")
  end)

  it("log answers the range's commits newest first, with parents, author, time and subject", function()
    local w = new_world()
    local git = port(w.r.dir)
    local commits = ok_of(function(cb)
      git.log(w.base .. ".." .. w.tip, {}, cb)
    end, "log")
    eq(1, #commits)
    eq(w.tip, commits[1].sha)
    eq({ w.base }, commits[1].parents)
    eq("tip of main", commits[1].subject)
    eq("Lookout Test", commits[1].author)
    eq(tonumber(vim.trim(w.r:query({ "log", "-1", "--format=%ct", w.tip }))), commits[1].at)
    local all = ok_of(function(cb)
      git.log(w.tip, { max_count = 2 }, cb)
    end, "log max_count")
    eq({ w.tip, w.base }, vim.tbl_map(function(c)
      return c.sha
    end, all))
  end)

  it("blame_line answers git's porcelain for one line, at a commit or over given contents", function()
    local w = new_world()
    local git = port(w.r.dir)
    local at_tip = ok_of(function(cb)
      git.blame_line(w.tip, "src/app.lua", 3, nil, cb)
    end, "blame_line")
    truthy(vim.startswith(at_tip[1], w.tip .. " 3 3 1"), "blames the tip: " .. vim.inspect(at_tip))
    local contents = vim.deepcopy(TIP_APP)
    contents[4] = "an unsaved edit"
    local edited = ok_of(function(cb)
      git.blame_line(nil, "src/app.lua", 4, contents, cb)
    end, "blame_line with contents")
    truthy(vim.startswith(edited[1], ("0"):rep(40) .. " 4 4 1"), "an unsaved line is not committed yet: " .. vim.inspect(edited))
    eq("\tan unsaved edit", edited[#edited])
  end)

  it("check_attr answers true for generated, false for unset, and leaves unspecified paths out", function()
    local w = new_world()
    local git = port(w.r.dir)
    eq({ ["gen.lua"] = true, ["lock.json"] = false }, ok_of(function(cb)
      git.check_attr(w.tip, { "gen.lua", "lock.json", "src/app.lua" }, cb)
    end, "check_attr"))
    eq({}, ok_of(function(cb)
      git.check_attr(w.tip, {}, cb)
    end, "check_attr of no paths"))
  end)

  it("FR-074: each read naming a commit the repository lacks answers object_missing with that commit", function()
    local w = new_world()
    local git = port(w.r.dir)
    local reads = {
      merge_base = function(cb)
        git.merge_base(w.tip, w.pr, cb)
      end,
      diff = function(cb)
        git.diff(w.tip, w.pr, {}, 0, cb)
      end,
      diff_files = function(cb)
        git.diff_files(w.pr, nil, cb)
      end,
      show = function(cb)
        git.show(w.pr, "src/app.lua", cb)
      end,
      rev_list_count = function(cb)
        git.rev_list_count(w.tip, w.pr, cb)
      end,
      is_ancestor = function(cb)
        git.is_ancestor(w.pr, w.tip, cb)
      end,
      log = function(cb)
        git.log(w.tip .. ".." .. w.pr, {}, cb)
      end,
      blame_line = function(cb)
        git.blame_line(w.pr, "src/app.lua", 1, nil, cb)
      end,
      check_attr = function(cb)
        git.check_attr(w.pr, { "gen.lua" }, cb)
      end,
    }
    for name, read in pairs(reads) do
      eq({ kind = "object_missing", sha = w.pr }, failed_of(read, "object_missing", name), name)
    end
  end)

  it("FR-074: once fetched, the same reads answer", function()
    local w = new_world()
    local git = port(w.r.dir)
    ok_of(function(cb)
      git.fetch("origin", { { oid = w.pr, ref = "refs/lookout/pr/1" } }, cb)
    end, "fetch")
    eq(PR_APP, ok_of(function(cb)
      git.show(w.pr, "src/app.lua", cb)
    end, "show"))
    eq(w.tip, ok_of(function(cb)
      git.merge_base(w.tip, w.pr, cb)
    end, "merge_base"))
  end)

  it("NFR-022: a local command past git_ms answers local_failed naming the timeout, not object_missing", function()
    local w = new_world()
    world.slow_git({ show = 1000 })
    local t0 = vim.uv.hrtime()
    local e = failed(answer(function(cb)
      port(w.r.dir, { fetch_ms = 3000, git_ms = 200 }).show(w.pr, "src/app.lua", cb)
    end, "show", 1500), "local_failed", "a slow show")
    local ms = (vim.uv.hrtime() - t0) / 1e6
    eq("show", e.op)
    truthy(e.detail:find("timed out after 200 ms", 1, true), "detail names the timeout: " .. e.detail)
    truthy(ms < budget.answer_bound(200, 500, 1000), ("answered after %.0f ms"):format(ms))
  end)

  it("NFR-022: check_attr answers its commit probe past git_ms as local_failed, and reads no attributes", function()
    local w = new_world()
    world.git_log()
    world.slow_git({ ["rev-parse"] = 1000 })
    local e = failed(answer(function(cb)
      port(w.r.dir, { fetch_ms = 3000, git_ms = 200 }).check_attr(w.tip, { "gen.lua" }, cb)
    end, "check_attr", 1500), "local_failed", "check_attr whose probe timed out")
    eq("check_attr", e.op)
    truthy(e.detail:find("timed out after 200 ms", 1, true), "detail names the timeout: " .. e.detail)
    world.slow_git(nil)
    eq({}, world.git_calls("check-attr"), "attributes read although the commit was never found")
  end)
end)

-- refusals before and after git ----------------------------------------------------------------------------

describe("shell/git refusals", function()
  it("diff leaves out a section naming no path, answers the rest, and reports it to on_dropped, never its body", function()
    local SHA = ("ab"):rep(20)
    local reported = {}
    local git = port(world.tmpdir("fake-git-cwd"), nil, function(op, dropped)
      reported[#reported + 1] = { op = op, dropped = dropped }
    end)
    local diff = table.concat({
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1 +1 @@",
      "-a",
      "+b",
      'diff --git "unclosed\27[31m',
      "+a secret body line",
      "",
    }, "\n")
    with_git_answering(diff, function()
      local files = ok_of(function(cb)
        git.diff(SHA, SHA, {}, 0, cb)
      end, "diff with a pathless section")
      eq({ "x" }, vim.tbl_map(function(f)
        return f.path
      end, files))
    end)
    eq({ { op = "diff", dropped = { { section = 2, header = 'diff --git "unclosed[31m', reason = "names no path" } } } }, reported)
    with_git_answering("diff --git a/x b/x\n--- a/x\n+++ b/x\n", function()
      ok_of(function(cb)
        git.diff(SHA, SHA, {}, 0, cb)
      end, "diff without a pathless section")
    end)
    eq(1, #reported, "nothing dropped, nothing reported")
  end)

  it("raises on a git.new without on_dropped or log, a caller's bug", function()
    local new = require("lookout.shell.git").new
    local dir = world.tmpdir("no-repo")
    local function given() end
    truthy(not pcall(new, dir, TIMEOUTS, nil, given), "on_dropped missing")
    truthy(not pcall(new, dir, TIMEOUTS, "not a function", given), "on_dropped not callable")
    truthy(not pcall(new, dir, TIMEOUTS, given), "log missing")
    truthy(not pcall(new, dir, TIMEOUTS, given, setmetatable({}, { __call = given })), "a callable table as log")
    truthy(pcall(new, dir, TIMEOUTS, given, given), "a well-formed call raised")
  end)

  it("refuses contents that are not lines and a body that is not text as local_failed, without running git", function()
    local w = new_world()
    world.git_log()
    local git = port(w.r.dir)
    for _, contents in ipairs({ { 1, 2 }, "line 1", { a = "line 1" } }) do
      local e = failed_of(function(cb)
        git.blame_line(nil, "src/app.lua", 1, contents, cb)
      end, "local_failed", "blame_line over " .. vim.inspect(contents))
      eq("blame_line", e.op)
    end
    for _, body in ipairs({ 42, { "x" } }) do
      local e = failed_of(function(cb)
        git.hash_object(body, cb)
      end, "local_failed", "hash_object of " .. vim.inspect(body))
      eq("hash_object", e.op)
    end
    eq({}, world.git_calls(), "git calls")
  end)

  it("worktree_remove and worktree_state outside any work tree answer local_failed naming the directory", function()
    local outside = world.tmpdir("no-repo")
    local git = port(outside)
    for _, op in ipairs({ "worktree_remove", "worktree_state" }) do
      local e = failed_of(function(cb)
        git[op](outside .. "/lookout/worktrees/x-1", cb)
      end, "local_failed", op .. " outside a work tree")
      eq(op, e.op)
      truthy(e.detail:find(outside, 1, true), op .. ": detail names the directory: " .. e.detail)
    end
  end)
end)

-- private worktrees and the rest of LocalGitPort ----------------------------------------------------------

describe("shell/git private worktrees", function()
  it("adds a detached worktree under <common>/lookout/worktrees, lists it, tells clean from dirty, removes it", function()
    local w = new_world()
    local git = port(w.r.dir)
    local dir = w.common .. "/lookout/worktrees/github.com_o_n-1"
    ok_of(function(cb)
      git.worktree_add(dir, w.base, cb)
    end, "worktree_add")
    local listed = ok_of(function(cb)
      git.worktree_list(cb)
    end, "worktree_list")
    eq({ { dir = real(w.r.dir), head = w.tip, prunable = false }, { dir = dir, head = w.base, prunable = false } }, listed)
    eq("clean", ok_of(function(cb)
      git.worktree_state(dir, cb)
    end, "worktree_state"))
    require("support.files").write(dir .. "/scratch.txt", "dirty\n")
    eq("changed", ok_of(function(cb)
      git.worktree_state(dir, cb)
    end, "worktree_state dirty"))
    local e = failed_of(function(cb)
      git.worktree_remove(dir, cb)
    end, "worktree_failed", "worktree_remove of a dirty checkout")
    truthy(e.detail ~= "", "says why")
    eq(1, vim.fn.isdirectory(dir), "a dirty checkout is kept")
    os.remove(dir .. "/scratch.txt")
    ok_of(function(cb)
      git.worktree_remove(dir, cb)
    end, "worktree_remove")
    eq(0, vim.fn.isdirectory(dir), "removed")
  end)

  it("tells a worktree holding only files git ignores, one by one or a whole directory, from a clean one and a changed one", function()
    local w = new_world()
    local git = port(w.r.dir)
    local dir = w.common .. "/lookout/worktrees/github.com_o_n-1"
    ok_of(function(cb)
      git.worktree_add(dir, w.base, cb)
    end, "worktree_add")
    local function write(name)
      vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. name), "p")
      require("support.files").write(dir .. "/" .. name, "x\n")
    end
    local function state()
      return ok_of(function(cb)
        git.worktree_state(dir, cb)
      end, "worktree_state")
    end
    vim.fn.mkdir(w.common .. "/info", "p")
    require("support.files").write(w.common .. "/info/exclude", ".env\nnode_modules/\n")
    eq("clean", state())
    write(".env")
    eq("ignored", state())
    write("node_modules/dep/index.js")
    eq("ignored", state())
    write("scratch.txt")
    eq("changed", state())
  end)

  it("on_a_ref: a commit only a worktree's HEAD holds is on none; a branch, a tag, a remote-tracking or a lookout ref counts, and so does being an ancestor", function()
    local w = new_world()
    local git = port(w.r.dir)
    local dir = w.common .. "/lookout/worktrees/github.com_o_n-1"
    local function on_a_ref(oid)
      return ok_of(function(cb)
        git.on_a_ref(oid, cb)
      end, "on_a_ref " .. oid)
    end
    eq({ true, true }, { on_a_ref(w.tip), on_a_ref(w.base) }, "main and its parent")
    local mine = w.r:commit_on(w.base, { ["mine.lua"] = "x\n" }, "mine", { where = "work" })
    ok_of(function(cb)
      git.worktree_add(dir, mine, cb)
    end, "worktree_add")
    eq(false, on_a_ref(mine), "held by the detached HEAD alone")
    for _, ref in ipairs({ "refs/heads/topic", "refs/tags/v1", "refs/remotes/origin/topic", "refs/lookout/checkout/k/1" }) do
      w.r:query({ "update-ref", ref, mine })
      eq(true, on_a_ref(mine), ref)
      w.r:query({ "update-ref", "-d", ref })
    end
    w.r:query({ "update-ref", "refs/lookout/rescued/k/1", mine })
    eq(false, on_a_ref(mine), "a rescued ref is lookout's stopgap: the commit is still on none of the user's")
    eq({ kind = "object_missing", sha = w.pr }, failed_of(function(cb)
      git.on_a_ref(w.pr, cb)
    end, "object_missing", "on_a_ref of a commit the repository lacks"))
    ok_of(function(cb)
      git.worktree_remove(dir, cb)
    end, "worktree_remove")
  end)

  it("lists a worktree whose directory was deleted as prunable, refuses to add there, and removes the entry", function()
    local w = new_world()
    local git = port(w.r.dir)
    local dir = w.common .. "/lookout/worktrees/github.com_o_n-1"
    local function add(cb)
      git.worktree_add(dir, w.base, cb)
    end
    ok_of(add, "worktree_add")
    vim.fn.delete(dir, "rf")
    eq({ dir = dir, head = w.base, prunable = true }, ok_of(git.worktree_list, "worktree_list")[2])
    failed_of(add, "worktree_failed", "worktree_add where a missing worktree is still listed")
    ok_of(function(cb)
      git.worktree_remove(dir, cb)
    end, "worktree_remove")
    eq(1, #ok_of(git.worktree_list, "worktree_list"), "the entry is gone")
    ok_of(add, "worktree_add again")
  end)

  it("FR-074: worktree_add at a commit the repository lacks answers object_missing; elsewhere gitcmd refuses", function()
    local w = new_world()
    local git = port(w.r.dir)
    local dir = w.common .. "/lookout/worktrees/missing-1"
    eq({ kind = "object_missing", sha = w.pr }, failed_of(function(cb)
      git.worktree_add(dir, w.pr, cb)
    end, "object_missing", "worktree_add of a missing commit"))
    eq(0, vim.fn.isdirectory(dir))
    local e = failed_of(function(cb)
      git.worktree_add(w.r.root .. "/elsewhere", w.tip, cb)
    end, "local_failed", "worktree_add outside the private worktrees")
    eq("gitcmd.worktree_add", e.op)
  end)

  it("hash_object answers the blob id of the text and writes no object", function()
    local w = new_world()
    local body = "hashed, never written\n"
    local want = vim.trim(w.r:query({ "hash-object", "--stdin" }, { stdin = body }))
    eq(want, ok_of(function(cb)
      port(w.r.dir).hash_object(body, cb)
    end, "hash_object"))
    local _, code = w.r:query({ "cat-file", "-e", want }, { allow_failure = true })
    truthy(code ~= 0, "the blob was written")
  end)
end)

-- git's version, read outside any repository (health) -----------------------------------------------------

---git.version over `dir` (default: a fresh directory in no repository).
---@param dir string?
---@param timeouts table?
---@return lookout.Result
local function version_of(dir, timeouts)
  return answer(function(cb)
    require("lookout.shell.git").version(dir or world.tmpdir("no-repo"), timeouts or TIMEOUTS, cb)
  end, "version")
end

---The X.Y.Z a version read answered, once shown to be vim.version.parse's answer, not a bare string.
---@param v any
---@param what string
---@return string
local function version_text(v, what)
  truthy(getmetatable(v) == getmetatable(vim.version.parse("0.0.0")), what .. ": not a vim.Version: " .. vim.inspect(v))
  return tostring(v)
end

describe("shell/git version", function()
  it("answers the version git --version reports as a vim.Version, run outside any repository, armed with git_ms", function()
    world.git_log()
    local real_git = require("support.system").run({ vim.env.LOOKOUT_REAL_GIT, "--version" }):wait()
    local expected = assert(real_git.stdout:match("^git version (%d+%.%d+%.%d+)"), real_git.stdout)
    eq(expected, version_text(ok(version_of(), "version"), "version"), "version")
    local calls = world.git_calls()
    eq(1, #calls, "git calls: " .. vim.inspect(calls))
    eq("version", require("lookout.core.gitcmd").classify(calls[1].argv), vim.inspect(calls[1].argv))
    local logged = vim.tbl_filter(function(e)
      return e.op == "version"
    end, require("lookout.shell.process").entries())
    eq(TIMEOUTS.git_ms, logged[#logged].timeout_ms, "armed with git_ms")
  end)

  it("answers local_failed{op = version}, never an ok with no version, for a report vim.version cannot read", function()
    with_git_answering("git version 2.040.0\n", function()
      eq("version", failed(version_of(), "local_failed", "a leading zero").op)
    end)
  end)

  it("answers local_failed{op = version} naming the timeout for a git past git_ms", function()
    with_git_running("exec sleep 2", function()
      local t0 = vim.uv.hrtime()
      local e = failed(version_of(nil, { git_ms = 200 }), "local_failed", "a slow git")
      eq("version", e.op)
      truthy(e.detail:find("timed out after 200 ms", 1, true), "detail names the timeout: " .. e.detail)
      truthy((vim.uv.hrtime() - t0) / 1e6 < 900, "answered at the timeout")
    end)
  end)

  it("raises on a cwd or git_ms outside the contract, a caller's bug", function()
    local version = require("lookout.shell.git").version
    local function noop() end
    for _, bad in ipairs({
      { "", TIMEOUTS },
      { nil, TIMEOUTS },
      { "/tmp", { fetch_ms = 100 } },
      { "/tmp", { git_ms = 0 } },
      { "/tmp", { git_ms = 1.5 } },
      { "/tmp", nil },
    }) do
      truthy(not pcall(version, bad[1], bad[2], noop), vim.inspect(bad))
    end
  end)
end)

-- the adapter's contract --------------------------------------------------------------------------------

describe("shell/git contract", function()
  it("NFR-022: arms fetch with fetch_ms and every other command with git_ms, as the ring log records", function()
    local w = new_world()
    local git = port(w.r.dir)
    ok_of(function(cb)
      git.fetch("origin", { { oid = w.pr, ref = "refs/lookout/pr/1" } }, cb)
    end, "fetch")
    ok_of(git.facts, "facts")
    ok_of(function(cb)
      git.show(w.pr, "src/app.lua", cb)
    end, "show")
    local armed = {}
    for _, e in ipairs(require("lookout.shell.process").entries()) do
      local sub = e.argv_summary:match("^git %-%-literal%-pathspecs %-%-no%-optional%-locks (%S+)")
      armed[#armed + 1] = { sub = sub, timeout_ms = e.timeout_ms }
    end
    truthy(#armed >= 6, "fetch, facts' five reads and show were logged: " .. vim.inspect(armed))
    for _, a in ipairs(armed) do
      eq(a.sub == "fetch" and TIMEOUTS.fetch_ms or TIMEOUTS.git_ms, a.timeout_ms, vim.inspect(a))
    end
  end)

  it("runs only argv core/gitcmd classifies, and returns before git answers", function()
    local w = new_world()
    world.git_log()
    world.slow_git({ ["rev-parse"] = 300 })
    local git = port(w.r.dir)
    local answered = false
    local t0 = vim.uv.hrtime()
    git.facts(function()
      answered = true
    end)
    local returned_ms = (vim.uv.hrtime() - t0) / 1e6
    eq(false, answered, "facts answered before returning")
    truthy(returned_ms < budget.nfr001(300).return_ms, ("facts took %.0f ms to return"):format(returned_ms))
    await(function()
      return answered
    end, 2000, "facts")
    world.slow_git(nil)
    local dir = w.common .. "/lookout/worktrees/classify-1"
    local calls = {
      function(cb) git.fetch("origin", { { oid = w.pr, ref = "refs/lookout/pr/1" } }, cb) end,
      function(cb) git.update_ref(REVIEWED, w.tip, nil, cb) end,
      function(cb) git.update_ref(REVIEWED, w.base, w.base, cb) end,
      function(cb) git.delete_ref(REVIEWED, w.tip, cb) end,
      function(cb) git.read_ref("refs/lookout/pr/1", cb) end,
      function(cb) git.resolve_rev("main", cb) end,
      function(cb) git.merge_base(w.base, w.pr, cb) end,
      function(cb) git.diff(w.base, nil, { "src/app.lua" }, 3, cb) end,
      function(cb) git.diff_files(w.base, w.pr, cb) end,
      function(cb) git.show(w.pr, "src/app.lua", cb) end,
      function(cb) git.rev_list_count(w.base, w.pr, cb) end,
      function(cb) git.is_ancestor(w.base, w.pr, cb) end,
      function(cb) git.log(w.pr, { first_parent = true }, cb) end,
      function(cb) git.blame_line(nil, "src/app.lua", 2, TIP_APP, cb) end,
      function(cb) git.check_attr(w.pr, { "gen.lua" }, cb) end,
      function(cb) git.worktree_add(dir, w.pr, cb) end,
      function(cb) git.worktree_state(dir, cb) end,
      function(cb) git.on_a_ref(w.pr, cb) end,
      function(cb) git.worktree_list(cb) end,
      function(cb) git.worktree_remove(dir, cb) end,
      function(cb) git.hash_object("x\n", cb) end,
      function(cb) git.show(("cd"):rep(20), "src/app.lua", cb) end, -- missing: probes too
    }
    for i, call in ipairs(calls) do
      answer(call, "call " .. i)
    end
    local gitcmd = require("lookout.core.gitcmd")
    local calls_run = world.git_calls()
    truthy(#calls_run > #calls, "every call ran git: " .. #calls_run)
    for _, c in ipairs(calls_run) do
      truthy(gitcmd.classify(c.argv) ~= nil, "an argv gitcmd does not build: " .. vim.inspect(c.argv))
    end
  end)
end)

-- defects ------------------------------------------------------------------------------------------------


local broken = require("shell.support.broken_process")

local outcome = broken.outcome

---`start` answered local_failed{op} with "boom" once, and surfaced that defect once, with its traceback, as the
---port's log was given it. `unlogged`: a read of no port, which has no log.
---@param start fun(cb: fun(r: lookout.Result))
---@param op string
---@param unlogged boolean?
local function answers_defect(start, op, unlogged)
  logged = {}
  local seen = outcome(start, op)
  eq(unlogged and {} or seen.surfaced, logged, op .. ": logged")
  eq({ { ok = false, error = { kind = "local_failed", op = op, detail = "boom" } } }, seen.answers, op)
  eq(1, #seen.surfaced, op .. ": surfaced " .. vim.inspect(seen.surfaced))
  truthy(seen.surfaced[1]:find("boom", 1, true) and seen.surfaced[1]:find("stack traceback", 1, true), seen.surfaced[1])
end

local SOME_SHA = ("ab"):rep(20)
local SOME_WORKTREE = "/tmp/lookout/worktrees/x-1"

---A call of each port method that reaches git, by the method's name, which is also its op.
---@type table<string, fun(git: lookout.GitPort, cb: fun(r: lookout.Result))>
local CALLS = {
  facts = function(git, cb) git.facts(cb) end,
  fetch = function(git, cb) git.fetch("origin", { { oid = SOME_SHA, ref = "refs/lookout/pr/1" } }, cb) end,
  delete_ref = function(git, cb) git.delete_ref(REVIEWED, SOME_SHA, cb) end,
  update_ref = function(git, cb) git.update_ref(REVIEWED, SOME_SHA, nil, cb) end,
  read_ref = function(git, cb) git.read_ref(REVIEWED, cb) end,
  resolve_rev = function(git, cb) git.resolve_rev("main", cb) end,
  list_refs = function(git, cb) git.list_refs("refs/lookout/", cb) end,
  merge_base = function(git, cb) git.merge_base(SOME_SHA, SOME_SHA, cb) end,
  diff = function(git, cb) git.diff(SOME_SHA, SOME_SHA, {}, 0, cb) end,
  diff_files = function(git, cb) git.diff_files(SOME_SHA, SOME_SHA, cb) end,
  show = function(git, cb) git.show(SOME_SHA, "a.lua", cb) end,
  rev_list_count = function(git, cb) git.rev_list_count(SOME_SHA, SOME_SHA, cb) end,
  is_ancestor = function(git, cb) git.is_ancestor(SOME_SHA, SOME_SHA, cb) end,
  log = function(git, cb) git.log(SOME_SHA, { first_parent = true }, cb) end,
  blame_line = function(git, cb) git.blame_line(SOME_SHA, "a.lua", 1, nil, cb) end,
  check_attr = function(git, cb) git.check_attr(SOME_SHA, { "a.lua" }, cb) end,
  worktree_add = function(git, cb) git.worktree_add(SOME_WORKTREE, SOME_SHA, cb) end,
  worktree_remove = function(git, cb) git.worktree_remove(SOME_WORKTREE, cb) end,
  worktree_list = function(git, cb) git.worktree_list(cb) end,
  worktree_state = function(git, cb) git.worktree_state(SOME_WORKTREE, cb) end,
  on_a_ref = function(git, cb) git.on_a_ref(SOME_SHA, cb) end,
  hash_object = function(git, cb) git.hash_object("x\n", cb) end,
}

local sorted_keys = require("support.sorted").keys

local with_broken_process = broken.with_broken_process

local with_unreadable_output = broken.with_unreadable_output

describe("shell/git defects", function()
  for _, op in ipairs(sorted_keys(CALLS)) do
    it(("FR-032: a defect in %s is answered local_failed naming it once, then surfaced"):format(op), function()
      local git = port(world.tmpdir("defect"))
      with_broken_process(function()
        answers_defect(function(cb)
          CALLS[op](git, cb)
        end, op)
      end)
    end)
  end

  it("FR-032: a defect in version is answered local_failed naming it once, then surfaced", function()
    with_broken_process(function()
      answers_defect(function(cb)
        require("lookout.shell.git").version(world.tmpdir("defect"), TIMEOUTS, cb)
      end, "version", true)
    end)
  end)

  it("the defect cases above call every method of the port", function()
    eq(sorted_keys(port(world.tmpdir("defect"))), sorted_keys(CALLS))
  end)

  it("FR-032: a defect raised after git answered (an on_dropped that raises) is answered once, then surfaced", function()
    local git = port(world.tmpdir("fake-git-cwd"), nil, broken.boom)
    with_git_answering('diff --git "unclosed\n', function()
      answers_defect(function(cb)
        CALLS.diff(git, cb)
      end, "diff")
    end)
  end)

  it("FR-032: a defect while process's answer is read is answered too: it never leaves the flow waiting", function()
    local git = port(world.tmpdir("defect"))
    with_unreadable_output("show", function()
      answers_defect(function(cb)
        CALLS.show(git, cb)
      end, "show")
    end)
  end)

  it("FR-032: a defect while one of facts' joined reads is read is answered once, then surfaced", function()
    local git = port(new_world().r.dir)
    with_unreadable_output("symbolic-ref", function()
      answers_defect(git.facts, "facts")
    end)
  end)

  it("NFR-022: facts answers local_failed naming the timeout when one of its joined reads passes git_ms", function()
    local w = new_world()
    world.slow_git({ config = 1000 })
    local e = failed_of(port(w.r.dir, { fetch_ms = 3000, git_ms = 200 }).facts, "local_failed", "facts past git_ms")
    world.slow_git(nil)
    eq({ "facts", "timed out after 200 ms" }, { e.op, e.detail })
  end)

  it("FR-032: a caller that raises on its answer is surfaced, and answered no second time", function()
    local git = port(world.tmpdir("fake-git-cwd"))
    with_git_answering("", function()
      local seen = outcome(git.worktree_list, "worktree_list", broken.boom)
      eq({ true }, vim.tbl_map(function(r)
        return r.ok
      end, seen.answers))
      eq(1, #seen.surfaced)
      truthy(seen.surfaced[1]:find("boom", 1, true), seen.surfaced[1])
    end)
  end)
end)
