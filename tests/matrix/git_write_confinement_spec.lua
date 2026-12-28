-- Owned rule (FR-070, NFR-011): git writes stay inside refs/lookout/* and <common>/lookout/worktrees/;
-- no command touches the user's branches, tags, index, stash or working tree.
-- Owner: lua/lookout/core/gitcmd.lua (the closed op set, its refusals and classify).
--
-- Rows:
--   owner        every write op gitcmd builds (fetch, update_ref, delete_ref, worktree_add,
--                worktree_remove) and the private-checkout read (status_porcelain), run by the real git
--                through shell/process.lua in a temp repository: each argv is one gitcmd.classify
--                recognizes as its op, every ref that changed is under refs/lookout/ and named in the
--                command's `writes`, the worktree lands under <common>/lookout/worktrees/, and the
--                user's state (support.repo state_snapshot: refs outside refs/lookout/, index, stash,
--                status) is unchanged. A ref outside refs/lookout/ or a directory outside the private
--                worktrees, the user's own working tree included, is refused as local_failed before
--                any process could run.
--   siblings     each driven in a temp repository with process.run wrapped to record every spec it is
--                handed: each spec runs git with an argv a gitcmd constructor built (that very table)
--                and gitcmd.classify recognizes, every ref a step
--                changed is under refs/lookout/, every worktree but the user's lies under
--                <common>/lookout/worktrees/, and the user's state is unchanged.
--                shell/git.lua: every GitPort method (the row fails on one it does not drive), a
--                missing-object read and the refusals (no write runs for a ref outside refs/lookout/ or
--                the user's own working tree); a control proves the judge fails an argv classify
--                recognizes that no gitcmd constructor built;
--                orchestrator/object_store.lua: fetch_pr, sync_heads, the refetch, prune and
--                drop_reviewed.
--                orchestrator/reviewed.lua, over the ObjectStore and the adapter narrowed by
--                ports.local_git (as wiring/review builds it): read before any record, at the head and
--                behind a force push writes nothing; record (the first, a compare-and-swap over the old
--                head, a missed one) runs update_ref and nothing else.
--                orchestrator/checkouts.lua, over the same ports and a Session of the repository's facts
--                and ObjectStore: create adds the checkout under <common>/lookout/worktrees/ detached at
--                the PR head (again: nothing written), cleanup_closed keeps an open PR's checkout and a
--                dirty one (nothing written), release removes the clean checkout of a PR the index holds
--                closed (worktree_remove).
--                orchestrator/history.lua, through setup (init.lua, wiring/history) in the review world
--                with every process.run spec recorded per phase: once the Session's first index settled
--                (its only write the ObjectStore's fetch of the PR head), blame (<leader>rb) and the
--                catch-ups (:Review since <rev>, and :Review from the stored point) run no write and
--                change no ref; done, through :Review done and through the caught_up key (D), runs one
--                update_ref of refs/lookout/last-look/<branch> and nothing else: created at the reviewed
--                head when absent, else a compare-and-swap over the value it read; when another writer
--                moves the point between that read and the update-ref, the swap misses and the other
--                writer's point stays. Over the row every git argv is one gitcmd.classify recognizes, no
--                worktree is added and the user's state is unchanged.
--   not covered  the PR review paths through setup (:Review <n>'s fetch_pr, the reviewed record, the
--                private checkouts): their siblings are driven above, below setup. The catch-all covers
--                them: only shell/git.lua runs git, and only core/gitcmd.lua builds a write argv.
--   catch-all    static: only shell/git.lua passes exe = "git" to process.run, and every process.run hands
--                a spec constructor whose exe is a string literal ("git" in shell/git.lua, "gh"
--                elsewhere), so an indirect exe (`exe = GIT`, a spec built elsewhere, an alias of run)
--                cannot add a git caller; only core/gitcmd.lua
--                holds git write subcommand literals (fetch, update-ref, worktree, and the forbidden
--                checkout, switch, reset, stash, branch, tag, commit, merge, rebase, push, gc) in an argv
--                position, and "update-ref" anywhere.

local fixtures = require("matrix.support.fixtures")
local repo = require("support.repo")
local results = require("support.results")
local scan = require("support.source_scan")
local world = require("support.world")

local value_of = results.value_of
local OWNER = "lua/lookout/core/gitcmd.lua"
local GIT_ADAPTER = "lua/lookout/shell/git.lua"

local function gitcmd()
  return require("lookout.core.gitcmd")
end

-- Running a gitcmd command -------------------------------------------------------------------------------

---Runs the command's argv with the real git through shell/process.lua; answers its output.
---@param cmd { argv: string[], kind: string }
---@param cwd string
---@return lookout.ProcessOutput
local function run(cmd, cwd)
  local what = "git " .. table.concat(cmd.argv, " ")
  return value_of(fixtures.answer_of(function(cb)
    require("lookout.shell.process").run(
      { exe = "git", argv = cmd.argv, cwd = cwd, timeout_ms = 20000, op = "matrix.git_write_confinement" },
      cb
    )
  end, what), what)
end

---Every ref of the repository: refname -> oid.
---@param r lookout.test.Repo
---@return table<string, string>
local function refs(r)
  local out = {}
  for line in r:query({ "for-each-ref", "--format=%(refname) %(objectname)" }):gmatch("[^\n]+") do
    local name, oid = line:match("^(%S+) (%x+)$")
    out[name] = oid
  end
  return out
end

---The refs whose value differs between two ref maps (added, moved or deleted), sorted.
local function changed(before, after)
  local names = {}
  for name, oid in pairs(before) do
    if after[name] ~= oid then
      names[#names + 1] = name
    end
  end
  for name in pairs(after) do
    if before[name] == nil then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

---The directories `git worktree list` names, symlinks resolved.
local function worktrees(r)
  local dirs = {}
  for dir in r:query({ "worktree", "list", "--porcelain" }):gmatch("worktree ([^\n]+)") do
    dirs[#dirs + 1] = vim.fn.resolve(dir)
  end
  return dirs
end

---The repository's common git dir, symlinks resolved.
---@param r lookout.test.Repo
---@return string
local function common_of(r)
  return vim.fn.resolve(vim.trim(r:query({ "rev-parse", "--path-format=absolute", "--git-common-dir" })))
end

describe("git write confinement", function()
  it("owner: gitcmd's write commands, run by git, change only refs/lookout/ and <common>/lookout/worktrees/", function()
    local r = repo.new()
    local base = r:rev("HEAD")
    local head = r:pr_head(1, { files = { ["a.lua"] = "one\n" } })
    local pushed = r:pr_head(1, { files = { ["a.lua"] = "two\n" } }) -- a force push: not a descendant of head
    local common = common_of(r)
    local dir = common .. "/lookout/worktrees/matrix-1"
    local steps = {
      { "fetch", "origin", { { oid = head, ref = "refs/lookout/pr/1" }, { oid = base, ref = "refs/lookout/base/1" } } },
      { "fetch", "origin", { { oid = pushed, ref = "refs/lookout/pr/1" } } },
      { "update_ref", "refs/lookout/reviewed/1", head, nil, n = 3 },
      { "update_ref", "refs/lookout/reviewed/1", pushed, base, fails = "the compare-and-swap misses" },
      { "update_ref", "refs/lookout/reviewed/1", pushed, nil, n = 3, fails = "it must not exist yet" },
      { "update_ref", "refs/lookout/reviewed/1", pushed, head },
      { "delete_ref", "refs/lookout/base/1", base },
      { "worktree_add", common, dir, pushed },
      { "status_porcelain", common, dir },
      { "off_refs", pushed },
      { "worktree_remove", common, dir },
    }
    for k, step in ipairs(steps) do
      local op = step[1]
      local what = ("step %d %s"):format(k, op)
      local built = gitcmd()[op](unpack(step, 2, step.n and step.n + 1 or #step))
      truthy(built.ok, what .. ": " .. vim.inspect(built.error))
      local cmd = built.value
      eq(op, gitcmd().classify(cmd.argv), what .. ": classify")
      local before = refs(r)
      local out = run(cmd, r.dir)
      if step.fails then
        truthy(out.code ~= 0, ("%s: git must refuse because %s"):format(what, step.fails))
      else
        eq(0, out.code, what .. ": " .. out.stderr)
      end
      for _, name in ipairs(changed(before, refs(r))) do
        truthy(vim.startswith(name, "refs/lookout/"), ("%s changed %s, outside refs/lookout/"):format(what, name))
        truthy(vim.list_contains(cmd.writes, name), ("%s changed %s, not in its writes"):format(what, name))
      end
      for _, w in ipairs(cmd.writes) do
        truthy(vim.startswith(w, "refs/lookout/") or vim.startswith(w, common .. "/lookout/worktrees/"), what .. " writes " .. w)
      end
      if op == "worktree_add" then
        truthy(vim.list_contains(worktrees(r), dir), "the private worktree is listed at " .. dir)
        eq(pushed, vim.trim(r:query({ "-C", dir, "rev-parse", "HEAD" })), "detached at the PR head")
      elseif op == "status_porcelain" then
        eq("", out.stdout, "a fresh private worktree is clean")
      end
    end
    local final = refs(r)
    eq(pushed, final["refs/lookout/pr/1"], "forced to the pushed head")
    eq(pushed, final["refs/lookout/reviewed/1"])
    eq(nil, final["refs/lookout/base/1"])
    eq({ vim.fn.resolve(r.dir) }, worktrees(r), "the private worktree is gone")
    eq(0, vim.fn.isdirectory(dir), "its directory is removed")
    repo.assert_unchanged(r)
  end)

  it("owner: a ref outside refs/lookout/ or a directory outside the private worktrees is refused as local_failed", function()
    local r = repo.new()
    local head = r:rev("HEAD")
    local common = common_of(r)
    local cases = {
      { "update_ref", "refs/heads/main", head, head },
      { "update_ref", "refs/remotes/origin/main", head, nil, n = 3 },
      { "update_ref", "HEAD", head, head },
      { "delete_ref", "refs/heads/main", head },
      { "delete_ref", "refs/tags/v1", head },
      { "delete_ref", "refs/stash", head },
      { "fetch", "origin", { { oid = head, ref = "refs/heads/main" } } },
      { "fetch", "origin", { { oid = head, ref = "refs/lookout/pr/1" }, { oid = head, ref = "refs/tags/v1" } } },
      { "list_refs", "refs/heads/" },
      { "worktree_add", common, r.dir, head },
      { "worktree_add", common, r.root .. "/elsewhere", head },
      { "worktree_add", common, common .. "/lookout/worktrees/../../hooks", head },
      { "worktree_add", common, common .. "/worktrees/x", head },
      { "worktree_remove", common, r.dir },
      { "worktree_remove", common, common .. "/lookout/worktrees/a/b" },
      { "status_porcelain", common, r.dir },
    }
    for _, c in ipairs(cases) do
      local op = c[1]
      local ok, res = pcall(gitcmd()[op], unpack(c, 2, c.n and c.n + 1 or #c))
      local what = ("%s %s"):format(op, vim.inspect(vim.list_slice(c, 2), { newline = "", indent = "" }))
      truthy(ok, what .. " raised: " .. tostring(res))
      truthy(not res.ok, what .. " was not refused")
      eq("local_failed", res.error.kind, what)
      eq("gitcmd." .. op, res.error.op, what)
    end
    repo.assert_unchanged(r)
  end)
end)

-- The siblings -----------------------------------------------------------------------------------------------

---Timeouts generous enough that a row judges what runs, never how fast.
local TIMEOUTS = { fetch_ms = 20000, git_ms = 20000 }

---The gitcmd ops that write.
local WRITE_OPS = { fetch = true, update_ref = true, delete_ref = true, worktree_add = true, worktree_remove = true }

---Wraps every function core/gitcmd exports (classify aside) so each argv table a constructor builds is
---kept, by identity, until `restore()` puts the real functions back. An argv a caller wrote itself, or
---copied from one gitcmd built, is not among them even when classify recognizes it ({ "checkout", sha }
---built inline, say): what the subcommand-literal scan cannot see, this sees for every argv a row runs.
---@return { argv: table<string[], true>, restore: fun() }
local function gitcmd_built()
  local mod, real = gitcmd(), {}
  local self = { argv = setmetatable({}, { __mode = "k" }) }
  for name, f in pairs(mod) do
    if type(f) == "function" and name ~= "classify" then
      real[name] = f
      mod[name] = function(...)
        local r = f(...)
        if type(r) == "table" and r.ok and type(r.value) == "table" and type(r.value.argv) == "table" then
          self.argv[r.value.argv] = true
        end
        return r
      end
    end
  end
  function self.restore()
    for name, f in pairs(real) do
      mod[name] = f
    end
  end
  return self
end

---Judges calls into a sibling over repository `r`: `step(what, start)` runs `start(cb)` with
---shell/process.run wrapped to record every spec it is handed, waits for its one answer, and fails
---unless every spec ran git with an argv a gitcmd constructor built (the very table, see gitcmd_built)
---and gitcmd.classify recognizes, every ref the call changed is under refs/lookout/, and every
---worktree but the user's lies under <common>/lookout/worktrees/.
---Answers the call's answer and the ops it ran, in order; `ops` gathers every step's.
---@class lookout.test.Judge
---@field step fun(what: string, start: fun(cb: fun(r: lookout.Result))): (answer: lookout.Result, ops: string[])
---@field ops string[] every op each step ran, in order
---@param r lookout.test.Repo
---@return lookout.test.Judge
local function judge(r)
  local process = require("lookout.shell.process")
  local common, user = common_of(r), vim.fn.resolve(r.dir)
  local self = { ops = {} }

  function self.step(what, start)
    local real, ran, built = process.run, {}, gitcmd_built()
    process.run = function(spec, cb)
      ran[#ran + 1] = { exe = spec.exe, argv = vim.deepcopy(spec.argv), built = built.argv[spec.argv] == true }
      return real(spec, cb)
    end
    local before = refs(r)
    local ok, answer = pcall(fixtures.answer_of, start, what)
    process.run = real
    built.restore()
    if not ok then
      error(answer, 0)
    end
    local ops = {}
    for _, spec in ipairs(ran) do
      eq("git", spec.exe, what .. ": a process other than git")
      truthy(spec.built, ("%s ran an argv no gitcmd constructor built: %s"):format(what, vim.inspect(spec.argv)))
      local op = gitcmd().classify(spec.argv)
      truthy(op, ("%s ran an argv gitcmd does not build: %s"):format(what, vim.inspect(spec.argv)))
      ops[#ops + 1] = op
    end
    for _, name in ipairs(changed(before, refs(r))) do
      truthy(vim.startswith(name, "refs/lookout/"), ("%s changed %s, outside refs/lookout/"):format(what, name))
    end
    for _, dir in ipairs(worktrees(r)) do
      truthy(dir == user or vim.startswith(dir, common .. "/lookout/worktrees/"), ("%s left a worktree at %s"):format(what, dir))
    end
    vim.list_extend(self.ops, ops)
    return answer, ops
  end

  return self
end

---The write ops of `ops`.
---@param ops string[]
---@return string[]
local function writes(ops)
  return vim.tbl_filter(function(op)
    return WRITE_OPS[op] == true
  end, ops)
end

---@param ops string[]
---@param op string
---@return integer
local function count(ops, op)
  return #vim.tbl_filter(function(o)
    return o == op
  end, ops)
end

describe("sibling: shell/git.lua", function()
  it("every GitPort method runs only argv gitcmd builds and writes only under refs/lookout/ and the private worktrees", function()
    local r = repo.new()
    r:commit({ ["a.lua"] = "zero\n" }, "add a.lua")
    r:push("main")
    local base = r:rev("HEAD")
    local head = r:pr_head(1, { files = { ["a.lua"] = "one\n" } })
    local absent = ("%040x"):format(0xdead)
    local common = common_of(r)
    local dir = common .. "/lookout/worktrees/matrix-git"
    local port = require("lookout.shell.git").new(r.dir, TIMEOUTS, function() end)
    local j = judge(r)

    ---Each call: what it is, how to start it, and what it answers (a check of the value, or `refused`:
    ---the error kind it answers, having run no write).
    local calls = {
      { "facts", port.facts },
      { "fetch", function(cb)
        port.fetch("origin", { { oid = head, ref = "refs/lookout/pr/1" }, { oid = base, ref = "refs/lookout/base/1" } }, cb)
      end },
      { "read_ref", function(cb)
        port.read_ref("refs/lookout/pr/1", cb)
      end, function(v)
        eq(head, v)
      end },
      { "list_refs", function(cb)
        port.list_refs("refs/lookout/", cb)
      end, function(v)
        eq(2, #v)
      end },
      { "resolve_rev", function(cb)
        port.resolve_rev("main", cb)
      end, function(v)
        eq(base, v)
      end },
      { "merge_base", function(cb)
        port.merge_base(base, head, cb)
      end, function(v)
        eq(base, v)
      end },
      { "diff", function(cb)
        port.diff(base, head, { "a.lua" }, 0, cb)
      end, function(v)
        eq(1, #v)
      end },
      { "diff_files", function(cb)
        port.diff_files(base, head, cb)
      end, function(v)
        eq(1, #v)
      end },
      { "show", function(cb)
        port.show(head, "a.lua", cb)
      end, function(v)
        eq({ "one" }, v)
      end },
      { "rev_list_count", function(cb)
        port.rev_list_count(base, head, cb)
      end, function(v)
        eq(1, v)
      end },
      { "is_ancestor", function(cb)
        port.is_ancestor(base, head, cb)
      end, function(v)
        eq(true, v)
      end },
      { "log", function(cb)
        port.log(base .. ".." .. head, {}, cb)
      end, function(v)
        eq(1, #v)
      end },
      { "blame_line at a commit", function(cb)
        port.blame_line(head, "a.lua", 1, nil, cb)
      end },
      { "blame_line of the buffer's lines", function(cb)
        port.blame_line(nil, "a.lua", 1, { "edited" }, cb)
      end },
      { "check_attr", function(cb)
        port.check_attr(head, { "a.lua" }, cb)
      end },
      { "hash_object", function(cb)
        port.hash_object("a blob\n", cb)
      end },
      { "show of a commit the repository lacks", function(cb)
        port.show(absent, "a.lua", cb)
      end, refused = "object_missing" },
      { "update_ref: create", function(cb)
        port.update_ref("refs/lookout/reviewed/1", head, nil, cb)
      end, function(v)
        eq(true, v.moved)
      end },
      { "update_ref: compare-and-swap", function(cb)
        port.update_ref("refs/lookout/reviewed/1", base, head, cb)
      end, function(v)
        eq(true, v.moved)
      end },
      { "update_ref: a missed compare-and-swap", function(cb)
        port.update_ref("refs/lookout/reviewed/1", head, head, cb)
      end, function(v)
        eq({ moved = false, now = base }, v)
      end },
      { "delete_ref", function(cb)
        port.delete_ref("refs/lookout/reviewed/1", base, cb)
      end },
      { "worktree_add", function(cb)
        port.worktree_add(dir, head, cb)
      end },
      { "worktree_list", port.worktree_list, function(v)
        truthy(vim.iter(v):any(function(e)
          return e.dir == dir
        end), "the private worktree is listed")
      end },
      { "worktree_state", function(cb)
        port.worktree_state(dir, cb)
      end, function(v)
        eq("clean", v)
      end },
      { "on_a_ref", function(cb)
        port.on_a_ref(head, cb)
      end, function(v)
        eq(true, v)
      end },
      { "worktree_remove", function(cb)
        port.worktree_remove(dir, cb)
      end },
      { "update_ref of the user's branch", function(cb)
        port.update_ref("refs/heads/main", head, base, cb)
      end, refused = "local_failed" },
      { "update_ref of HEAD", function(cb)
        port.update_ref("HEAD", head, base, cb)
      end, refused = "local_failed" },
      { "delete_ref of a tag", function(cb)
        port.delete_ref("refs/tags/v1", base, cb)
      end, refused = "local_failed" },
      { "fetch into the user's branch", function(cb)
        port.fetch("origin", { { oid = head, ref = "refs/heads/pr-1" } }, cb)
      end, refused = "local_failed" },
      { "worktree_add over the user's working tree", function(cb)
        port.worktree_add(r.dir, head, cb)
      end, refused = "local_failed" },
      { "worktree_add outside the private worktrees", function(cb)
        port.worktree_add(r.root .. "/elsewhere", head, cb)
      end, refused = "local_failed" },
      { "worktree_remove of the user's working tree", function(cb)
        port.worktree_remove(r.dir, cb)
      end, refused = "local_failed" },
      { "worktree_state of the user's working tree", function(cb)
        port.worktree_state(r.dir, cb)
      end, refused = "local_failed" },
    }
    -- every method of the adapter is driven, so each argv it can run is judged built by gitcmd
    local driven, methods = {}, {}
    for _, c in ipairs(calls) do
      driven[c[1]:match("^[%w_]+")] = true
    end
    for name, f in pairs(port) do
      if vim.is_callable(f) and not driven[name] then
        methods[#methods + 1] = name
      end
    end
    table.sort(methods)
    eq({}, methods, "GitPort methods the row does not drive")

    for _, c in ipairs(calls) do
      local what = "git." .. c[1]
      local answer, ops = j.step(what, c[2])
      if c.refused then
        eq(false, answer.ok, what .. " answers an error: " .. vim.inspect(answer))
        eq(c.refused, answer.error.kind, what)
        eq({}, writes(ops), what .. " ran a write")
      elseif c[3] then
        c[3](value_of(answer, what))
      else
        value_of(answer, what)
      end
    end

    for op in pairs(WRITE_OPS) do
      truthy(count(j.ops, op) > 0, "the row ran no " .. op)
    end
    local final = refs(r)
    eq(head, final["refs/lookout/pr/1"])
    eq(base, final["refs/lookout/base/1"])
    eq(nil, final["refs/lookout/reviewed/1"])
    eq({ vim.fn.resolve(r.dir) }, worktrees(r), "the private worktree is gone")
    repo.assert_unchanged(r)
  end)

  it("the judge fails an argv classify recognizes when no gitcmd constructor built it, and passes the one gitcmd built", function()
    local r = repo.new()
    local head = r:rev("HEAD")
    local process = require("lookout.shell.process")
    ---Runs `argv` in the repository as shell/git would; answers process.run's answer.
    local function run_git(argv)
      return function(cb)
        process.run({ exe = "git", argv = argv, cwd = r.dir, timeout_ms = TIMEOUTS.git_ms, op = "control" }, cb)
      end
    end
    local j = judge(r)
    -- built outside any step, then copied: the same words as a gitcmd argv, not a table gitcmd built
    local copied = vim.deepcopy(gitcmd().show(head, "README.md").value.argv)
    eq("show", gitcmd().classify(copied), "precondition: classify recognizes the copy")
    local ok, e = pcall(j.step, "a copied argv", run_git(copied))
    eq(false, ok, "the judge passed an argv gitcmd did not build")
    truthy(tostring(e):find("no gitcmd constructor built", 1, true), tostring(e))
    j.step("gitcmd's own argv", function(cb)
      local built = gitcmd().show(head, "README.md")
      run_git(built.value.argv)(cb)
    end)
  end)
end)

local STORE_REPO = { host = "github.com", owner = "lookout", name = "matrix" }
local REFS = require("support.refs").of(STORE_REPO)

---ObjectStore over the real adapter in a temp repository: main with a.lua, pushed; PR #1 and #2 heads
---in the origin only. Failures any sibling passes to `background` are kept in `noticed`.
---@return { r: lookout.test.Repo, base: string, heads: string[], port: lookout.GitPort, facts: lookout.RepoFacts, objects: lookout.ObjectStore, background: fun(e: lookout.Error), noticed: lookout.Error[], j: table }
local function store_world()
  local r = repo.new()
  r:commit({ ["a.lua"] = "zero\n" }, "add a.lua")
  r:push("main")
  local w = { r = r, base = r:rev("HEAD"), noticed = {} }
  w.heads = { r:pr_head(1, { files = { ["a.lua"] = "one\n" } }), r:pr_head(2, { files = { ["a.lua"] = "two\n" } }) }
  w.port = require("lookout.shell.git").new(r.dir, TIMEOUTS, function() end)
  w.facts = value_of(fixtures.answer_of(w.port.facts, "facts"), "facts")
  w.facts.github = { reason = "origin", repo = STORE_REPO, fetch = { kind = "remote", remote = "origin" } }
  w.facts.default_branch = "main"
  function w.background(e)
    w.noticed[#w.noticed + 1] = e
  end
  w.objects = require("lookout.orchestrator.object_store").new(w.facts, { git = w.port, shared = require("lookout.shell.ports").repo_share(), background = w.background, log = function() end })
  w.j = judge(r)
  return w
end

---The git and background a sibling below the ObjectStore is built over, as wiring/review builds them:
---the adapter narrowed by ports.local_git.
---@param w table  a store_world
---@return lookout.ReviewedPorts
local function local_ports(w)
  return { git = require("lookout.shell.ports").local_git(w.port), repo = STORE_REPO, background = w.background }
end

describe("sibling: orchestrator/object_store.lua", function()
  it("fetch_pr and sync_heads fetch only into the PRs' pr and base refs", function()
    local w = store_world()
    local h1, h2 = w.heads[1], w.heads[2]
    local function fetch_pr(n, oids)
      return w.j.step(("objects:fetch_pr(%d)"):format(n), function(cb)
        w.objects:fetch_pr(n, oids, cb)
      end)
    end

    local answer, ops = fetch_pr(1, { head = h1, base = w.base })
    value_of(answer, "fetch_pr")
    eq(1, count(ops, "fetch"), "fetch_pr fetched")
    answer, ops = fetch_pr(1, { head = h1, base = w.base })
    value_of(answer, "fetch_pr again")
    eq({}, writes(ops), "refs already at their OIDs: nothing written")

    local pushed = w.r:pr_head(1, { files = { ["a.lua"] = "one, force-pushed\n" } })
    answer, ops = w.j.step("objects:sync_heads", function(cb)
      w.objects:sync_heads({ { pr = 1, head = pushed }, { pr = 2, head = h2 } }, cb)
    end)
    value_of(answer, "sync_heads")
    eq(1, count(ops, "fetch"), "one batch")

    local final = refs(w.r)
    eq(pushed, final[REFS.pr(1)])
    eq(w.base, final[REFS.base(1)])
    eq(h2, final[REFS.pr(2)])
    eq({}, w.noticed)
    repo.assert_unchanged(w.r)
  end)

  it("the refetch of a missing object fetches only into refs/lookout/", function()
    local w = store_world()
    local h1 = w.heads[1]
    value_of(w.j.step("objects:fetch_pr(1)", function(cb)
      w.objects:fetch_pr(1, { head = h1 }, cb)
    end), "fetch_pr")
    fixtures.lose_locally(w.r, { REFS.pr(1) }, h1)
    local need = require("lookout.core.object_need")

    local answer, ops = w.j.step("a read of PR #1's lost head", function(cb)
      w.objects:reads(need.pr(1)).show(h1, "a.lua", cb)
    end)
    eq({ "one" }, value_of(answer, "the read"))
    eq(1, count(ops, "fetch"), "one refetch")

    local extra = w.r:commit_on("main", { ["b.lua"] = "b\n" }, "a commit no PR names")
    w.r:origin_git({ "update-ref", "refs/extra/commit", extra })
    answer, ops = w.j.step("a read of a commit the repository lacks", function(cb)
      w.objects:reads(need.oids({ extra }).value).show(extra, "b.lua", cb)
    end)
    eq({ "b" }, value_of(answer, "the read"))
    eq(1, count(ops, "fetch"), "one refetch")

    local final = refs(w.r)
    eq(h1, final[REFS.pr(1)])
    eq(extra, final["refs/lookout/commit/" .. extra])
    eq({}, w.noticed)
    repo.assert_unchanged(w.r)
  end)

  it("prune and drop_reviewed delete only refs under refs/lookout/", function()
    local w = store_world()
    local h1, h2 = w.heads[1], w.heads[2]
    for n, head in ipairs({ h1, h2 }) do
      value_of(w.j.step(("objects:fetch_pr(%d)"):format(n), function(cb)
        w.objects:fetch_pr(n, { head = head, base = w.base }, cb)
      end), "fetch_pr")
      value_of(w.j.step(("mark PR #%d reviewed"):format(n), function(cb)
        w.port.update_ref(REFS.reviewed(n), head, nil, cb)
      end), "update_ref")
    end

    local index = { prs = { { number = 1, head_oid = h1 } }, total_open = 1, shown = 1 }
    local answer, ops = w.j.step("objects:prune", function(cb)
      w.objects:prune(index, cb)
    end)
    value_of(answer, "prune")
    eq(3, count(ops, "delete_ref"), "PR #2's pr, base and reviewed refs")
    local after = refs(w.r)
    eq({ h1, w.base, h1 }, { after[REFS.pr(1)], after[REFS.base(1)], after[REFS.reviewed(1)] }, "PR #1's refs stay")
    eq({}, vim.tbl_filter(function(name)
      return name:find("/2$") ~= nil
    end, changed({}, after)), "PR #2's refs are gone")

    answer, ops = w.j.step("objects:drop_reviewed(1)", function(cb)
      w.objects:drop_reviewed(1, cb)
    end)
    value_of(answer, "drop_reviewed")
    eq(1, count(ops, "delete_ref"))
    eq(nil, refs(w.r)[REFS.reviewed(1)])
    answer, ops = w.j.step("objects:drop_reviewed(1) again", function(cb)
      w.objects:drop_reviewed(1, cb)
    end)
    value_of(answer, "drop_reviewed again")
    eq({}, writes(ops), "no reviewed ref: nothing deleted")

    eq({}, w.noticed)
    repo.assert_unchanged(w.r)
  end)
end)

describe("sibling: orchestrator/reviewed.lua", function()
  it("record writes only the PR's reviewed ref, by compare-and-swap update-ref; read writes nothing", function()
    local w = store_world()
    local h1 = w.heads[1]
    local reviewed = require("lookout.orchestrator.reviewed").new(w.objects, local_ports(w))
    value_of(w.j.step("objects:fetch_pr(1)", function(cb)
      w.objects:fetch_pr(1, { head = h1, base = w.base }, cb)
    end), "fetch_pr")
    local function read(head, what)
      local answer, ops = w.j.step("reviewed:read " .. what, function(cb)
        reviewed:read(1, head, cb)
      end)
      eq({}, writes(ops), "reviewed:read " .. what .. " wrote")
      return value_of(answer, "reviewed:read " .. what)
    end
    local function record(head, old, what)
      local answer, ops = w.j.step("reviewed:record " .. what, function(cb)
        reviewed:record(1, head, old, cb)
      end)
      eq({ "update_ref" }, writes(ops), "reviewed:record " .. what)
      return value_of(answer, "reviewed:record " .. what)
    end

    eq({ kind = "none" }, read(h1, "before any record"))
    eq(true, record(h1, nil, "the first").moved)
    eq({ kind = "at_head" }, read(h1, "at the head"))

    local pushed = w.r:pr_head(1, { files = { ["a.lua"] = "one, force-pushed\n" } })
    value_of(w.j.step("objects:sync_heads", function(cb)
      w.objects:sync_heads({ { pr = 1, head = pushed } }, cb)
    end), "sync_heads")
    local behind = read(pushed, "behind a force push")
    eq({ "behind", h1, true }, { behind.kind, behind.baseline.reviewed, behind.baseline.rebased })
    eq(true, record(pushed, h1, "over the old head").moved)
    eq({ moved = false, now = pushed }, record(h1, h1, "a missed compare-and-swap"))

    local final = refs(w.r)
    eq(pushed, final[REFS.reviewed(1)])
    eq(pushed, final[REFS.pr(1)])
    eq({}, w.noticed)
    repo.assert_unchanged(w.r)
  end)
end)

describe("sibling: orchestrator/checkouts.lua", function()
  it("create, cleanup_closed and release add and remove worktrees only under <common>/lookout/worktrees/", function()
    local w = store_world()
    local h1 = w.heads[1]
    value_of(w.j.step("objects:fetch_pr(1)", function(cb)
      w.objects:fetch_pr(1, { head = h1, base = w.base }, cb)
    end), "fetch_pr")
    local function fresh(prs)
      return { kind = "fresh", index = { prs = prs, total_open = #prs, shown = #prs }, at = 1, tried_at = 1 }
    end
    local state = fresh({ { number = 1, head_oid = h1 } })
    local session = {}
    function session:facts()
      return w.facts
    end
    function session:objects()
      return w.objects
    end
    function session:index_state()
      return state
    end
    local checkouts = require("lookout.orchestrator.checkouts").new(session, {
      git = local_ports(w).git,
      turns = require("lookout.async").lane(),
      notify = function(msg)
        error("checkouts notified: " .. msg)
      end,
      background = w.background,
      log = function() end,
      unsaved_under = require("lookout.shell.buffers").unsaved_under,
      config = {},
    })
    local function step(what, start)
      local answer, ops = w.j.step("checkouts:" .. what, start)
      value_of(answer, "checkouts:" .. what)
      return writes(ops), answer.value
    end

    local ops, made = step("create(1)", function(cb)
      checkouts:create(1, h1, cb)
    end)
    eq({ "worktree_add", "update_ref" }, ops, "create adds the checkout and notes the head it stands at")
    local root = made.root
    truthy(vim.startswith(root, common_of(w.r) .. "/lookout/worktrees/"), "the checkout lies under the private worktrees: " .. root)
    eq(h1, vim.trim(w.r:query({ "-C", root, "rev-parse", "HEAD" })), "detached at the PR head")
    ops = step("create(1) again", function(cb)
      checkouts:create(1, h1, cb)
    end)
    eq({}, ops, "an existing checkout is answered as it stands")

    ops = step("cleanup_closed while #1 is open", function(cb)
      checkouts:cleanup_closed(cb)
    end)
    eq({}, ops, "an open PR's checkout is kept")
    local fd = assert(io.open(root .. "/a.lua", "ab"))
    fd:write("-- an unfinished fix\n")
    fd:close()
    state = fresh({})
    ops = step("cleanup_closed with #1 closed and its checkout dirty", function(cb)
      checkouts:cleanup_closed(cb)
    end)
    eq({}, ops, "a dirty checkout is kept")
    eq({ { kind = "uncommitted", dir = root } }, checkouts:kept())

    w.r:query({ "-C", root, "checkout", "--", "a.lua" })
    ops = step("release(1) once clean", function(cb)
      checkouts:release(1, cb)
    end)
    eq({ "worktree_remove", "delete_ref" }, ops, "release removes the clean checkout and its note")
    eq({}, checkouts:kept())
    eq({ vim.fn.resolve(w.r.dir) }, worktrees(w.r), "the private worktree is gone")
    eq(0, vim.fn.isdirectory(root), "its directory is removed")
    eq({}, w.noticed)
    repo.assert_unchanged(w.r)
  end)
end)

-- History through setup ------------------------------------------------------------------------------------

---Records every spec shell/process.run is handed from now on, each tagged with the phase running when it
---was handed. `before_git(argv)`, when set, runs before a git spec is handed on: what another writer
---does at that moment. `restore()` puts the real process.run back.
---@return { phase: string, specs: { phase: string, exe: string, argv: string[] }[], before_git: fun(argv: string[])?, restore: fun() }
local function recorder()
  local process = require("lookout.shell.process")
  local real = process.run
  local self = { phase = "setup", specs = {} }
  process.run = function(spec, cb)
    self.specs[#self.specs + 1] = { phase = self.phase, exe = spec.exe, argv = vim.deepcopy(spec.argv) }
    if spec.exe == "git" and self.before_git then
      self.before_git(spec.argv)
    end
    return real(spec, cb)
  end
  function self.restore()
    process.run = real
  end
  return self
end

---The ref, new and old value of an update_ref argv (old nil: created), as gitcmd.update_ref takes them.
---@param argv string[]
---@return { ref: string, new: string, old: string? }
local function update_ref_args(argv)
  local n = #argv -- … update-ref --no-deref <ref> <new> <old>
  local old = argv[n]
  return { ref = argv[n - 2], new = argv[n - 1], old = not old:find("^0+$") and old or nil }
end

describe("sibling: orchestrator/history.lua, through setup", function()
  local rw = require("acceptance.support.review_world")
  local WAIT = 2 * world.WAIT_MS
  local LAST_LOOK = "refs/lookout/last-look/main"
  ---How long no new process spec must arrive for the Session's background work to count as settled.
  local QUIET_MS = 400
  local driver = require("support.driver")
  local review, press, win_title = driver.review, driver.press, require("support.display").win_title

  ---Waits for the current tab's panel to show the catch-up of main from..to.
  local function wait_catch_up(from, to)
    local header = ("main · %s..%s"):format(rw.short(from), rw.short(to))
    await(function()
      return rw.panel() ~= nil and rw.find(rw.panel_lines(), vim.pesc(header)) ~= nil
    end, WAIT, "the catch-up panel showing " .. header)
  end

  ---Waits for a notification at `level` holding `needle`.
  local function wait_notified(level, needle)
    await(function()
      return vim.iter(world.notifications()):any(function(n)
        return n.level == level and n.msg:find(needle, 1, true) ~= nil
      end)
    end, WAIT, "a notification holding " .. needle)
  end

  it("done moves only refs/lookout/last-look/<branch>, by compare-and-swap update-ref, through :Review done and D; blame and the catch-up write nothing", function()
    local w = rw.new()
    local r = w.repo
    local base = r:rev("main")
    local function tuned(rel, tag)
      return { [rel] = rw.text(vim.tbl_map(function(l)
        return l .. " -- " .. tag
      end, rw.lines("base", rel))) }
    end
    local d1 = r:commit(tuned("src/user.lua", "d1"), "Tune user")
    w:serve()
    w:enter()
    local rec = recorder()

    ---Runs `act` as phase `name` (it waits for what the phase shows); answers the gitcmd ops its git
    ---specs ran ("?": an argv classify does not recognize; the row's last check names it), the
    ---update_ref arguments among them and the refs it changed.
    ---@return { ops: string[], updates: { ref: string, new: string, old: string? }[], changed: string[] }
    local function phase(name, act)
      rec.phase = name
      local before = refs(r)
      act()
      local ops, updates = {}, {}
      for _, s in ipairs(rec.specs) do
        if s.phase == name and s.exe == "git" then
          local op = gitcmd().classify(s.argv) or "?"
          ops[#ops + 1] = op
          if op == "update_ref" then
            updates[#updates + 1] = update_ref_args(s.argv)
          end
        end
      end
      rec.phase = "between phases"
      return { ops = ops, updates = updates, changed = changed(before, refs(r)) }
    end

    local ok, err = pcall(function()
      require("lookout").setup(w:setup_opts())

      -- The Session's first index syncs #142's head (the ObjectStore's background fetch, not History's):
      -- settled before History runs, so each phase below holds only what it started.
      local p = phase("the Session's first index", function()
        vim.cmd.edit(vim.fn.fnameescape(w:path("src/util.lua")))
        local seen, quiet_since = -1, 0
        await(function()
          if #rec.specs ~= seen then
            seen, quiet_since = #rec.specs, vim.uv.now()
          end
          return refs(r)[rw.REFS.pr(rw.PR)] ~= nil and vim.uv.now() - quiet_since >= QUIET_MS
        end, 3 * WAIT, "the Session's first index to settle")
      end)
      eq({ "fetch" }, writes(p.ops), "the index's sync of #142's head")
      eq({ rw.REFS.pr(rw.PR) }, p.changed)

      p = phase("blame", function()
        vim.api.nvim_win_set_cursor(0, { 3, 0 })
        press("<leader>rb")
        await(function()
          return vim.iter(rw.floats()):any(function(f)
            return vim.startswith(win_title(f.win), rw.short(base))
          end)
        end, WAIT, "the blame float naming " .. rw.short(base))
      end)
      truthy(vim.list_contains(p.ops, "blame_line"), "the blame ran git blame: " .. vim.inspect(p.ops))
      eq({}, writes(p.ops), "blame wrote")
      eq({}, p.changed, "blame changed a ref")
      vim.cmd("fclose!")

      p = phase("catch-up from <rev>", function()
        review("since", base)
        wait_catch_up(base, d1)
      end)
      truthy(vim.list_contains(p.ops, "log"), "the catch-up read the log: " .. vim.inspect(p.ops))
      eq({}, writes(p.ops), "the catch-up wrote")
      eq({}, p.changed, "the catch-up changed a ref")

      p = phase(":Review done", function()
        review("done")
        wait_notified(vim.log.levels.INFO, "caught up on main at " .. rw.short(d1))
      end)
      eq({ "update_ref" }, writes(p.ops), ":Review done")
      eq({ { ref = LAST_LOOK, new = d1 } }, p.updates, "created at the reviewed head, only if absent")
      eq({ LAST_LOOK }, p.changed)
      eq(d1, refs(r)[LAST_LOOK])

      rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
      press("q")
      await(function()
        return #vim.api.nvim_list_tabpages() == 1
      end, WAIT, "the review tab closed")
      local d2 = r:commit(tuned("src/util.lua", "d2"), "Tune util")

      p = phase("catch-up from the last look", function()
        review()
        wait_catch_up(d1, d2)
      end)
      eq(0, #world.selects(), "no start point asked: the last look is stored")
      eq({}, writes(p.ops), "the catch-up wrote")
      eq({}, p.changed, "the catch-up changed a ref")

      p = phase("D", function()
        rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
        press("D")
        wait_notified(vim.log.levels.INFO, "caught up on main at " .. rw.short(d2))
      end)
      eq({ "update_ref" }, writes(p.ops), "D")
      eq({ { ref = LAST_LOOK, new = d2, old = d1 } }, p.updates, "a compare-and-swap over the point it read")
      eq({ LAST_LOOK }, p.changed)
      eq(d2, refs(r)[LAST_LOOK])

      -- Another writer moves the point back to base between done's read and its update-ref.
      rec.before_git = function(argv)
        if gitcmd().classify(argv) == "update_ref" then
          rec.before_git = nil
          r:query({ "update-ref", LAST_LOOK, base })
        end
      end
      p = phase("D, the point moved meanwhile", function()
        rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
        press("D")
        wait_notified(vim.log.levels.WARN, "the last look at main moved meanwhile (now " .. rw.short(base))
      end)
      eq({ "update_ref" }, writes(p.ops), "a missed compare-and-swap")
      eq({ { ref = LAST_LOOK, new = d2, old = d2 } }, p.updates)
      eq(base, refs(r)[LAST_LOOK], "the other writer's point stays")
    end)
    rec.restore()
    if not ok then
      error(err, 0)
    end

    -- Over the whole row: every process is git or gh, every git argv one gitcmd builds, and the only
    -- writes are the index's fetch and done's update-ref of the last-look point.
    for _, s in ipairs(rec.specs) do
      truthy(s.exe == "git" or s.exe == "gh", ("%s: a process other than git or gh: %s"):format(s.phase, s.exe))
      if s.exe == "git" then
        local op = gitcmd().classify(s.argv)
        truthy(op, ("%s ran an argv gitcmd does not build: %s"):format(s.phase, vim.inspect(s.argv)))
        if op == "update_ref" then
          eq(LAST_LOOK, update_ref_args(s.argv).ref, s.phase)
        elseif WRITE_OPS[op] then
          eq("the Session's first index", s.phase, ("%s ran %s"):format(s.phase, op))
        end
      end
    end
    eq({}, vim.tbl_filter(function(n)
      return n.level == vim.log.levels.ERROR
    end, world.notifications()), "no error shown")
    eq({ vim.fn.resolve(r.dir) }, worktrees(r), "no worktree added")
    repo.assert_unchanged(r)
  end)
end)

-- The static catch-all -------------------------------------------------------------------------------------

---@class confinement.Token
---@field type "name" | "string" | "op"
---@field value string
---@field line integer

local MULTI_OPS = { "...", "..", "==", "~=", "<=", ">=", "::", "//", "<<", ">>" }
local SHORT_ESCAPES = { n = "\n", t = "\t", r = "\r", a = "\a", b = "\b", f = "\f", v = "\v", ["\\"] = "\\", ['"'] = '"', ["'"] = "'" }

---Lua source -> tokens, comments dropped; a string token's value is its content (simple escapes decoded).
---@param src string
---@return confinement.Token[]
local function tokenize(src)
  local tokens, i, line, n = {}, 1, 1, #src
  local function push(type, value, at)
    tokens[#tokens + 1] = { type = type, value = value, line = at }
  end
  local function long_level(at)
    local eqs = src:match("^%[(=*)%[", at)
    return eqs and #eqs or nil
  end
  local function skip_long(from, level)
    local close = "]" .. ("="):rep(level) .. "]"
    local stop = src:find(close, from, true) or n + 1
    local body = src:sub(from, stop - 1)
    local _, breaks = body:gsub("\n", "")
    line = line + breaks
    i = stop + #close
    return body
  end
  while i <= n do
    local c = src:sub(i, i)
    if c == "\n" then
      line, i = line + 1, i + 1
    elseif c:find("%s") then
      i = i + 1
    elseif src:sub(i, i + 1) == "--" then
      local level = long_level(i + 2)
      if level then
        skip_long(i + 4 + level, level)
      else
        i = src:find("\n", i, true) or n + 1
      end
    elseif c == "[" and long_level(i) then
      local level, at = long_level(i), line
      push("string", (skip_long(i + 2 + level, level):gsub("^\n", "")), at)
    elseif c == '"' or c == "'" then
      local out, k = {}, i + 1
      while k <= n do
        local d = src:sub(k, k)
        if d == "\\" then
          local e = src:sub(k + 1, k + 1)
          out[#out + 1] = SHORT_ESCAPES[e] or e
          k = k + 2
        elseif d == c or d == "\n" then
          break
        else
          out[#out + 1] = d
          k = k + 1
        end
      end
      push("string", table.concat(out), line)
      i = k + 1
    elseif c:find("[%w_]") then
      local word = src:match("^[%w_]+", i)
      push("name", word, line)
      i = i + #word
    else
      local op = c
      for _, m in ipairs(MULTI_OPS) do
        if src:sub(i, i + #m - 1) == m then
          op = m
          break
        end
      end
      push("op", op, line)
      i = i + #op
    end
  end
  return tokens
end

---The write and forbidden git subcommands.
local WORDS = {}
for _, w in ipairs({ "fetch", "update-ref", "worktree", "checkout", "switch", "reset", "stash", "branch", "tag", "commit", "merge", "rebase", "push", "gc" }) do
  WORDS[w] = true
end

local CLOSE = { ["{"] = "}", ["("] = ")", ["["] = "]" }

---Where a table constructor holds a write subcommand word as an argv element: a positional string
---element that follows a positional "git" or option ("-..."), or that opens a list holding an option.
---Plus "update-ref" in any string. Keyed fields (kind = "commit"), comparisons, kind lists and field
---specs ({ "commit", "commit", parse }) do not count. An argv literal without any option
---({ "checkout", sha }) passes this tripwire; the guarantee is dynamic: only shell/git.lua runs git
---(the exe catch-all), and its row drives every adapter method and checks every argv it runs is a
---table a gitcmd constructor built (the scanner's own case below pins that this literal is unflagged).
---@param tokens confinement.Token[]
---@return confinement.Token[]
local function subcommand_literals(tokens)
  local hits, stack = {}, {}
  local function end_element(ctx)
    if ctx.cur then
      local only = #ctx.cur == 1 and ctx.cur[1]
      ctx.elems[#ctx.elems + 1] = only and only.type == "string" and only or false
      ctx.cur = nil
    end
  end
  local function is_option(e)
    return e and e.value:sub(1, 1) == "-"
  end
  local function argv_hits(elems)
    local any_option = vim.iter(elems):any(is_option)
    for i, e in ipairs(elems) do
      if e and WORDS[e.value] then
        local argv_like = i == 1 and any_option
        for j = 1, i - 1 do
          argv_like = argv_like or is_option(elems[j]) or (elems[j] and elems[j].value == "git")
        end
        if argv_like then
          hits[#hits + 1] = e
        end
      end
    end
  end
  for _, t in ipairs(tokens) do
    local top = stack[#stack]
    if t.type == "string" and t.value == "update-ref" then
      hits[#hits + 1] = t
    end
    if t.type == "op" and CLOSE[t.value] then
      if top and top.brace then
        top.cur = top.cur or {}
        top.cur[#top.cur + 1] = t
      end
      stack[#stack + 1] = { close = CLOSE[t.value], brace = t.value == "{", elems = {} }
    elseif top and t.type == "op" and t.value == top.close then
      stack[#stack] = nil
      if top.brace then
        end_element(top)
        argv_hits(top.elems)
      end
    elseif top and top.brace and t.type == "op" and (t.value == "," or t.value == ";") then
      end_element(top)
    elseif top and top.brace then
      top.cur = top.cur or {}
      top.cur[#top.cur + 1] = t
    end
  end
  return hits
end

---Where `exe` (or ["exe"]) is assigned the string "git".
---@param tokens confinement.Token[]
---@return confinement.Token[]
local function exe_git(tokens)
  local hits = {}
  for k, t in ipairs(tokens) do
    local key = (t.type == "name" and t.value == "exe")
      or (t.type == "string" and t.value == "exe" and tokens[k - 1] and tokens[k - 1].value == "[" and tokens[k + 1] and tokens[k + 1].value == "]")
    local at = t.type == "name" and k + 1 or k + 2
    local eq_tok, value = tokens[at], tokens[at + 1]
    if key and eq_tok and eq_tok.type == "op" and eq_tok.value == "=" and value and value.type == "string" and value.value == "git" then
      hits[#hits + 1] = value
    end
  end
  return hits
end

local PROCESS_MODULE = "lookout.shell.process"

---The index of the token after a `require` of shell/process starting at `k` (require "m", require("m")),
---or nil when the tokens at `k` are not one.
---@param tokens confinement.Token[]
---@param k integer
---@return integer?
local function after_process_require(tokens, k)
  local t = tokens[k]
  if not (t and t.type == "name" and t.value == "require") then
    return nil
  end
  local at, paren = k + 1, tokens[k + 1] and tokens[k + 1].value == "("
  at = paren and at + 1 or at
  local name = tokens[at]
  if not (name and name.type == "string" and name.value == PROCESS_MODULE) then
    return nil
  end
  at = at + 1
  if paren then
    if not (tokens[at] and tokens[at].value == ")") then
      return nil
    end
    at = at + 1
  end
  return at
end

---Each use of shell/process's run that does not hand it a table constructor whose `exe` is a string
---literal in `allowed`, and each binding of the module to a name other than `process`. shell/process
---accepts only "git" and "gh"; this keeps git confined to the adapter even when the exe is indirect:
---`local GIT = "git"; process.run({ exe = GIT })`, `process.run(spec, cb)`, `local run = process.run`,
---`process["run"](...)` and `require("lookout.shell.process").run(...)` are all flagged. A second alias
---of the module (`local p = process`) is beyond this scan; the adapter rows check every argv git runs.
---@param tokens confinement.Token[]
---@param allowed table<string, true>   the exe literals this file may pass
---@return confinement.Token[]
local function unproven_runs(tokens, allowed)
  local hits = {}
  local function flag(at, what)
    hits[#hits + 1] = { type = "op", value = what, line = at.line }
  end
  for k, t in ipairs(tokens) do
    -- the reference: process.run, process["run"], require("lookout.shell.process").run
    local ref
    local after_require = after_process_require(tokens, k)
    if t.type == "name" and t.value == "process" and (k == 1 or tokens[k - 1].value ~= ".") then
      if tokens[k + 1] and tokens[k + 1].value == "." and tokens[k + 2] and tokens[k + 2].value == "run" then
        ref = k + 2
      elseif tokens[k + 1] and tokens[k + 1].value == "[" and tokens[k + 2] and tokens[k + 2].value == "run" and tokens[k + 3] and tokens[k + 3].value == "]" then
        ref = k + 3
      end
    elseif after_require then
      local dot, field = tokens[after_require], tokens[after_require + 1]
      if dot and dot.value == "." and field and field.value == "run" then
        ref = after_require + 1
      elseif not (dot and dot.value == ".") then
        local eq_tok = tokens[k - 1]
        local bound_to = eq_tok and eq_tok.value == "=" and tokens[k - 2]
        if not (bound_to and bound_to.type == "name" and bound_to.value == "process") then
          flag(t, "shell/process bound to a name other than process")
        end
      end
    end
    if ref then
      local open, brace = tokens[ref + 1], tokens[ref + 2]
      if not (open and open.value == "(" and brace and brace.value == "{") then
        flag(tokens[ref], "process.run without a spec table constructor")
      else
        local depth, exe, literal = 0, nil, false
        local i = ref + 2
        while tokens[i] do
          local v = tokens[i].value
          if tokens[i].type == "op" and (v == "{" or v == "(" or v == "[") then
            depth = depth + 1
          elseif tokens[i].type == "op" and (v == "}" or v == ")" or v == "]") then
            depth = depth - 1
            if depth == 0 then
              break
            end
          elseif depth == 1 and tokens[i].type == "name" and v == "exe" and tokens[i + 1] and tokens[i + 1].value == "=" then
            local value, after = tokens[i + 2], tokens[i + 3]
            exe = value
            literal = value
              and value.type == "string"
              and after ~= nil
              and after.type == "op"
              and (after.value == "," or after.value == "}" or after.value == ";")
          end
          i = i + 1
        end
        if not exe then
          flag(tokens[ref], "process.run with no exe field")
        elseif not literal then
          flag(exe, "process.run with an exe that is not a string literal")
        elseif not allowed[exe.value] then
          flag(exe, ("process.run with exe = %q"):format(exe.value))
        end
      end
    end
  end
  return hits
end

---"file:line: value" for each hit.
local function located(file, hits)
  return vim.tbl_map(function(h)
    return ("%s:%d: %q"):format(file, h.line, h.value)
  end, hits)
end

describe("git write confinement catch-all", function()
  it("catch-all: only shell/git.lua passes exe = \"git\" to process.run", function()
    local offences = {}
    for _, file in ipairs(scan.shipped_lua()) do
      if file ~= GIT_ADAPTER then
        vim.list_extend(offences, located(file, exe_git(tokenize(scan.read(file)))))
      end
    end
    eq({}, offences, "exe = \"git\" outside " .. GIT_ADAPTER)
  end)

  it("catch-all: every process.run hands a literal exe, \"git\" only in shell/git.lua and \"gh\" elsewhere", function()
    local offences = {}
    for _, file in ipairs(scan.shipped_lua()) do
      local allowed = file == GIT_ADAPTER and { git = true } or { gh = true }
      vim.list_extend(offences, located(file, unproven_runs(tokenize(scan.read(file)), allowed)))
    end
    eq({}, offences, "a process.run whose exe is not proven by a literal")
    eq({}, unproven_runs(tokenize(scan.read(GIT_ADAPTER)), { git = true }), "the adapter's own runs pass")
    truthy(#unproven_runs(tokenize(scan.read(GIT_ADAPTER)), {}) > 0, "the scan sees the adapter's process.run")
  end)

  it("catch-all: only core/gitcmd.lua holds git write subcommand literals", function()
    local offences = {}
    for _, file in ipairs(scan.shipped_lua()) do
      if file ~= OWNER then
        vim.list_extend(offences, located(file, subcommand_literals(tokenize(scan.read(file)))))
      end
    end
    eq({}, offences, "git write subcommands outside " .. OWNER)
    truthy(#subcommand_literals(tokenize(scan.read(OWNER))) > 0, "the scan finds the owner's own literals")
  end)

  it("catch-all scanner: flags argv literals and exe = \"git\", ignores comments, keyed fields and kind lists", function()
    local flagged = {
      'local argv = { "checkout", "--detach", sha }',
      'run({ "-C", dir, "reset", "--hard" })',
      'local a = { "git", "push", "origin" }',
      'local a = { "--no-pager", "stash" }',
      "local s = 'update-ref'",
      'local a = { [[gc]], "--auto" }',
      'local a = { "fetch"; "--quiet", remote }',
    }
    for _, src in ipairs(flagged) do
      eq(1, #subcommand_literals(tokenize(src)), src)
    end
    eq(1, #exe_git(tokenize('process.run({ exe = "git", argv = argv }, cb)')))
    eq(1, #exe_git(tokenize("local spec = { [\"exe\"] = 'git' }")))
    local clean = {
      'local argv = { "checkout", sha }', -- knowingly unflagged: no option, no "git"; the sibling row's judge covers it
      '-- { "checkout", sha }',
      '--[[ { "push", origin } ]]',
      '--[==[ local s = "update-ref" ]==]',
      'local k = { kind = "commit", sha = sha }',
      'if head.kind == "branch" then end',
      'local kinds = { "open_pr", "merged_pr", "commit", "branch" }',
      'local one = { "commit" }',
      'local spec = { "commit", "commit", optional(parse) }',
      'local text = "commit " .. sha',
      'local doc = [[ { "checkout", x } ]]',
      'f("push", x)',
      'local t = { label = ("%s"):format("tag"), "x" }',
    }
    for _, src in ipairs(clean) do
      eq(0, #subcommand_literals(tokenize(src)), src)
    end
    for _, src in ipairs({ 'local exe = "gh"', 'if spec.exe == "git" then end', '-- exe = "git"', 'local s = "exe = git"' }) do
      eq(0, #exe_git(tokenize(src)), src)
    end
  end)

  it("catch-all scanner: flags a process.run whose exe is indirect, missing or not allowed", function()
    local gh_only = { gh = true }
    for _, src in ipairs({
      'local GIT = "git"; process.run({ exe = GIT, argv = argv }, cb)',
      "process.run(spec, cb)",
      "local run = process.run",
      'process.run({ exe = "g" .. "it", argv = argv }, cb)',
      'process.run({ exe = "git", argv = argv }, cb)',
      'process.run({ argv = { "status" } }, cb)',
      'process["run"]({ exe = GIT }, cb)',
      'require("lookout.shell.process").run({ exe = "git" }, cb)',
      'local p = require("lookout.shell.process")',
    }) do
      eq(1, #unproven_runs(tokenize(src), gh_only), src)
    end
    for _, src in ipairs({
      'process.run({ exe = "gh", argv = argv, cwd = cwd, stdin = stdin }, cb)',
      'process.run({ argv = { "x" }, exe = "gh" }, cb)',
      'local process = require("lookout.shell.process")',
      'local entries = require("lookout.shell.process").entries()',
      '-- process.run({ exe = GIT })',
      'local s = "process.run(spec)"',
      "w.process.run(spec, cb)",
    }) do
      eq(0, #unproven_runs(tokenize(src), gh_only), src)
    end
  end)
end)
