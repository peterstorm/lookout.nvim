-- Owned rule (FR-074, AS-019, AD-22): on a missing git object, refetch once, then report object_missing.
-- Owner: lua/lookout/orchestrator/object_store.lua (read_objects via objects:reads; it alone holds the
-- recorded OIDs and the fetch queue, AD-23).
--
-- Rows:
--   owner          one row per ObjectNeed kind (pr, oids, pr_oids), read through objects:reads over a
--                  repository whose object is gone locally (its ref deleted, pruned): origin serves it
--                  -> one git fetch, the read answers; origin lacks it -> one refetch, then
--                  object_missing{sha, pr?}, one notice the first time and none for the next miss.
--                  The repository is an in-memory GitPort answering on the event loop: the real adapter
--                  (shell/git.lua) is not the owner's.
--   parallel-miss  three reads of the same missing head via async.all -> one git fetch, all three answer.
--   hunks          orchestrator/hunk_cache.lua over a Session built as setup builds it
--                  (Session.for_dir over session_ports(config)), real git behind the logging shim, in a
--                  temp repository whose PR heads were synced and then lost locally: origin serves the
--                  head -> one git fetch in the shim log, hunks answers; origin lacks it -> one
--                  refetch, then object_missing{sha, pr}, one notice the first time and none for the
--                  next PR's miss.
--   reviewed       orchestrator/reviewed.lua's read over the same Session, built as wiring/review builds
--                  it, the reviewed ref behind the PR's loaded head, that head lost locally: origin
--                  serves it -> rev_list_count and is_ancestor share one git fetch, the baseline answers;
--                  origin lacks it -> one refetch, then object_missing{sha, pr}, one notice the first
--                  time and none for the next PR's miss.
--   review         orchestrator/review.lua through the real setup in CT-5's review world (the stand-in
--                  gh serving #142, keys through nvim_feedkeys, :Review through nvim_cmd), #142's head
--                  lost locally once its review tab showed its first file:
--                  file reads, for #142 open, merged and closed: <CR> on another file -> origin serves
--                  the head: one git fetch, the pane shows the file's head lines; origin lacks it: one
--                  refetch, object_missing{sha, pr}, one notice, the pane keeps its file, and the next
--                  file's miss one refetch and no notice;
--                  :Review worktree (Checkouts:create, the read inside objects:read_objects): origin
--                  serves the head -> one git fetch, the checkout added detached at it and the tab reopened
--                  `checked out · private`; origin lacks it -> one refetch, one notice, the snapshot
--                  review stays and no checkout is added; the next :Review worktree one refetch, no notice.
--   object_buf     shell/object_buf.lua in the same review tab: the object buffer of a file whose head
--                  read refetched is lookout's own lookout://<repo-key>/<sha>/<path>, read-only and
--                  b:lookout_safe, holding the lines the read answered; a file whose read ended in
--                  object_missing gets no object buffer and the pane keeps the file it showed.
--   fugitive       shell/fugitive.lua in the same review tab with vim-fugitive loaded (tests/deps): origin
--                  serves the lost head -> one git fetch (Review's reads join it, fugitive fetches
--                  nothing), the pane's buffer is fugitive's fugitive://<common dir>//<head>/<path>,
--                  b:lookout_safe and read-only, holding the head's lines, and fugitive reads that blob
--                  only after the refetch completed; origin lacks it -> one refetch, object_missing{sha,
--                  pr}, one notice, no fugitive buffer of the file and no fugitive read of its blob, the
--                  pane keeps its file, and the next file's miss one refetch and no notice.
--   comments      orchestrator/comments.lua through the same setup, #142's head lost locally once its
--                  tab showed its first file: c on the pane's line reads the lines it anchors to at the
--                  pushed head, and s reads the PR's -U3 diff from its merge base (the lines GitHub can
--                  place a comment on): origin serves the head -> one git fetch, the composer or the submit
--                  view opens; origin lacks it -> one refetch, object_missing{sha, pr}, one notice, nothing
--                  opens, and the next key's miss one refetch and no notice. Placement: a draft written at
--                  #142's head, #142 then force-pushed to one commit on its base and the old head lost
--                  locally; R places the draft through its drift from the old head: origin still holds it
--                  (refs/keep/old) -> one git fetch of it, the draft follows its code (↷); origin pruned
--                  it -> each orchestrator reading that drift (Review's panel, Comments' signs) refetches
--                  once (joined when both are out at once), object_missing{sha, pr} noticed once, the
--                  draft outdated; the next R the same, and no second notice.
--   targets        orchestrator/targets.lua's commit read through the same setup: `:Review <sha>` of
--                  #142's head, lost locally -> one git fetch and the commit review opens; origin lacking
--                  it -> one refetch, object_missing{sha}, one notice, no tab; the next sha one refetch, no
--                  notice.
--   history        orchestrator/history.lua's catch-up range log through the same setup: `:Review since
--                  <sha>` from a start lost locally (#142's head) -> one git fetch and the catch-up opens
--                  over <sha>..main; origin lacking it -> one refetch, object_missing{sha}, one notice, no
--                  tab; the next start one refetch, no notice.
--   direct         the readers whose object no real repository loses before the read: History's blame
--                  of HEAD and Targets' branch read of the default branch's tip (local refs no prune
--                  removes), Interdiff's reviewed head and BranchReview's merge base (lost only between
--                  the read that brought them and this one). Each is built over the hunks row's Session
--                  as its wiring builds it, reading PR n's head lost locally (History's and Targets' git
--                  port the Session's, ports.local_git, its ref read naming that head): origin serves it
--                  -> one git fetch, the read answers; origin lacks it -> one refetch, object_missing{sha,
--                  pr?}, one notice the first time and none for the next PR's miss.
--   blame          blame-to-PR through setup, `<leader>rb` on a line whose commit the repository holds: in
--                  fugitive's `:Git blame` buffer (fugitive just read that commit) and, without fugitive,
--                  on the file itself (History's blame of HEAD, a local ref): no git fetch, the line's PR
--                  shows in the peek float. A missing commit's blame is the direct rows' History row.
--   not covered    a fugitive blame line whose commit is lost locally after fugitive read it: fugitive
--                  names the commit abbreviated (FugitiveBlamePick.rev), which no fetch can name. The
--                  catch-all's (1) and (3) confine shell/fugitive.lua: it neither fetches nor reads an
--                  object but through object_store.lua.
--   catch-all     static: (1) outside object_store.lua, shell/git.lua and shell/ports.lua no file calls
--                  fetch or an object-reading method on a git value; (2) in lua/lookout/types/,
--                  lookout.GitPort is a field type only in SessionPorts and the ObjectStore's ports, every
--                  other git field is lookout.LocalGitPort, which declares none of those methods;
--                  (3) shell/object_buf.lua and shell/fugitive.lua neither require lookout.shell.git nor
--                  call process.run; (4) the literals "pr_oids" and "oids" appear only in
--                  core/object_need.lua and orchestrator/object_store.lua.

local repo = require("support.repo")
local rw = require("acceptance.support.review_world")
local world = require("support.world")

local ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
local OWNER = "lua/lookout/orchestrator/object_store.lua"
local NOTIFY = "lookout.shell.notify"

local OBJECT_READS = { "show", "diff", "diff_files", "log", "merge_base", "rev_list_count", "is_ancestor", "check_attr", "blame_line" }

local function ok(v)
  return { ok = true, value = v }
end

local function err(e)
  return { ok = false, error = e }
end

local function sha(n)
  return ("%040x"):format(n)
end

local FACTS = {
  toplevel = "/repo",
  common_dir = "/repo/.git",
  head = { kind = "branch", name = "main" },
  remotes = {},
  remote_heads = {},
  github = { reason = "origin", repo = { host = "github.com", owner = "o", name = "r" }, fetch = { kind = "remote", remote = "origin" } },
  default_branch = "main",
}

-- An in-memory repository with a remote ------------------------------------------------------------------

---A GitPort over local refs and objects and the objects origin serves. Every answer arrives on a later
---turn of the event loop, as the real adapter's do. `fetch_log` stands in for the git shim's log.
local function repository()
  local r = { refs = {}, objects = {}, origin = {}, fetch_log = {} }

  local function later(cb, answer)
    vim.schedule(function()
      cb(answer)
    end)
  end

  function r.fetch(remote, specs, cb)
    r.fetch_log[#r.fetch_log + 1] = { remote = remote, specs = vim.deepcopy(specs) }
    for _, s in ipairs(specs) do
      if not r.origin[s.oid] then
        return later(cb, err({ kind = "fetch_failed", from = "remote", op = "fetch", detail = "upload-pack: not our ref " .. s.oid }))
      end
    end
    for _, s in ipairs(specs) do
      r.objects[s.oid], r.refs[s.ref] = true, s.oid
    end
    later(cb, ok(nil))
  end

  function r.read_ref(ref, cb)
    later(cb, ok(r.refs[ref]))
  end

  function r.show(rev, path, cb)
    if not r.objects[rev] then
      return later(cb, err({ kind = "object_missing", sha = rev }))
    end
    later(cb, ok({ path .. " at " .. rev }))
  end

  function r.merge_base(a, b, cb)
    for _, oid in ipairs({ a, b }) do
      if not r.objects[oid] then
        return later(cb, err({ kind = "object_missing", sha = oid }))
      end
    end
    later(cb, ok(a))
  end

  ---Deletes the ref and loses the object, as a prune and a gc would.
  function r.lose(ref, oid)
    r.refs[ref], r.objects[oid] = nil, nil
  end

  return r
end

---The notify module as a new Neovim session loads it, with vim.notify replaced by a stand-in.
---@return table notify, string[] shown
local function fresh_notices()
  package.loaded[NOTIFY] = nil
  local notify, shown = require(NOTIFY), {}
  local real = vim.notify
  vim.notify = function(msg)
    shown[#shown + 1] = msg
  end
  local unregister
  unregister = after_each_check(function()
    vim.notify = real
    package.loaded[NOTIFY] = nil
    unregister()
  end)
  return notify, shown
end

---The owner over `repo`, its background port the real shell/notify.background.
local function owner(repo, notify)
  return require("lookout.orchestrator.object_store").new(FACTS, { git = repo, background = notify.background, log = function() end })
end

---Runs `start(cb)` and waits on the event loop for its one answer.
local function answer_of(start, what)
  local got
  start(function(r)
    got = r
  end)
  return await(function()
    return got
  end, nil, what)
end

local function need()
  return require("lookout.core.object_need")
end

-- The owner's rows: one per ObjectNeed kind ------------------------------------------------------------------

---Each kind: how to build its need, how its read and its missing object look, and how to make the
---object gone locally and (when `served`) on origin.
local KINDS = {
  {
    kind = "pr",
    setup = function(repo, objects, served)
      repo.origin[sha(1)], repo.origin[sha(2)] = served or nil, served or nil
      repo.objects[sha(1)], repo.objects[sha(2)] = true, true
      repo.refs["refs/lookout/pr/7"], repo.refs["refs/lookout/base/7"] = sha(1), sha(2)
      answer_of(function(cb)
        objects:fetch_pr(7, { head = sha(1), base = sha(2) }, cb)
      end, "fetch_pr")
      repo.lose("refs/lookout/pr/7", sha(1))
      return need().pr(7)
    end,
    read = function(reads, cb)
      reads.show(sha(1), "a.lua", cb)
    end,
    answer = { "a.lua at " .. sha(1) },
    missing = { kind = "object_missing", sha = sha(1), pr = 7 },
  },
  {
    kind = "oids",
    setup = function(repo, _, served)
      repo.origin[sha(5)], repo.origin[sha(6)] = served or nil, true
      repo.objects[sha(6)] = true
      return need().oids({ sha(5), sha(6) }).value
    end,
    read = function(reads, cb)
      reads.merge_base(sha(5), sha(6), cb)
    end,
    answer = sha(5),
    missing = { kind = "object_missing", sha = sha(5) },
  },
  {
    kind = "pr_oids",
    setup = function(repo, objects, served)
      repo.origin[sha(1)], repo.origin[sha(3)] = true, served or nil
      repo.objects[sha(1)] = true
      repo.refs["refs/lookout/pr/7"] = sha(1)
      answer_of(function(cb)
        objects:fetch_pr(7, { head = sha(1) }, cb)
      end, "fetch_pr")
      repo.lose("refs/lookout/commit/" .. sha(3), sha(3))
      return need().pr_oids(7, { sha(3) }).value
    end,
    read = function(reads, cb)
      reads.merge_base(sha(1), sha(3), cb)
    end,
    answer = sha(1),
    missing = { kind = "object_missing", sha = sha(3), pr = 7 },
  },
}

for _, k in ipairs(KINDS) do
  describe("owner: objects:reads(need." .. k.kind .. ")", function()
    it("origin serves the object: one git fetch, the read answers", function()
      local notify, shown = fresh_notices()
      local repo = repository()
      local objects = owner(repo, notify)
      local n = k.setup(repo, objects, true)
      repo.fetch_log = {}
      local got = answer_of(function(cb)
        k.read(objects:reads(n), cb)
      end, "the read")
      eq(ok(k.answer), got)
      eq(1, #repo.fetch_log)
      eq({}, shown)
    end)

    it("origin lacks the object: one refetch, then object_missing, one notice the first time and none for the next", function()
      local notify, shown = fresh_notices()
      local repo = repository()
      local objects = owner(repo, notify)
      local n = k.setup(repo, objects, false)
      repo.fetch_log = {}
      local got = answer_of(function(cb)
        k.read(objects:reads(n), cb)
      end, "the read")
      eq(err(k.missing), got)
      eq(1, #repo.fetch_log)
      eq({ require("lookout.core.result").describe(k.missing) }, shown)

      repo.fetch_log = {}
      local next_miss = answer_of(function(cb)
        objects:reads(need().oids({ sha(9) }).value).show(sha(9), "b.lua", cb)
      end, "the next read")
      eq(err({ kind = "object_missing", sha = sha(9) }), next_miss)
      eq(1, #repo.fetch_log)
      eq(1, #shown)
    end)
  end)
end

describe("parallel-miss", function()
  it("three reads of the same missing head via async.all: one git fetch, all three answer", function()
    local async = require("lookout.async")
    local notify, shown = fresh_notices()
    local repo = repository()
    local objects = owner(repo, notify)
    local n = KINDS[1].setup(repo, objects, true)
    repo.fetch_log = {}
    local results
    async.run(function()
      local reads = objects:reads(n)
      local function read(cb)
        reads.show(sha(1), "a.lua", cb)
      end
      results = async.all({ read, read, read })
    end)
    await(function()
      return results
    end, nil, "three reads")
    local answer = ok({ "a.lua at " .. sha(1) })
    eq({ answer, answer, answer }, results)
    eq(1, #repo.fetch_log)
    eq({}, shown)
  end)
end)

-- The hunks row: HunkCache over a Session built as setup builds it ---------------------------------------------

local SLUG = "lookout/refetch"
local FILE = "a.lua"

---Every lookout module unloaded, so what the row requires next loads as a new Neovim session would:
---nothing noticed yet.
local function fresh_lookout()
  for name in pairs(package.loaded) do
    if name == "lookout" or vim.startswith(name, "lookout.") then
      package.loaded[name] = nil
    end
  end
end

---Deletes `refs` from the working repository and prunes what only they reached: `oid` is gone locally.
---@param r lookout.test.Repo
---@param refs string[]
---@param oid string
local function lose_locally(r, refs, oid)
  for _, ref in ipairs(refs) do
    r:query({ "update-ref", "-d", ref })
  end
  r:query({ "reflog", "expire", "--expire=now", "--all" })
  r:query({ "gc", "--prune=now", "--quiet" })
  local _, code = r:query({ "cat-file", "-e", oid .. "^{commit}" }, { allow_failure = true })
  truthy(code ~= 0, "precondition: " .. oid .. " is gone locally")
end

---Removes PR n's head from the origin, as a force push that dropped it would: no fetch can restore it.
---@param r lookout.test.Repo
---@param n integer
local function lose_in_origin(r, n)
  r:origin_git({ "update-ref", "-d", ("refs/pull/%d/head"):format(n) })
  r:origin_git({ "gc", "--prune=now", "--quiet" })
end

---The PrSummary Overlay hands hunks: PR n at `head`, touching FILE.
---@return lookout.PrSummary
local function summary(n, head)
  return { number = n, head_oid = head, files = { { path = FILE } } }
end

---A temp repository (main adds FILE, pushed; PR #1 and #2 change one line each, in the origin only)
---whose origin reads as github.com/<SLUG> while fetches reach its bare origin; the Session built as
---setup builds it over `ports`, both PR heads synced to refs/lookout/pr/<n>; and a HunkCache over the
---Session.
---@return { r: lookout.test.Repo, base: string, heads: string[], session: lookout.Session, ports: lookout.LateSessionPorts, cache: lookout.HunkCache }
local function hunks_world()
  fresh_lookout()
  local r = repo.new()
  r:commit({ [FILE] = "one\ntwo\nthree\n" }, "add " .. FILE)
  r:push("main")
  local w = { r = r, base = r:rev("HEAD") }
  w.heads = {
    r:pr_head(1, { files = { [FILE] = "one\nTWO\nthree\n" } }),
    r:pr_head(2, { files = { [FILE] = "one\ntwo\nTHREE\n" } }),
  }
  local url = ("https://github.com/%s.git"):format(SLUG)
  r:query({ "config", "remote.origin.url", url })
  r:query({ "config", ("url.%s.insteadOf"):format(r.origin), url })
  local config = require("lookout.core.config").parse({ repos = { [vim.uv.fs_realpath(r.dir)] = SLUG } })
  truthy(config.ok, vim.inspect(config.error))
  w.ports = require("lookout.shell.ports").session_ports(config.value)
  local built = answer_of(function(cb)
    w.session = require("lookout.orchestrator.session").for_dir(r.dir, w.ports, cb)
  end, "Session.for_dir")
  truthy(built.ok, "Session.for_dir: " .. vim.inspect(built.error))
  local synced = answer_of(function(cb)
    w.session:objects():sync_heads({ { pr = 1, head = w.heads[1] }, { pr = 2, head = w.heads[2] } }, cb)
  end, "sync_heads")
  truthy(synced.ok, "sync_heads: " .. vim.inspect(synced.error))
  w.cache = require("lookout.orchestrator.hunk_cache").new(w.session)
  return w
end

---hunks of PR n in FILE, answered, with the git fetches the shim logged while it ran.
---@return lookout.Result answer, table[] fetches
local function hunks_of(w, n)
  world.git_log()
  local got = answer_of(function(cb)
    w.cache:hunks(summary(n, w.heads[n]), FILE, cb)
  end, ("hunks of PR #%d"):format(n))
  return got, world.git_calls("fetch")
end

describe("row: orchestrator/hunk_cache.lua hunks", function()
  it("origin serves the lost head: one git fetch, hunks answers", function()
    local w = hunks_world()
    lose_locally(w.r, { "refs/lookout/pr/1" }, w.heads[1])
    local got, fetches = hunks_of(w, 1)
    truthy(got.ok, "hunks: " .. vim.inspect(got.error))
    eq(w.base, got.value.merge_base)
    eq(FILE, got.value.diff.path)
    eq(1, #got.value.diff.hunks)
    eq({ "one", "two", "three" }, got.value.base_lines)
    eq(1, #fetches, "git fetches")
    eq({}, world.notifications())
  end)

  it("origin lacks the lost head: one refetch, then object_missing, one notice the first time and none for the next", function()
    local w = hunks_world()
    for n = 1, 2 do
      lose_locally(w.r, { "refs/lookout/pr/" .. n }, w.heads[n])
      lose_in_origin(w.r, n)
    end
    local describe_error = require("lookout.core.result").describe

    local got, fetches = hunks_of(w, 1)
    local missing = { kind = "object_missing", sha = w.heads[1], pr = 1 }
    eq(err(missing), got)
    eq(1, #fetches, "one refetch")
    eq({ describe_error(missing) }, vim.tbl_map(function(n)
      return n.msg
    end, world.notifications()))

    got, fetches = hunks_of(w, 2)
    eq(err({ kind = "object_missing", sha = w.heads[2], pr = 2 }), got)
    eq(1, #fetches, "one refetch")
    eq(1, #world.notifications(), "no second notice of object_missing")
  end)
end)

-- The reviewed row: Reviewed over the same Session -------------------------------------------------------------

---Reviewed over the hunks world's Session, built as wiring/review builds it (its ObjectStore, the Session
---ports' git narrowed by ports.local_git, their background), with refs/lookout/reviewed/<n> of both PRs
---at main's commit: a reviewed head behind each PR's loaded head.
---@param w table  a hunks_world
---@return lookout.Reviewed
local function reviewed_over(w)
  for n = 1, 2 do
    w.r:query({ "update-ref", "refs/lookout/reviewed/" .. n, w.base })
  end
  local ports = require("lookout.shell.ports")
  return require("lookout.orchestrator.reviewed").new(w.session:objects(), { git = ports.local_git(w.ports.git), background = w.ports.background })
end

---reviewed:read of PR n at its loaded head, answered, with the git fetches the shim logged while it ran.
---@return lookout.Result answer, table[] fetches
local function reviewed_read(w, reviewed, n)
  world.git_log()
  local got = answer_of(function(cb)
    reviewed:read(n, w.heads[n], cb)
  end, ("reviewed:read of PR #%d"):format(n))
  return got, world.git_calls("fetch")
end

describe("row: orchestrator/reviewed.lua read", function()
  it("origin serves the lost head: one git fetch, the baseline's commit count and rebase flag answer", function()
    local w = hunks_world()
    local reviewed = reviewed_over(w)
    lose_locally(w.r, { "refs/lookout/pr/1" }, w.heads[1])
    local got, fetches = reviewed_read(w, reviewed, 1)
    eq(ok({ kind = "behind", baseline = { reviewed = w.base, commits = 1, rebased = false } }), got)
    eq(1, #fetches, "git fetches: rev_list_count and is_ancestor share one refetch")
    eq({}, world.notifications())
  end)

  it("origin lacks the lost head: one refetch, then object_missing, one notice the first time and none for the next", function()
    local w = hunks_world()
    local reviewed = reviewed_over(w)
    for n = 1, 2 do
      lose_locally(w.r, { "refs/lookout/pr/" .. n }, w.heads[n])
      lose_in_origin(w.r, n)
    end
    local missing = { kind = "object_missing", sha = w.heads[1], pr = 1 }

    local got, fetches = reviewed_read(w, reviewed, 1)
    eq(err(missing), got)
    eq(1, #fetches, "one refetch")
    eq({ require("lookout.core.result").describe(missing) }, vim.tbl_map(function(n)
      return n.msg
    end, world.notifications()))

    got, fetches = reviewed_read(w, reviewed, 2)
    eq(err({ kind = "object_missing", sha = w.heads[2], pr = 2 }), got)
    eq(1, #fetches, "one refetch")
    eq(1, #world.notifications(), "no second notice of object_missing")
  end)
end)

-- The review rows: a review tab through setup (CT-5's review world) -----------------------------------------------

local REVIEW_WAIT_MS = 4 * world.WAIT_MS
local SETTLE_MS = 300 -- after a read's outcome: long enough for a further fetch or line to show up

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

---The pane's buffer when it shows `path`, else nil.
---@param path string
---@return integer?
local function pane_showing(path)
  local _, buf = rw.pane()
  return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path) and buf or nil
end

---Every buffer's name.
---@return string[]
local function buffer_names()
  return vim.tbl_map(vim.api.nvim_buf_get_name, vim.api.nvim_list_bufs())
end

---lookout's own object buffer name of `path` at `sha` in the review world's repository.
local function object_name(sha, path)
  local key = require("lookout.core.repo").repo_key({ host = "github.com", owner = "lookout", name = "demo" })
  return ("lookout://%s/%s/%s"):format(key, sha, path)
end

---it(), then `:Review close` of every review tab left open while lookout is still loaded, so its work in
---flight drops before the world's reset unloads lookout.
local function case(name, fn)
  it(name, function()
    local ok, e = xpcall(fn, debug.traceback)
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      if vim.t[tab].lookout_panel ~= nil then
        vim.api.nvim_set_current_tabpage(tab)
        pcall(review, "close")
      end
    end
    settle(100)
    if not ok then
      error(e, 0)
    end
  end)
end

---The review world with #142 in `state` ("OPEN", "MERGED" or "CLOSED"), set up as a user would (with
---the optional plugins `deps` loaded from tests/deps first), and `:Review 142` open with its first file,
---src/auth.lua, in the pane.
---@param state "OPEN"|"MERGED"|"CLOSED"
---@param deps string[]?
---@return review_world.World
local function open_review(state, deps)
  local w = rw.new()
  local pr = w:pr()
  pr.state = state
  pr.merged_by = state == "MERGED" and "bob" or nil
  pr.closed_by = state == "CLOSED" and "alice" or nil
  w:serve()
  w:enter()
  if deps then
    world.use_deps(deps)
  end
  require("lookout").setup(w:setup_opts())
  review(tostring(rw.PR))
  await(function()
    local buf = pane_showing("src/auth.lua")
    return buf and vim.deep_equal(rw.lines("head", "src/auth.lua"), rw.buf_lines(buf))
  end, REVIEW_WAIT_MS, "#142's first file in the pane")
  settle(SETTLE_MS)
  return w
end

---#142's head gone from the working repository (its refs deleted, pruned), and with `origin_too` from
---the origin as well, so no fetch can restore it.
---@param w review_world.World
---@param origin_too boolean
local function lose_review_head(w, origin_too)
  lose_locally(w.repo, { "refs/lookout/pr/" .. rw.PR, "refs/lookout/reviewed/" .. rw.PR }, w:pr().head)
  if origin_too then
    w.repo:origin_git({ "update-ref", "-d", ("refs/pull/%d/head"):format(rw.PR) })
    w.repo:origin_git({ "update-ref", "-d", "refs/heads/" .. rw.HEAD_REF })
    w.repo:origin_git({ "gc", "--prune=now", "--quiet" })
  end
end

---Opens `path` from the panel (<CR> on its line) with a fresh git shim log.
---@param path string
local function open_file(path)
  world.git_log()
  rw.focus_file(path)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
end

---Waits for the one refetch a read that misses starts, then for its outcome to settle; answers the git
---fetches the shim logged since the shim log was started.
---@param what string
---@return table[]
local function refetched(what)
  await(function()
    return #world.git_calls("fetch") > 0
  end, REVIEW_WAIT_MS, what .. ": the refetch")
  settle(SETTLE_MS)
  return world.git_calls("fetch")
end

local function messages()
  return vim.tbl_map(function(n)
    return n.msg
  end, world.notifications())
end

---@param w review_world.World
---@return lookout.err.ObjectMissing
local function head_missing(w)
  return { kind = "object_missing", sha = w:pr().head, pr = rw.PR }
end

for _, s in ipairs({ { state = "OPEN", what = "an open PR" }, { state = "MERGED", what = "a merged PR" }, { state = "CLOSED", what = "a closed PR" } }) do
  describe("row: orchestrator/review.lua file reads of " .. s.what, function()
    case("origin serves the lost head: one git fetch, the file's head read answers and the pane shows it", function()
      local w = open_review(s.state)
      lose_review_head(w, false)
      open_file("src/user.lua")
      local buf = await(function()
        return pane_showing("src/user.lua")
      end, REVIEW_WAIT_MS, "src/user.lua in the pane")
      eq(rw.lines("head", "src/user.lua"), rw.buf_lines(buf))
      eq(1, #world.git_calls("fetch"), "git fetches")
      eq({}, messages())
    end)

    case("origin lacks the lost head: one refetch, then object_missing, one notice the first time and none for the next", function()
      local w = open_review(s.state)
      lose_review_head(w, true)
      open_file("src/user.lua")
      eq(1, #refetched("the read of src/user.lua"), "one refetch")
      eq({ require("lookout.core.result").describe(head_missing(w)) }, messages())
      truthy(pane_showing("src/auth.lua"), "the pane keeps the file it showed")

      open_file("src/util.lua")
      eq(1, #refetched("the read of src/util.lua"), "one refetch")
      eq(1, #messages(), "no second notice of object_missing: " .. vim.inspect(messages()))
    end)
  end)
end

describe("row: orchestrator/review.lua :Review worktree (Checkouts:create as the read inside objects:read_objects)", function()
  ---The private checkout of #142 git lists, if any.
  local function private_checkout(w)
    return vim.iter(rw.worktrees(w.repo)):find(function(wt)
      return vim.startswith(wt.path, w.git_dir .. "/lookout/worktrees/")
    end)
  end

  local function mode_line()
    return rw.panel() and rw.panel_lines()[2] or ""
  end

  case("origin serves the lost head: one git fetch, the checkout is added at the head and the tab reopens in it", function()
    local w = open_review("OPEN")
    lose_review_head(w, false)
    world.git_log()
    review("worktree")
    await(function()
      return vim.endswith(mode_line(), "checked out · private")
    end, REVIEW_WAIT_MS, "the review reopened in the private checkout")
    eq(1, #world.git_calls("fetch"), "git fetches")
    local wt = assert(private_checkout(w), "the private checkout of #142")
    eq({ w:pr().head, true }, { wt.head, wt.detached })
    eq({}, messages())
  end)

  case("origin lacks the lost head: one refetch, then object_missing, one notice the first time and none for the next", function()
    local w = open_review("OPEN")
    lose_review_head(w, true)
    world.git_log()
    review("worktree")
    eq(1, #refetched(":Review worktree"), "one refetch")
    eq({ require("lookout.core.result").describe(head_missing(w)) }, messages())
    truthy(vim.endswith(mode_line(), "snapshot"), "the snapshot review stays: " .. mode_line())
    eq(nil, private_checkout(w), "no private checkout")

    world.git_log()
    review("worktree")
    eq(1, #refetched("the second :Review worktree"), "one refetch")
    eq(1, #messages(), "no second notice of object_missing: " .. vim.inspect(messages()))
  end)
end)

describe("row: shell/object_buf.lua (shows only what Review read)", function()
  case("the object buffer holds the lines Review's refetched read answered, and none opens for an object Review could not read", function()
    local w = open_review("OPEN")
    local head = w:pr().head
    lose_review_head(w, false)
    open_file("src/user.lua")
    local buf = await(function()
      return pane_showing("src/user.lua")
    end, REVIEW_WAIT_MS, "src/user.lua in the pane")
    eq(object_name(head, "src/user.lua"), vim.api.nvim_buf_get_name(buf), "lookout's own object buffer")
    eq(rw.lines("head", "src/user.lua"), rw.buf_lines(buf))
    eq({ true, false }, { vim.b[buf].lookout_safe, vim.bo[buf].modifiable }, "b:lookout_safe, read-only")

    lose_review_head(w, true)
    open_file("src/util.lua")
    eq(1, #refetched("the read of src/util.lua"), "one refetch")
    eq(false, vim.tbl_contains(buffer_names(), object_name(head, "src/util.lua")), "no object buffer of src/util.lua at the head")
    truthy(pane_showing("src/user.lua"), "the pane keeps the file it showed")
  end)
end)

describe("row: shell/fugitive.lua (with fugitive loaded, its object buffer shows only what Review read)", function()
  local FUGITIVE = { "vim-fugitive" }

  ---The parts of a fugitive object buffer's name, or nil: `fugitive://<common dir>//<commit>/<path>`.
  ---@param buf integer
  ---@return { dir: string, commit: string, path: string }?
  local function fugitive_object(buf)
    local dir, commit, path = vim.api.nvim_buf_get_name(buf):match("^fugitive://(.-)//(%x+)/(.+)$")
    return dir and { dir = vim.uv.fs_realpath(dir) or dir, commit = commit, path = path } or nil
  end

  ---The buffers, alive or unloaded, that are fugitive's object of `path` at `sha`.
  ---@return integer[]
  local function fugitive_buffers(sha, path)
    return vim.tbl_filter(function(b)
      local o = fugitive_object(b)
      return o ~= nil and o.commit == sha and o.path == path
    end, vim.api.nvim_list_bufs())
  end

  ---The git calls the shim logged that read the blob `<sha>:<path>`, with subcommand `sub` when given:
  ---Review reads a blob with `show`, fugitive with `cat-file`.
  ---@param sub string?
  ---@return lookout.test.GitCall[]
  local function blob_reads(sha, path, sub)
    local blob = sha .. ":" .. path
    return vim.tbl_filter(function(c)
      return c.sub ~= "fetch" and table.concat(c.argv, " "):find(blob, 1, true) ~= nil
    end, world.git_calls(sub))
  end

  case("FR-154: origin serves the lost head: one git fetch, joined by every read of the file, and fugitive reads the head's blob only after it", function()
    local w = open_review("OPEN", FUGITIVE)
    local head = w:pr().head
    lose_review_head(w, false)
    open_file("src/user.lua")
    local buf = await(function()
      return pane_showing("src/user.lua")
    end, REVIEW_WAIT_MS, "src/user.lua in the pane")
    eq({ dir = w.git_dir, commit = head, path = "src/user.lua" }, fugitive_object(buf), "fugitive's object of the head")
    eq(rw.lines("head", "src/user.lua"), rw.buf_lines(buf))
    eq({ true, false }, { vim.b[buf].lookout_safe, vim.bo[buf].modifiable }, "b:lookout_safe, read-only")
    settle(SETTLE_MS)
    local fetches = world.git_calls("fetch")
    eq(1, #fetches, "one git fetch: Review's reads join it and fugitive fetches nothing")
    local fetched = fetches[1].end_ms
    local early = function(c)
      return c.start_ms < fetched
    end
    local fugitive_reads = blob_reads(head, "src/user.lua", "cat-file")
    truthy(#fugitive_reads > 0, "fugitive read the head's blob")
    eq({}, vim.tbl_filter(early, fugitive_reads), "fugitive read the head's blob before the refetch completed")
    eq({}, vim.tbl_filter(function(c)
      return c.exit == 0 and early(c)
    end, blob_reads(head, "src/user.lua")), "a read of the head's blob answered before the refetch completed")
    eq({}, messages())
  end)

  case("FR-154: origin lacks the lost head: one refetch, then object_missing, one notice, no fugitive buffer opens; the next file one refetch, no notice", function()
    local w = open_review("OPEN", FUGITIVE)
    local head = w:pr().head
    lose_review_head(w, true)
    open_file("src/user.lua")
    eq(1, #refetched("the read of src/user.lua"), "one refetch")
    eq({ require("lookout.core.result").describe(head_missing(w)) }, messages())
    eq({}, fugitive_buffers(head, "src/user.lua"), "no fugitive buffer of src/user.lua at the head")
    eq({}, blob_reads(head, "src/user.lua", "cat-file"), "fugitive never read an object Review could not")
    truthy(pane_showing("src/auth.lua"), "the pane keeps the file it showed")

    open_file("src/util.lua")
    eq(1, #refetched("the read of src/util.lua"), "one refetch")
    eq(1, #messages(), "no second notice of object_missing: " .. vim.inspect(messages()))
    eq({}, fugitive_buffers(head, "src/util.lua"), "no fugitive buffer of src/util.lua at the head")
    truthy(pane_showing("src/auth.lua"), "the pane keeps the file it showed")
  end)
end)

-- The comments, targets and history rows through setup --------------------------------------------------------------

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---The composer float c opened: the current window, a lookout float holding an editable buffer.
---@return boolean
local function composer_open()
  return rw.in_float() and require("acceptance.support.comments_world").editing() ~= nil
end

---The submit view s opened: a lookout float of the current tab with an `Event: ` line.
---@return boolean
local function submit_view_open()
  return vim.iter(rw.floats()):any(function(f)
    return f.safe and rw.find(f.lines, "^Event: ") ~= nil
  end)
end

---c on `line` of the pane's file, with a fresh git shim log.
---@param line integer
local function comment_at(line)
  world.git_log()
  rw.focus(assert(rw.pane(), "no file pane"), line)
  press("c")
end

---s on the panel's first line, with a fresh git shim log.
local function submit_key()
  world.git_log()
  rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
  press("s")
end

---`:Review <args>` with a fresh git shim log.
local function review_logged(...)
  world.git_log()
  review(...)
end

---The current tab's panel holds a line containing `needle` (plain).
---@param needle string
---@return boolean
local function panel_holds(needle)
  return rw.panel() ~= nil and vim.iter(rw.panel_lines()):any(function(l)
    return l:find(needle, 1, true) ~= nil
  end)
end

describe("row: orchestrator/comments.lua draft code (c reads the lines it anchors to at #142's pushed head)", function()
  case("origin serves the lost head: one git fetch, the composer opens", function()
    local w = open_review("OPEN")
    lose_review_head(w, false)
    comment_at(40)
    await(composer_open, REVIEW_WAIT_MS, "the composer")
    eq(1, #world.git_calls("fetch"), "git fetches")
    eq({}, messages())
  end)

  case("origin lacks the lost head: one refetch, then object_missing, one notice the first time and none for the next", function()
    local w = open_review("OPEN")
    lose_review_head(w, true)
    comment_at(40)
    eq(1, #refetched("c on src/auth.lua:40"), "one refetch")
    eq({ require("lookout.core.result").describe(head_missing(w)) }, messages())
    eq(false, composer_open(), "no composer")

    comment_at(45)
    eq(1, #refetched("c on src/auth.lua:45"), "one refetch")
    eq(1, #messages(), "no second notice of object_missing: " .. vim.inspect(messages()))
    eq(false, composer_open(), "no composer")
  end)
end)

describe("row: orchestrator/comments.lua placeable diff (s reads #142's -U3 diff from its merge base)", function()
  case("origin serves the lost head: one git fetch, the submit view opens", function()
    local w = open_review("OPEN")
    lose_review_head(w, false)
    submit_key()
    await(submit_view_open, REVIEW_WAIT_MS, "the submit view")
    eq(1, #world.git_calls("fetch"), "git fetches")
    eq({}, messages())
  end)

  case("origin lacks the lost head: one refetch, then object_missing, one notice the first time and none for the next", function()
    local w = open_review("OPEN")
    lose_review_head(w, true)
    submit_key()
    eq(1, #refetched("s"), "one refetch")
    eq({ require("lookout.core.result").describe(head_missing(w)) }, messages())
    eq(false, submit_view_open(), "no submit view")

    submit_key()
    eq(1, #refetched("s again"), "one refetch")
    eq(1, #messages(), "no second notice of object_missing: " .. vim.inspect(messages()))
    eq(false, submit_view_open(), "no submit view")
  end)
end)

describe("row: orchestrator/comments.lua placement (the drift of a draft written at a head since force-pushed away)", function()
  local cw = require("acceptance.support.comments_world")

  ---The panel's section `name`: its header and its indented lines.
  local function section(name)
    local lines = rw.panel_lines()
    local first = rw.section(lines, name)
    if first == nil then
      return {}
    end
    local block = { lines[first] }
    for i = first + 1, #lines do
      if not vim.startswith(lines[i], "  ") then
        break
      end
      block[#block + 1] = lines[i]
    end
    return block
  end

  ---The notices of object_missing for `sha` shown so far.
  local function missing_notices(sha)
    local line = require("lookout.core.result").describe({ kind = "object_missing", sha = sha, pr = rw.PR })
    return vim.tbl_filter(function(m)
      return m == line
    end, messages())
  end

  ---The fetches the shim logged naming `sha`.
  local function fetches_of(sha)
    return vim.tbl_filter(function(c)
      return table.concat(c.argv, " "):find(sha, 1, true) ~= nil
    end, world.git_calls("fetch"))
  end

  ---#142 open with a draft "follow me" written at its head on src/auth.lua:40; then #142 force-pushed to
  ---one commit on its base whose src/auth.lua has a line more on top (the draft's code moves to 41), the
  ---old head kept in the origin under refs/keep/old (`keep`) or pruned there, and lost locally. Answers
  ---the world and the old head.
  ---@param keep boolean
  ---@return review_world.World, string
  local function rewritten(keep)
    local w = open_review("OPEN")
    rw.focus(assert(rw.pane(), "no file pane"), 40)
    press("c")
    await(composer_open, REVIEW_WAIT_MS, "the composer")
    press("<Esc>ggcGfollow me<Esc>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    if rw.in_float() then
      vim.api.nvim_cmd({ cmd = "close" }, {})
    end
    await(function()
      return #cw.drafts(w) == 1
    end, REVIEW_WAIT_MS, "the draft stored")
    settle(SETTLE_MS)

    local pr, old = w:pr(), w:pr().head
    if keep then
      w.repo:origin_git({ "update-ref", "refs/keep/old", old })
    end
    local lines = rw.lines("head", "src/auth.lua")
    table.insert(lines, 1, "-- rewritten")
    pr.head, pr.commits = pr.base, {}
    w:push({ ["src/auth.lua"] = lines }, "Rewrite auth") -- one commit on the base: a force push
    w.repo:origin_git({ "gc", "--prune=now", "--quiet" })
    w:serve()
    lose_locally(w.repo, { "refs/lookout/pr/" .. rw.PR, "refs/lookout/reviewed/" .. rw.PR }, old)
    return w, old
  end

  ---The reads of src/auth.lua at `sha` the shim logged: each is one drift read's first try.
  local function reads_of(sha)
    return vim.tbl_filter(function(c)
      return table.concat(c.argv, " "):find(sha .. ":src/auth.lua", 1, true) ~= nil
    end, world.git_calls("show"))
  end

  ---Two orchestrators read this drift, Review (the panel's placement) and Comments (the signs'), each
  ---exactly once per R, and each read that misses refetches once: `fetches` fetches name the old head, 2
  ---when the reads ran one after the other, 1 when both were out together and joined one fetch.
  ---@param old string
  ---@param fetches integer
  local function once_per_reader(old, fetches)
    eq(2, #reads_of(old), "one read of the old head per reading orchestrator")
    eq(fetches, #fetches_of(old), "fetches of the old head")
  end

  ---R in the panel, with a fresh git shim log: the tab loads the pushed head and places the draft again.
  local function reload()
    world.git_log()
    rw.focus_panel("^#142")
    press("R")
  end

  case("origin serves the old head: one git fetch of it, the draft follows its code", function()
    local _, old = rewritten(true)
    reload()
    await(function()
      return vim.deep_equal({ "Pending  1 draft", "  src/auth.lua:41 ↷  follow me" }, section("Pending"))
    end, REVIEW_WAIT_MS, "the draft on its moved line: " .. vim.inspect(section("Pending")))
    settle(SETTLE_MS)
    eq(1, #fetches_of(old), "git fetches of the old head")
    eq({}, messages())
  end)

  case("origin lacks the old head: one refetch per reading orchestrator, then object_missing, one notice the first time and none for the next", function()
    local _, old = rewritten(false)
    reload()
    await(function()
      return #missing_notices(old) > 0
    end, REVIEW_WAIT_MS, "the notice of object_missing")
    settle(SETTLE_MS)
    -- R loads the pushed head as a new span: Review's placement reads the drift and waits on its refetch
    -- before R reloads the state, on which Comments' signs read it. One after the other: two fetches.
    once_per_reader(old, 2)
    eq(1, #missing_notices(old), "one notice: " .. vim.inspect(messages()))
    eq("  src/auth.lua:40  follow me", section("Outdated")[2], "the draft is outdated: " .. vim.inspect(section("Outdated")))

    -- R on the same head forgets the unreadable drift, and both read it again on the state's reload. A
    -- fetch held for half a bounded wait is still in flight when the second read misses: both join it.
    world.slow_git({ fetch = math.floor(world.WAIT_MS / 2) })
    reload()
    await(function()
      return #fetches_of(old) > 0
    end, REVIEW_WAIT_MS, "the refetch of the old head")
    settle(SETTLE_MS)
    once_per_reader(old, 1)
    eq(1, #missing_notices(old), "no second notice of object_missing: " .. vim.inspect(messages()))
  end)
end)

describe("row: orchestrator/targets.lua commit read (:Review <sha> of a commit the repository lost)", function()
  case("origin serves it: one git fetch, the commit review opens", function()
    local w = open_review("OPEN")
    lose_review_head(w, false)
    local tabs = #vim.api.nvim_list_tabpages()
    review_logged(w:pr().head)
    await(function()
      return #vim.api.nvim_list_tabpages() > tabs and panel_holds("Add token module")
    end, REVIEW_WAIT_MS, "the commit review of #142's head")
    eq(1, #world.git_calls("fetch"), "git fetches")
    eq({}, messages())
  end)

  case("origin lacks it: one refetch, then object_missing, one notice the first time and none for the next", function()
    local w = open_review("OPEN")
    lose_review_head(w, true)
    local tabs = #vim.api.nvim_list_tabpages()
    review_logged(w:pr().head)
    eq(1, #refetched(":Review <head>"), "one refetch")
    eq({ require("lookout.core.result").describe({ kind = "object_missing", sha = w:pr().head }) }, messages())
    eq(tabs, #vim.api.nvim_list_tabpages(), "no review opened")

    review_logged(w:pr().commits[1]) -- the PR's first commit, gone with its head
    eq(1, #refetched(":Review <first commit>"), "one refetch")
    eq(1, #messages(), "no second notice of object_missing: " .. vim.inspect(messages()))
    eq(tabs, #vim.api.nvim_list_tabpages(), "no review opened")
  end)
end)

describe("row: orchestrator/history.lua catch-up range log (:Review since <sha> of a start the repository lost)", function()
  ---The catch-up panel's range line: `main · <from short>..<to short>`.
  local function range(w, from)
    return ("main · %s..%s"):format(rw.short(from), rw.short(w.repo:rev("main")))
  end

  case("origin serves it: one git fetch, the catch-up opens over from..main", function()
    local w = open_review("OPEN")
    lose_review_head(w, false)
    review_logged("since", w:pr().head)
    await(function()
      return panel_holds(range(w, w:pr().head))
    end, REVIEW_WAIT_MS, "the catch-up's panel")
    eq(1, #world.git_calls("fetch"), "git fetches")
    eq({}, messages())
  end)

  case("origin lacks it: one refetch, then object_missing, one notice the first time and none for the next", function()
    local w = open_review("OPEN")
    lose_review_head(w, true)
    local tabs = #vim.api.nvim_list_tabpages()
    review_logged("since", w:pr().head)
    eq(1, #refetched(":Review since <head>"), "one refetch")
    eq({ require("lookout.core.result").describe({ kind = "object_missing", sha = w:pr().head }) }, messages())
    eq(tabs, #vim.api.nvim_list_tabpages(), "no catch-up opened")

    review_logged("since", w:pr().commits[1])
    eq(1, #refetched(":Review since <first commit>"), "one refetch")
    eq(1, #messages(), "no second notice of object_missing: " .. vim.inspect(messages()))
    eq(tabs, #vim.api.nvim_list_tabpages(), "no catch-up opened")
  end)
end)

describe("row: blame-to-PR through setup, in fugitive's blame buffer and without fugitive (a commit present locally)", function()
  ---GitHub's commit -> PRs answer for every commit: PR #120 "Add auth module" by carol, merged into main.
  local COMMIT_PRS = {
    {
      stdout = {
        data = {
          repository = {
            object = {
              associatedPullRequests = {
                nodes = {
                  {
                    number = 120,
                    title = "Add auth module",
                    url = rw.URL .. "/pull/120",
                    state = "MERGED",
                    merged = true,
                    mergedAt = "2025-12-11T23:00:00Z",
                    isDraft = false,
                    author = { login = "carol" },
                    baseRefName = "main",
                    headRefName = "pr-120",
                  },
                },
              },
            },
          },
        },
      },
      repeats = true,
    },
  }

  ---The current tab's window whose buffer is fugitive's blame (filetype fugitiveblame), or nil.
  ---@return integer?
  local function blame_window()
    return vim.iter(vim.api.nvim_tabpage_list_wins(0)):find(function(win)
      return vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "fugitiveblame"
    end)
  end

  for _, row in ipairs({
    { id = "AS-075", where = "fugitive's blame buffer (fugitive just read the commit)", fugitive = true },
    { id = "AS-076", where = "the file itself, without fugitive (HEAD, a local ref)", fugitive = false },
  }) do
    case(row.id .. ": <leader>rb on a line of " .. row.where .. ": no git fetch, the line's PR shows", function()
      local w = rw.new()
      w:serve({ responses = { [rw.OPS.commit_prs] = COMMIT_PRS } })
      w:enter()
      if row.fugitive then
        world.use_deps({ "vim-fugitive" })
      end
      require("lookout").setup(w:setup_opts())
      vim.api.nvim_cmd({ cmd = "edit", args = { w:path("src/auth.lua") } }, {})
      local win = vim.api.nvim_get_current_win()
      if row.fugitive then
        vim.api.nvim_cmd({ cmd = "Git", args = { "blame" } }, {})
        win = await(blame_window, REVIEW_WAIT_MS, "fugitive's blame window")
      end
      rw.focus(win, 40)
      await(function()
        local m = vim.fn.maparg("<leader>rb", "n", false, true)
        return type(m.desc) == "string" and vim.startswith(m.desc:lower(), "lookout")
      end, REVIEW_WAIT_MS, "lookout's <leader>rb in this buffer")
      -- The Session's first index syncs #142's head (the ObjectStore's background fetch into
      -- refs/lookout/pr/142, not the blame's): settled before the log starts, so it holds only the blame's
      -- own reads.
      await(function()
        local session = require("lookout").health_deps().session_for(w.root)
        return session ~= nil and require("lookout.core.index_machine").good_index(session:index_state()) ~= nil
      end, REVIEW_WAIT_MS, "the Session's first index to settle")
      settle(SETTLE_MS)
      world.git_log()
      press("<leader>rb")
      local float = await(function()
        return rw.float_with("#120")
      end, REVIEW_WAIT_MS, "PR #120 in the peek float")
      truthy(table.concat(float.lines, "\n"):find("Add auth module", 1, true), "the PR's title:\n" .. table.concat(float.lines, "\n"))
      settle(SETTLE_MS)
      eq({}, world.git_calls("fetch"), "no git fetch of a commit the repository holds")
      eq({}, messages())
    end)
  end
end)

-- The direct rows: readers whose object only a git port naming a pruned commit can reach -----------------------------
--
-- History's blame reads HEAD and Targets' branch read the local default branch's tip: local refs, which
-- no prune removes. Interdiff's reviewed head and BranchReview's merge base are lost only between the
-- read that brought them and this one. Each row builds its orchestrator over the hunks world's Session as
-- its wiring builds it, the object it reads being PR n's head, lost locally; History's and Targets' git
-- port is the Session's (ports.local_git) with the ref read answering that head.

---The parsed config of the hunks world's repository, as setup parses it.
local function config_of(w)
  return require("lookout.core.config").parse({ repos = { [vim.uv.fs_realpath(w.r.dir)] = SLUG } }).value
end

---The Session's LocalGitPort with `over` replacing some of its methods.
local function git_over(w, over)
  return vim.tbl_extend("force", require("lookout.shell.ports").local_git(w.ports.git), over)
end

---A ref read answering `sha` on a later turn of the event loop.
local function names(sha)
  return function(_, cb)
    vim.schedule(function()
      cb(ok(sha))
    end)
  end
end

---Answers `v` on a later turn of the event loop.
local function later(v)
  return function(...)
    local cb = select(select("#", ...), ...)
    vim.schedule(function()
      cb(ok(v))
    end)
  end
end

---FILE's lines at PR n's head.
local PR_LINES = { { "one", "TWO", "three" }, { "one", "two", "THREE" } }

---@class object_refetch.DirectRow
---@field row string
---@field read fun(w: table, n: integer, cb: lookout.Callback<any>)   reads PR n's head, lost locally
---@field missing fun(w: table, n: integer): lookout.err.ObjectMissing
---@field answers fun(w: table, n: integer, value: any)                asserts the read's answer

---@type object_refetch.DirectRow[]
local DIRECT = {
  {
    row = "orchestrator/history.lua blame at HEAD (HEAD names PR n's head)",
    read = function(w, n, cb)
      local history = require("lookout.orchestrator.history").new(w.session:objects(), {
        git = git_over(w, { resolve_rev = names(w.heads[n]) }),
        gh = { commit_prs = later({}) },
        store = { commit_prs_get = later(nil), commit_prs_put = later(nil) },
        start_picker = { choose = function() end },
        notify = function() end,
        now = os.time,
        default_branch = function()
          return "main"
        end,
        config = config_of(w),
      })
      history:blame({ bufnr = 1000 + n, path = FILE, lines = PR_LINES[n] }, n + 1, cb)
    end,
    missing = function(w, n)
      return { kind = "object_missing", sha = w.heads[n] }
    end,
    answers = function(w, n, v)
      eq({ "commit", w.heads[n] }, { v.kind, v.commit }, "the line's last commit")
    end,
  },
  {
    row = "orchestrator/targets.lua branch read (the default branch's tip names PR n's head)",
    read = function(w, n, cb)
      local git = git_over(w, {
        facts = function(answer)
          w.ports.git.facts(function(r)
            if r.ok then
              r.value.head = { kind = "branch", name = "topic", oid = w.base }
            end
            answer(r)
          end)
        end,
        resolve_rev = names(w.heads[n]),
      })
      require("lookout.orchestrator.targets").new(w.session:objects(), {
        gh = {},
        git = git,
        session = {
          default_branch = function()
            return "main"
          end,
          open_prs = function()
            return {}
          end,
        },
        catch_up = function()
          error("a branch review asks no catch-up")
        end,
        config = config_of(w),
      }):resolve({ kind = "default" }, cb)
    end,
    missing = function(w, n)
      return { kind = "object_missing", sha = w.heads[n] }
    end,
    answers = function(w, _, v)
      eq({ "branch", w.base }, { v.kind, v.merge_base }, "a branch review from the merge base")
    end,
  },
  {
    row = "orchestrator/interdiff.lua compute (the reviewed head PR n's head)",
    read = function(w, n, cb)
      require("lookout.orchestrator.interdiff").new(w.session:objects()):compute(n, { reviewed = w.heads[n], commits = 1, rebased = true }, w.base, { FILE }, cb)
    end,
    missing = function(w, n)
      return { kind = "object_missing", sha = w.heads[n], pr = n }
    end,
    answers = function(_, _, v)
      eq({ true, { FILE } }, {
        v.rebased,
        vim.tbl_map(function(d)
          return d.path
        end, v.diffs),
      })
    end,
  },
  {
    row = "orchestrator/branch_review.lua on_change (the merge base PR n's head)",
    read = function(w, n, cb)
      local target = { kind = "branch", head = { kind = "branch", name = "topic", oid = w.base }, base_branch = "main", merge_base = w.heads[n], root = w.r.dir }
      local doc = require("lookout.core.review_doc").empty({ kind = "branch", branch = "topic" })
      require("lookout.orchestrator.branch_review").new(w.session:objects()):on_change(target, { bufnr = 2000 + n, path = FILE, lines = { "one", "two", "three" } }, doc, cb)
    end,
    missing = function(w, n)
      return { kind = "object_missing", sha = w.heads[n] }
    end,
    answers = function(_, _, v)
      eq({ FILE, "M", 1 }, { v.diff.path, v.diff.status, #v.diff.hunks }, "the buffer's diff from the merge base")
    end,
  },
}

---PR n's read by `row`, answered, with the git fetches the shim logged while it ran.
local function direct_read(row, w, n)
  world.git_log()
  local got = answer_of(function(cb)
    row.read(w, n, cb)
  end, row.row)
  return got, world.git_calls("fetch")
end

for _, row in ipairs(DIRECT) do
  describe("row: " .. row.row, function()
    it("origin serves the lost commit: one git fetch, the read answers", function()
      local w = hunks_world()
      lose_locally(w.r, { "refs/lookout/pr/1" }, w.heads[1])
      local got, fetches = direct_read(row, w, 1)
      truthy(got.ok, row.row .. ": " .. vim.inspect(got.error))
      row.answers(w, 1, got.value)
      eq(1, #fetches, "git fetches")
      eq({}, world.notifications())
    end)

    it("origin lacks the lost commit: one refetch, then object_missing, one notice the first time and none for the next", function()
      local w = hunks_world()
      for n = 1, 2 do
        lose_locally(w.r, { "refs/lookout/pr/" .. n }, w.heads[n])
        lose_in_origin(w.r, n)
      end
      local got, fetches = direct_read(row, w, 1)
      eq(err(row.missing(w, 1)), got)
      eq(1, #fetches, "one refetch")
      eq({ require("lookout.core.result").describe(row.missing(w, 1)) }, vim.tbl_map(function(m)
        return m.msg
      end, world.notifications()))

      got, fetches = direct_read(row, w, 2)
      eq(err(row.missing(w, 2)), got)
      eq(1, #fetches, "one refetch")
      eq(1, #world.notifications(), "no second notice of object_missing")
    end)
  end)
end

-- The static catch-alls ------------------------------------------------------------------------------------------

---Lua files lookout ships, repo-relative.
---@return string[]
local function shipped_lua()
  local files = {}
  for _, dir in ipairs({ "lua", "plugin", "ftplugin", "after" }) do
    for _, f in ipairs(vim.fn.globpath(ROOT .. "/" .. dir, "**/*.lua", false, true)) do
      files[#files + 1] = vim.fs.normalize(f):sub(#ROOT + 2)
    end
  end
  table.sort(files)
  return files
end

local function read(rel)
  local fd = assert(io.open(ROOT .. "/" .. rel, "rb"), "cannot read " .. rel)
  local src = fd:read("*a")
  fd:close()
  return src
end

---The source with its comments blanked to spaces (same length and line breaks); strings are kept.
---@param src string
---@return string
local function strip_comments(src)
  local out, i, n = {}, 1, #src
  while i <= n do
    local j = src:find("[-\"'%[]", i)
    if not j then
      out[#out + 1] = src:sub(i)
      break
    end
    out[#out + 1] = src:sub(i, j - 1)
    local c = src:sub(j, j)
    local long = src:match("^%[(=*)%[", c == "[" and j or j + 2)
    if c == "-" and src:sub(j + 1, j + 1) == "-" then
      local stop
      if long then
        local _, e = src:find("]" .. long .. "]", j + 4 + #long, true)
        stop = e or n
      else
        stop = (src:find("\n", j, true) or n + 1) - 1
      end
      out[#out + 1] = (src:sub(j, stop):gsub("[^\n]", " "))
      i = stop + 1
    elseif c == "[" and long then
      local _, e = src:find("]" .. long .. "]", j + 2 + #long, true)
      e = e or n
      out[#out + 1] = src:sub(j, e)
      i = e + 1
    elseif c == '"' or c == "'" then
      local k = j + 1
      while k <= n do
        local d = src:sub(k, k)
        if d == "\\" then
          k = k + 2
        elseif d == c or d == "\n" then
          break
        else
          k = k + 1
        end
      end
      out[#out + 1] = src:sub(j, k)
      i = k + 1
    else
      out[#out + 1] = c
      i = j + 1
    end
  end
  return table.concat(out)
end

local function line_of(src, pos)
  local _, breaks = src:sub(1, pos - 1):gsub("\n", "")
  return breaks + 1
end

---Each match of any of `patterns` in `code`, as "line N: text".
local function hits_in(code, patterns)
  local hits = {}
  for _, pattern in ipairs(patterns) do
    local from = 1
    while true do
      local s, e = code:find(pattern, from)
      if not s then
        break
      end
      hits[#hits + 1] = ("line %d: %s"):format(line_of(code, s), code:sub(s, e))
      from = e + 1
    end
  end
  return hits
end

---Every file of `files` but the allowed ones whose code `scan` finds something in, as "file line N: text".
local function offenders(files, allowed, scan)
  local found = {}
  for _, rel in ipairs(files) do
    if not allowed[rel] then
      for _, hit in ipairs(scan(read(rel))) do
        found[#found + 1] = rel .. " " .. hit
      end
    end
  end
  return found
end

-- (1) fetch and object reads on a git value

---The code with every short string literal's contents blanked to spaces, so text inside a string never
---reads as a call.
---@param code string  source with comments already blanked
---@return string
local function blank_strings(code)
  local out, i, n = {}, 1, #code
  while i <= n do
    local j = code:find("[\"']", i)
    if not j then
      out[#out + 1] = code:sub(i)
      break
    end
    local q, k = code:sub(j, j), j + 1
    while k <= n do
      local d = code:sub(k, k)
      if d == "\\" then
        k = k + 2
      elseif d == q or d == "\n" then
        break
      else
        k = k + 1
      end
    end
    out[#out + 1] = code:sub(i, j) .. code:sub(j + 1, k - 1):gsub(".", " ") .. code:sub(k, k)
    i = k + 1
  end
  return table.concat(out)
end

---Each call of fetch or an object-reading method on a value named `git` or `<name>_git` (a local, a
---field such as `ports.git` or `self.git`), in `.m(`, `:m(` or `["m"](` form.
---@param src string
---@return string[]
local function git_object_calls(src)
  -- A dotted call is matched with string contents blanked, so a call quoted in a string is no hit; a
  -- bracketed one names its method in a string, so it is matched with strings kept.
  local code, dot_patterns, bracket_patterns = strip_comments(src), {}, {}
  for _, m in ipairs(vim.list_extend({ "fetch" }, vim.list_slice(OBJECT_READS))) do
    for _, receiver in ipairs({ "%f[%w_]git", "%f[%w_][%w_]*_git" }) do
      dot_patterns[#dot_patterns + 1] = receiver .. "%s*[.:]%s*" .. m .. "%s*%("
      bracket_patterns[#bracket_patterns + 1] = receiver .. "%s*%[%s*[\"']" .. m .. "[\"']%s*%]%s*%("
    end
  end
  local dotted = hits_in(blank_strings(code), dot_patterns)
  local bracketed = hits_in(code, bracket_patterns)
  return vim.list_extend(dotted, bracketed)
end

-- (2) git fields in the types

---Every `git` field the annotations in `src` declare, with the class it belongs to: `---@field git T`
---under the nearest `---@class`, and `git: T` in a `---@class`/`---@alias` table literal line.
---@param src string
---@return { line: integer, class: string?, type: string }[]
local function git_fields(src)
  local found, class, n = {}, nil, 0
  for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    local declared = line:match("^%s*%-%-%-%s*@class%s+([%w_.]+)")
    if declared then
      class = declared
    elseif not line:match("^%s*%-%-%-") then
      class = nil
    end
    local t = line:match("^%s*%-%-%-%s*@field%s+git%??%s+([^%s]+)")
    if t then
      found[#found + 1] = { line = n, class = class, type = t }
    elseif line:match("^%s*%-%-%-%s*@") or line:match("^%s*%-%-%-%s*|") then
      for typ in line:gmatch("[{,]%s*git%??%s*:%s*([%w_.]+)") do
        found[#found + 1] = { line = n, class = declared, type = typ }
      end
    end
  end
  return found
end

---The fields the `---@class <name>` block of `src` declares.
---@param src string
---@param name string
---@return string[]
local function class_fields(src, name)
  local fields, inside = {}, false
  for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    local declared = line:match("^%s*%-%-%-%s*@class%s+([%w_.]+)")
    if declared then
      inside = declared == name
    elseif not line:match("^%s*%-%-%-") then
      inside = false
    elseif inside then
      local field = line:match("^%s*%-%-%-%s*@field%s+([%w_]+)")
      fields[#fields + 1] = field
    end
  end
  return fields
end

-- (3) the object buffers' git access

---Each require of lookout.shell.git or lookout.shell.process, and each `process.run` call, in `src`.
---@param src string
---@return string[]
local function process_access(src)
  local patterns = { "%f[%w_]process%s*%.%s*run%s*%(" }
  for _, name in ipairs({ "lookout.shell.git", "lookout.shell.process" }) do
    local quoted = vim.pesc(name)
    patterns[#patterns + 1] = "%f[%w_]require%s*%(?%s*[\"']" .. quoted .. "[\"']"
    patterns[#patterns + 1] = "%f[%w_]require%s*%(?%s*%[%[" .. quoted .. "%]%]"
  end
  return hits_in(strip_comments(src), patterns)
end

-- (4) the need kinds' literals

---Each string literal "oids" or "pr_oids" (either quote) in `src`'s code.
---@param src string
---@return string[]
local function need_kind_literals(src)
  return hits_in(strip_comments(src), { "[\"']oids[\"']", "[\"']pr_oids[\"']" })
end

describe("catch-all: static", function()
  it("(1) recognises each fetch and object read on a git value, and nothing else", function()
    for _, hit in ipairs({
      "git.fetch(remote, specs, cb)",
      "self.git:show(rev, path, cb)",
      "ports.git.diff(base, nil, paths, 0, cb)",
      "local_git.merge_base(a, b, cb)",
      'git["blame_line"](nil, p, 1, nil, cb)',
      "git . log (range, {}, cb)",
    }) do
      eq(1, #git_object_calls(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({
      "-- git.show(rev, path, cb)",
      "reads.show(rev, path, cb)",
      "git.read_ref(ref, cb)",
      "git.update_ref(ref, new, old, cb)",
      "git.showing(x)",
      "digit.show(x)",
      "objects:reads(need).show(rev, path, cb)",
      'local s = "git.show(x)"',
    }) do
      eq({}, git_object_calls(miss), "false alarm: " .. miss)
    end
  end)

  it("(1) outside object_store.lua, shell/git.lua and shell/ports.lua no file fetches or reads objects on a git value", function()
    local files = shipped_lua()
    truthy(vim.tbl_contains(files, OWNER), "the scan did not find " .. OWNER)
    truthy(#git_object_calls(read(OWNER)) > 0, OWNER .. " no longer reads objects through its GitPort")
    local allowed = { [OWNER] = true, ["lua/lookout/shell/git.lua"] = true, ["lua/lookout/shell/ports.lua"] = true }
    eq({}, offenders(files, allowed, git_object_calls))
  end)

  it("(2) recognises each git field declaration with its class, and nothing else", function()
    eq(
      { { line = 3, class = "lookout.P", type = "lookout.GitPort" } },
      git_fields("---@class lookout.P\n---What it is built over.\n---@field git lookout.GitPort\n")
    )
    eq(
      { { line = 4, class = nil, type = "lookout.LocalGitPort" } },
      git_fields("---@class lookout.P\n---@field gh G\n\n---@field git lookout.LocalGitPort")
    )
    eq({ { line = 1, class = "lookout.Q", type = "GitPort" } }, git_fields("---@class lookout.Q { gh: G, git: GitPort }"))
    eq({}, git_fields("---@field git_ms integer\n---@field digit lookout.GitPort\nlocal git = x"))
    eq({ "facts", "fetch" }, class_fields("---@class lookout.G\n---@field facts fun()\n---@field fetch fun()\nlocal x\n---@field show fun()", "lookout.G"))
  end)

  it("(2) in lua/lookout/types/, GitPort is a git field only of SessionPorts and the ObjectStore's ports; LocalGitPort reads no objects", function()
    local allowed = { ["lookout.SessionPorts"] = true, ["lookout.ObjectStorePorts"] = true }
    local declared, wrong, local_port = 0, {}, nil
    for _, rel in ipairs(shipped_lua()) do
      if vim.startswith(rel, "lua/lookout/types/") then
        local src = read(rel)
        for _, f in ipairs(git_fields(src)) do
          declared = declared + 1
          local fine = (f.type == "lookout.GitPort" and allowed[f.class]) or f.type == "lookout.LocalGitPort"
          if not fine then
            wrong[#wrong + 1] = ("%s line %d: git of %s is %s"):format(rel, f.line, tostring(f.class), f.type)
          end
        end
        local fields = class_fields(src, "lookout.LocalGitPort")
        if #fields > 0 then
          local_port = fields
        end
      end
    end
    truthy(declared > 0, "the scan found no git field in lua/lookout/types/")
    eq({}, wrong)
    truthy(local_port, "the scan found no lookout.LocalGitPort class")
    local forbidden = {}
    for _, field in ipairs(local_port) do
      if field == "fetch" or vim.tbl_contains(OBJECT_READS, field) then
        forbidden[#forbidden + 1] = field
      end
    end
    eq({}, forbidden)
  end)

  it("(3) recognises each process or git adapter access, and nothing else", function()
    for _, hit in ipairs({
      'local git = require("lookout.shell.git")',
      "local p = require 'lookout.shell.process'",
      "process.run(spec, cb)",
      "require([[lookout.shell.git]])",
    }) do
      eq(1, #process_access(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({
      '-- require("lookout.shell.git")',
      'require("lookout.shell.git_view")',
      'require("lookout.shell.safe_buf")',
      "subprocess.runner(x)",
    }) do
      eq({}, process_access(miss), "false alarm: " .. miss)
    end
  end)

  it("(3) shell/object_buf.lua and shell/fugitive.lua neither require the git adapter nor run a process", function()
    local files = shipped_lua()
    local scanned = { "lua/lookout/shell/object_buf.lua", "lua/lookout/shell/fugitive.lua" }
    for _, rel in ipairs(scanned) do
      -- a renamed or deleted one would otherwise leave its successor unscanned
      truthy(vim.tbl_contains(files, rel), rel .. " is gone: scan the module that took its place")
    end
    eq({}, offenders(scanned, {}, process_access))
  end)

  it("(4) recognises each need-kind literal, and nothing else", function()
    for _, hit in ipairs({ 'kind = "oids"', "k == 'pr_oids'", 'need.kind == "pr_oids"' }) do
      eq(1, #need_kind_literals(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({ '-- kind = "oids"', "need.oids", '"oids_x"', "x.pr_oids(n, s)" }) do
      eq({}, need_kind_literals(miss), "false alarm: " .. miss)
    end
  end)

  it('(4) "pr_oids" and "oids" appear only in core/object_need.lua and orchestrator/object_store.lua', function()
    local files = shipped_lua()
    local allowed = { [OWNER] = true, ["lua/lookout/core/object_need.lua"] = true }
    truthy(#need_kind_literals(read("lua/lookout/core/object_need.lua")) > 0, "core/object_need.lua no longer builds the need kinds")
    eq({}, offenders(files, allowed, need_kind_literals))
  end)
end)
