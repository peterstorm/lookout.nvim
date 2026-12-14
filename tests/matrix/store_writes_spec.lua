-- Owned rule (FR-101, NFR-020, NFR-023): persisted writes go through lock, merge, tmp and rename.
-- Owner: lua/lookout/shell/store.lua.
--
-- Rows:
--   owner        shell/store.lua's save under a concurrent second writer, a real second Neovim saving
--                through shell/store into the same review file while this one saves: every save
--                locked (one held by the other process makes this one wait for it), re-read through
--                store_parse (a malformed item planted in the file is reported to on_dropped by the
--                save itself), merged (every draft of both writers is in the file) and written by tmp
--                and rename (the file's inode changes, no .tmp is left, and every snapshot of the file
--                taken while both write parses whole).
--   siblings     orchestrator/review_state.lua: a ReviewState over shell/store, built as Review builds it
--                (ports store, rev_id, now), runs every review-document write it has: each DocChange kind
--                (put and delete of a draft, a viewed mark, a note and a refused reply), a `new` and a
--                `replace` claim, each won and lost, and both settles (rejected, posted).
--                  one by one: each operation re-reads the file through store_parse under the lock (an
--                  item planted in the file just before it is reported to on_dropped by that operation),
--                  each that changes the document replaces the file by tmp and rename (a new inode, no
--                  .tmp left), and a lost claim writes nothing (the inode stays);
--                  under a concurrent second writer (a real second Neovim holding the lock, then saving
--                  drafts through shell/store): the first operation waits for the lock, every snapshot of
--                  the file parses whole, and the file ends holding every draft of both writers and the
--                  outcome of every operation.
--                orchestrator/comments.lua through setup (CT-6's review world, the stand-in gh), its
--                writes reaching the Session's one Store through ReviewState; before each action a draft
--                store_parse drops is planted in the review file, and the action's write must report it
--                (setup's on_dropped: a line of the Session's log), replace the file by tmp and rename (the
--                original inode, held open, loses its last link) and leave no .tmp:
--                  in #142's review: c and :w (put_draft, twice), c and :q! on a resumed draft
--                  (delete_draft), a reply GitHub refuses (put_refused), that reply sent again and posted
--                  (delete_refused), s rejected by GitHub (a `new` claim won, then settled rejected) and s
--                  posted (a `new` claim won, then settled posted, taking every draft);
--                  in a commit review: c and :w (put_note), c and :q! on the resumed note (delete_note).
--                orchestrator/history.lua through setup (the review world's main with local commits,
--                GitHub answering each commit with #120 merged into main), <leader>rb caching the line's
--                commit in the Session's one Store's commit-prs cache:
--                  one by one: with another session's entry and an entry store_parse drops written into
--                  the cache, the next lookup's read and its put's re-read under the lock each report the
--                  dropped entry, the put keeps the other session's entry (merged), replaces the file by
--                  tmp and rename and leaves no .tmp; a commit already cached asks GitHub nothing and
--                  writes nothing;
--                  under a concurrent second writer (a real second Neovim holding the cache's lock, then
--                  putting commits through shell/store): the first blame's put writes only after that
--                  writer let go of the lock, every snapshot of the file parses whole, and the cache ends
--                  holding every commit of both writers.
--   not covered  none: every writer of a persisted file has a row. Lost claims (`record_exists`,
--                `record_changed`) and the `replace` claim are driven through ReviewState's own row; through
--                setup they need a second session or a reconciled unknown outcome, which
--                tests/acceptance/submit_spec.lua drives.
--   catch-all    static, over every shipped Lua file, comments blanked:
--                (1) file writes (io.open in a write mode, fs_open, fs_write, fs_rename, fs_unlink,
--                    writefile, os.rename, os.remove) and flock appear only in shell/store.lua;
--                (2) load, save, claim_submission and settle_submission called on a store appear only in
--                    orchestrator/review_state.lua, and commit_prs_get / commit_prs_put calls only in
--                    orchestrator/history.lua;
--                (3) lookout.StorePort is a field type only in lookout.ReviewStatePorts (types/store.lua),
--                    and lookout.HistoryStorePort only in lookout.HistoryPorts (types/history.lua) and
--                    lookout.ReviewParts (init.lua): the composition seam on which wiring/review hands
--                    wiring/history the Session's one Store (AD-1: wiring modules never require each
--                    other). It carries the port to History's ports and nothing else may.

local repo = require("lookout.core.repo")
local review_doc = require("lookout.core.review_doc")
local world = require("support.world")

local ROOT = world.ROOT
local OWNER = "lua/lookout/shell/store.lua"
local REVIEW_STATE = "lua/lookout/orchestrator/review_state.lua"
local HISTORY = "lua/lookout/orchestrator/history.lua"
local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local KEY = { kind = "pr", n = 7 }
local SHA = string.rep("a", 40)

-- The owner row ---------------------------------------------------------------------------------------------------

---Each writer's pause between two saves. A session saves at human pace; two writers saving back to back
---with no pause would starve each other's 20 ms lock polls (a save answers synchronously when the lock
---is free, so a tight loop gives the lock back for no event-loop turn), which no session does.
local PAUSE_MS = 25

---A second Neovim writing through shell/store, one write each: with `what` "review" (the default) it
---saves `n` drafts (`<prefix>1` … `<prefix>n`) into #7's review file; with "cache" it puts `n` commits'
---PRs (SHAs `<prefix>` then zeros then the index in hex, 40 lowercase hex digits; prefix one hex digit)
---into the commit-prs cache. First it holds the `lock` file `hold`: a number of ms (0: no hold), or a
---path, released once that file exists. It prints "held" once it holds the lock, "releasing" just
---before it lets go and "done" after its last write; a failed write exits 1 naming the error.
local SAVER = "local PAUSE_MS = " .. PAUSE_MS .. "\n" .. [[
local root, common, prefix, n, hold, lock, what = arg[1], arg[2], arg[3], tonumber(arg[4]), arg[5], arg[6], arg[7] or "review"
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local review_doc = require("lookout.core.review_doc")
local KEY = { kind = "pr", n = 7 }
local PRS = { { number = 120, title = "Add login form", author = { kind = "user", login = "carol" }, base_ref = "main", state = { kind = "merged", at = 1765418400 } } }
local seq = 0
local store = require("lookout.shell.store").new({
  common_dir = common,
  repo = { host = "github.com", owner = "lookout", name = "demo" },
  writer = "/second/worktree",
  rev_id = function()
    seq = seq + 1
    return prefix .. "-rev-" .. seq
  end,
  now = os.time,
  on_lost = function() end,
  on_dropped = function() end,
})
local function await(start)
  local answer
  start(function(r)
    answer = r
  end)
  assert(vim.wait(10000, function()
    return answer ~= nil
  end, 1), "the store never answered")
  if not answer.ok then
    io.stderr:write(vim.inspect(answer.error), "\n")
    os.exit(1)
  end
  return answer.value
end
if hold ~= "0" then
  local ffi = require("ffi")
  pcall(ffi.cdef, "int flock(int fd, int operation);")
  vim.fn.mkdir(vim.fs.dirname(lock), "p")
  local fd = assert(vim.uv.fs_open(lock, "a", 420))
  assert(ffi.C.flock(fd, 2) == 0)
  io.stdout:write("held\n")
  io.stdout:flush()
  if tonumber(hold) then
    vim.uv.sleep(tonumber(hold))
  else
    local deadline = vim.uv.hrtime() + 10e9
    while not vim.uv.fs_stat(hold) and vim.uv.hrtime() < deadline do
      vim.uv.sleep(10)
    end
  end
  io.stdout:write("releasing\n")
  io.stdout:flush()
  ffi.C.flock(fd, 8)
  vim.uv.fs_close(fd)
end
local pause = function()
  vim.wait(PAUSE_MS, function()
    return false
  end, 5)
end
if what == "cache" then
  for i = 1, n do
    local sha = prefix .. ("%039x"):format(i)
    await(function(cb)
      store.commit_prs_put(sha, PRS, cb)
    end)
    pause()
  end
else
  local base = await(function(cb)
    store.load(KEY, cb)
  end).loaded.doc
  for i = 1, n do
    local d = { kind = "file", id = prefix .. i, path = "src/a.lua", side = "RIGHT", commit = string.rep("a", 40), body = prefix }
    seq = seq + 1
    local mine = review_doc.apply(base, { { kind = "put_draft", draft = d } }, { now = os.time(), rev_ids = { prefix .. "-edit-" .. seq } })
    base = await(function(cb)
      store.save(KEY, base, mine, cb)
    end).doc
    pause()
  end
end
io.stdout:write("done\n")
io.stdout:flush()
]]

local function common_dir()
  local dir = world.tmpdir("store-writes")
  return assert(vim.uv.fs_realpath(dir))
end

local function review_file(common)
  return ("%s/lookout/reviews/%s/%s.json"):format(common, repo.repo_key(REPO), repo.key_string(KEY))
end

local function read_bytes(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local s = fd:read("*a")
  fd:close()
  return s
end

local function write_bytes(path, bytes)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(bytes)
  fd:close()
end

---Starts the saver process (SAVER: `hold` ms or a release file's path, `what` "review" by default);
---answers it with its growing stdout.
---@param hold integer|string
---@param what ("review"|"cache")?
local function start_saver(common, prefix, n, hold, lock, what)
  local script = world.tmpdir("saver") .. "/saver.lua"
  write_bytes(script, SAVER)
  local p = { out = "", err = "" }
  p.proc = vim.system({ vim.v.progpath, "--headless", "-l", script, ROOT, common, prefix, tostring(n), tostring(hold), lock, what or "review" }, {
    stdout = function(_, data)
      p.out = p.out .. (data or "")
    end,
    stderr = function(_, data)
      p.err = p.err .. (data or "")
    end,
  })
  return p
end

local function session(common, dropped)
  local seq = 0
  return require("lookout.shell.store").new({
    common_dir = common,
    repo = REPO,
    writer = "/this/worktree",
    rev_id = function()
      seq = seq + 1
      return "here-rev-" .. seq
    end,
    now = os.time,
    on_lost = function() end,
    on_dropped = function(path, items)
      dropped[#dropped + 1] = { path = path, items = items }
    end,
  })
end

local function answer_of(start)
  local answer
  start(function(r)
    answer = r
  end)
  local r = await(function()
    return answer
  end, 8000, "the store's answer")
  if not r.ok then
    error("the store answered " .. vim.inspect(r.error), 2)
  end
  return r.value
end

---The keys of `section`'s live (not tombstoned) items, sorted.
---@param doc lookout.ReviewDoc
---@param section lookout.StoreSection
---@return string[]
local function live_keys(doc, section)
  local keys = {}
  for k, item in pairs(doc[section]) do
    if not item.deleted then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)
  return keys
end

---The .tmp files left beside `file`.
---@param file string
---@return string[]
local function no_tmp(file)
  return vim.fn.glob(vim.fs.dirname(file) .. "/*.tmp", false, true)
end

---Snapshots `file` as a reader sees it now: whole when its bytes decode as a JSON object, else the bytes
---join `failures`.
---@param file string
---@param failures string[]
local function snapshot_whole(file, failures)
  local bytes = read_bytes(file)
  local ok, parsed = pcall(vim.json.decode, bytes)
  if not ok or type(parsed) ~= "table" then
    failures[#failures + 1] = bytes
  end
end

describe("persisted writes: owner", function()
  it("owner: shell/store saves under a concurrent second writer: locked, re-read through store_parse, merged, tmp and rename", function()
    local common = common_dir()
    local file = review_file(common)
    local dropped = {}
    local store = session(common, dropped)
    local base = answer_of(function(cb)
      store.load(KEY, cb)
    end).loaded.doc
    base = answer_of(function(cb)
      store.save(KEY, base, review_doc.apply(base, { { kind = "put_draft", draft = { kind = "file", id = "seed", path = "src/a.lua", side = "RIGHT", commit = SHA, body = "seed" } } }, { now = os.time(), rev_ids = { "seed-rev" } }), cb)
    end).doc

    -- re-read through store_parse: an item planted in the file after this session's load is parsed (and
    -- dropped) by the save's own re-read under the lock
    local raw = vim.json.decode(read_bytes(file))
    raw.drafts.planted = { rev = "p", at = 1, deleted = false, value = { kind = "file", id = "planted", path = "/abs", side = "RIGHT", commit = SHA, body = "" } }
    write_bytes(file, vim.json.encode(raw))
    local inode = assert(vim.uv.fs_stat(file)).ino -- no other writer runs until the second Neovim starts
    base = answer_of(function(cb)
      store.save(KEY, base, review_doc.apply(base, { { kind = "put_draft", draft = { kind = "file", id = "here0", path = "src/a.lua", side = "RIGHT", commit = SHA, body = "here" } } }, { now = os.time(), rev_ids = { "here-edit-0" } }), cb)
    end).doc
    eq(1, #dropped, "the save's re-read went through store_parse: " .. vim.inspect(dropped))
    eq({ file, "planted" }, { dropped[1].path, dropped[1].items[1].id })
    truthy(assert(vim.uv.fs_stat(file)).ino ~= inode, "the save replaced the file by rename")

    -- locked: the second writer holds the lock 400 ms before saving; this session's save waits for it
    local N, M = 20, 20
    local saver = start_saver(common, "there", N, 400, file .. ".lock")
    await(function()
      return saver.out:find("held", 1, true)
    end, 5000, "the second writer holding the lock")
    local t0 = vim.uv.hrtime()
    local snapshots, parse_failures = 0, {}
    for i = 1, M do
      local d = { kind = "file", id = "here" .. i, path = "src/a.lua", side = "RIGHT", commit = SHA, body = "here" }
      local mine = review_doc.apply(base, { { kind = "put_draft", draft = d } }, { now = os.time(), rev_ids = { "here-edit-" .. i } })
      base = answer_of(function(cb)
        store.save(KEY, base, mine, cb)
      end).doc
      if i == 1 then
        truthy((vim.uv.hrtime() - t0) / 1e6 >= 300, "the first save did not wait for the second writer's lock")
      end
      snapshot_whole(file, parse_failures)
      snapshots = snapshots + 1
      vim.wait(PAUSE_MS, function()
        return false
      end, 5)
    end
    local exit = saver.proc:wait(30000)
    eq({ 0, true }, { exit.code, saver.out:find("done", 1, true) ~= nil }, "the second writer's saves; stderr: " .. saver.err)

    eq({}, parse_failures, ("every one of %d snapshots is a whole document"):format(snapshots))

    local final = answer_of(function(cb)
      store.load(KEY, cb)
    end).loaded.doc
    local expected = { "seed", "here0" }
    for i = 1, N do
      expected[#expected + 1] = "there" .. i
    end
    for i = 1, M do
      expected[#expected + 1] = "here" .. i
    end
    table.sort(expected)
    eq(expected, live_keys(final, "drafts"), "every draft of both writers merged")
    eq({}, no_tmp(file), "no .tmp left")
    truthy(vim.uv.fs_stat(file .. ".lock"), "the lock file is kept")
  end)
end)

-- The sibling row: orchestrator/review_state.lua --------------------------------------------------------------

local FINGERPRINT = string.rep("f", 64)

local function draft(id)
  return { kind = "file", id = id, path = "src/a.lua", side = "RIGHT", commit = SHA, body = "draft " .. id }
end

local function note(id)
  return { kind = "file", id = id, path = "src/a.lua", rev = { kind = "worktree" }, body = "note " .. id }
end

local function refused(id)
  return { id = "PRRT_" .. id, text = "reply " .. id, reason = "rate limited" }
end

---A submission record sending the drafts `ids` at the revisions `doc` holds them.
---@param id string
---@param doc lookout.ReviewDoc
---@param ids string[]
local function record(id, doc, ids)
  local draft_revs = {}
  for _, d in ipairs(ids) do
    draft_revs[d] = doc.drafts[d].rev
  end
  return {
    id = id,
    login = "octo",
    pr = KEY.n,
    commit = SHA,
    event = "COMMENT",
    body = "",
    inline_count = #ids,
    draft_revs = draft_revs,
    fingerprint = FINGERPRINT,
    started_at = 1000,
    settle_until = 1061,
  }
end

---@class store_writes.StateOp
---@field what string
---@field run fun(state: lookout.ReviewState, cb: lookout.Callback<any>)
---@field check fun(value: any)?   judges the operation's answer
---@field writes boolean            false: the operation changes nothing, so writes no file

---@param change lookout.DocChange
---@return store_writes.StateOp
local function apply(change)
  return {
    what = "apply " .. change.kind,
    run = function(state, cb)
      state:apply({ change }, cb)
    end,
    writes = true,
  }
end

---A claim of `kind` ("new", or "replace" of `expected`) of record `id` sending `drafts`, answered `outcome`.
---@return store_writes.StateOp
local function claim_op(kind, id, drafts, outcome, expected)
  return {
    what = ("claim %s %s (%s)"):format(kind, id, outcome),
    run = function(state, cb)
      local rec = record(id, state:loaded().doc, drafts)
      state:claim_submission({ kind = kind, expected_id = expected, record = rec }, cb)
    end,
    check = function(value)
      eq(outcome, value.kind)
    end,
    writes = outcome == "claimed",
  }
end

---@return store_writes.StateOp
local function settle_op(kind, id)
  return {
    what = ("settle %s %s"):format(kind, id),
    run = function(state, cb)
      state:settle_submission({ kind = kind, record_id = id }, cb)
    end,
    writes = true,
  }
end

---Every review-document write ReviewState has, in an order where each claim and settle meets the state
---its outcome names: s1 is claimed, s2 loses to it, s3 replaces it, s4 loses to s3 (expected s1 is gone),
---s3 is rejected, s5 sends the draft "sent" and is posted.
---@type store_writes.StateOp[]
local STATE_OPS = {
  apply({ kind = "put_draft", draft = draft("keep") }),
  apply({ kind = "put_draft", draft = draft("sent") }),
  apply({ kind = "put_draft", draft = draft("gone") }),
  apply({ kind = "delete_draft", id = "gone" }),
  apply({ kind = "put_viewed", viewed = { path = "src/a.lua", blob = SHA } }),
  apply({ kind = "put_viewed", viewed = { path = "src/b.lua", blob = SHA } }),
  apply({ kind = "delete_viewed", path = "src/b.lua" }),
  apply({ kind = "put_note", note = note("keep") }),
  apply({ kind = "put_note", note = note("gone") }),
  apply({ kind = "delete_note", id = "gone" }),
  apply({ kind = "put_refused", refused = refused("keep") }),
  apply({ kind = "put_refused", refused = refused("gone") }),
  apply({ kind = "delete_refused", id = "PRRT_gone" }),
  claim_op("new", "s1", { "keep" }, "claimed"),
  claim_op("new", "s2", { "keep" }, "record_exists"),
  claim_op("replace", "s3", { "keep" }, "claimed", "s1"),
  claim_op("replace", "s4", { "keep" }, "record_changed", "s1"),
  settle_op("rejected", "s3"),
  claim_op("new", "s5", { "sent" }, "claimed"),
  settle_op("posted", "s5"),
}

---What the review holds once the draft "seed" (saved first, so the file exists before the first
---operation) and STATE_OPS were written: section -> its live item keys, sorted. "gone" of each section was
---deleted, "sent" left with the posted review, and no record is live once s3 was rejected and s5 posted.
local STATE_LIVE = {
  drafts = { "keep", "seed" },
  viewed = { "src/a.lua" },
  notes = { "keep" },
  refused = { "PRRT_keep" },
  submissions = {},
}

---A ReviewState over `store` as Review builds it, its tab open, loaded, with the draft "seed" saved.
---@param store lookout.StorePort
---@return lookout.ReviewState
local function review_state(store)
  local seq = 0
  local state = require("lookout.orchestrator.review_state").new(KEY, {
    store = store,
    rev_id = function()
      seq = seq + 1
      return "state-rev-" .. seq
    end,
    now = os.time,
  }, function()
    return true
  end)
  answer_of(function(cb)
    state:load(cb)
  end)
  answer_of(function(cb)
    state:apply({ { kind = "put_draft", draft = draft("seed") } }, cb)
  end)
  return state
end

---Runs `op` on `state` and judges its answer.
---@param state lookout.ReviewState
---@param op store_writes.StateOp
local function run_op(state, op)
  local value = answer_of(function(cb)
    op.run(state, cb)
  end)
  if op.check then
    op.check(value)
  end
end

---Adds a draft store_parse drops (an absolute path) to the file as it is, outside the store's lock.
local function plant(file, id)
  local raw = vim.json.decode(read_bytes(file))
  raw.drafts[id] = { rev = id .. "-rev", at = 1, deleted = false, value = { kind = "file", id = id, path = "/abs", side = "RIGHT", commit = SHA, body = "" } }
  write_bytes(file, vim.json.encode(raw))
end

describe("persisted writes: sibling orchestrator/review_state.lua", function()
  it("sibling: each DocChange kind, both claims won and lost, both settles: re-read through store_parse, written by tmp and rename, a lost claim writes nothing", function()
    local common = common_dir()
    local file = review_file(common)
    local dropped = {}
    local state = review_state(session(common, dropped))
    for i, op in ipairs(STATE_OPS) do
      local planted = "planted" .. i
      plant(file, planted)
      local inode, seen = assert(vim.uv.fs_stat(file)).ino, #dropped
      run_op(state, op)
      local reported = vim.iter(vim.list_slice(dropped, seen + 1)):any(function(d)
        return d.path == file and vim.iter(d.items):any(function(item)
          return item.id == planted
        end)
      end)
      truthy(reported, op.what .. ": re-read the file through store_parse: " .. vim.inspect(vim.list_slice(dropped, seen + 1)))
      if op.writes then
        truthy(assert(vim.uv.fs_stat(file)).ino ~= inode, op.what .. ": the file was replaced by rename")
      else
        eq(inode, assert(vim.uv.fs_stat(file)).ino, op.what .. ": nothing written")
      end
      eq({}, no_tmp(file), op.what .. ": no .tmp left")
    end
    local final = answer_of(function(cb)
      session(common, {}).load(KEY, cb)
    end).loaded.doc
    for section, keys in pairs(STATE_LIVE) do
      eq(keys, live_keys(final, section), section)
    end
  end)

  it("sibling: every ReviewState write under a concurrent second writer: locked, every snapshot whole, merged", function()
    local common = common_dir()
    local file = review_file(common)
    local state = review_state(session(common, {}))

    local N = 20
    local saver = start_saver(common, "there", N, 400, file .. ".lock")
    await(function()
      return saver.out:find("held", 1, true)
    end, 5000, "the second writer holding the lock")
    local t0 = vim.uv.hrtime()
    local parse_failures = {}
    for i, op in ipairs(STATE_OPS) do
      run_op(state, op)
      if i == 1 then
        truthy((vim.uv.hrtime() - t0) / 1e6 >= 300, "the first operation did not wait for the second writer's lock")
      end
      snapshot_whole(file, parse_failures)
      vim.wait(PAUSE_MS, function()
        return false
      end, 5)
    end
    local exit = saver.proc:wait(30000)
    eq({ 0, true }, { exit.code, saver.out:find("done", 1, true) ~= nil }, "the second writer's saves; stderr: " .. saver.err)
    eq({}, parse_failures, ("every one of %d snapshots is a whole document"):format(#STATE_OPS))

    local final = answer_of(function(cb)
      session(common, {}).load(KEY, cb)
    end).loaded.doc
    local drafts = vim.list_slice(STATE_LIVE.drafts)
    for i = 1, N do
      drafts[#drafts + 1] = "there" .. i
    end
    table.sort(drafts)
    eq(drafts, live_keys(final, "drafts"), "every draft of both writers merged")
    for section, keys in pairs(STATE_LIVE) do
      if section ~= "drafts" then
        eq(keys, live_keys(final, section), section)
      end
    end
    truthy(final.drafts.sent.deleted and final.submissions.s5.deleted, "the posted settle tombstoned its record and the draft it sent")
    eq({}, no_tmp(file), "no .tmp left")
  end)
end)

-- Through setup: the Session's one Store, as Comments and History reach it ------------------------------------
--
-- Production path (AD-15): the real setup, :Review and :w / :q! through Neovim's command dispatcher, keys
-- through Neovim's input with mappings applied, the stand-in gh. The store's on_dropped is setup's: each
-- item store_parse dropped becomes one line of the Session's log (`store <file> dropped <section> <id>:
-- <reason>`), read here through health_deps().session_for, as :Lookout log reads it.

local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")
local gh = require("support.gh")

local WAIT = world.WAIT_MS
local AUTH = "src/auth.lua"
local AUTH_HEAD = rw.lines("head", AUTH)
local SUBMIT_OP = "LookoutAddPullRequestReview"
local MY_REVIEWS_OP = "LookoutMyReviews"
local SUBMIT_FIXTURE = "graphql/submit/my_reviews.json"
local COMMIT_PRS_FIXTURE = "graphql/history/commit_prs.json"
local REVIEWS = "reviews" -- the stand-in's server-state list of reviews that reached GitHub

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---The event loop until `pred` holds, or the testcase fails naming `what`.
local function wait_for(what, pred, ms)
  if not vim.wait(ms or WAIT, pred, 10) then
    error("timed out waiting for " .. what, 2)
  end
end

---Runs the event loop for `ms` with nothing to wait for.
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

---How many lines of the current directory's Session's log report `id` dropped from `file`'s `section`.
---@param w review_world.World
local function dropped_count(w, file, section, id)
  local _, ports = require("lookout").health_deps().session_for(w.root)
  local needle = ("store %s dropped %s %s:"):format(file, section, id)
  return #vim.tbl_filter(function(n)
    return n.line:find(needle, 1, true) ~= nil
  end, assert(ports, "the current directory's Session").log.notes())
end

---Holds `file` open, so its inode cannot be handed to a later file (an action writing twice, such as a
---claim and its settle, would otherwise get the first inode back); answers a check, run once, of whether
---a rename replaced the file since: the held inode lost its last link and the path names a file again.
---@param file string
---@return fun(): boolean replaced
local function watch_replaced(file)
  local fd = assert(vim.uv.fs_open(file, "r", 0))
  return function()
    local held = assert(vim.uv.fs_fstat(fd))
    vim.uv.fs_close(fd)
    return held.nlink == 0 and vim.uv.fs_stat(file) ~= nil
  end
end

---@class store_writes.SetupOp
---@field what string
---@field act fun()             the user's action: keys, :w, :q!
---@field done fun(): boolean   its outcome is on disk

---Runs `op` against the review file `file` (which exists): a draft store_parse drops is planted in it
---first, outside the lock, once the previous action's writes are over. The action's write re-reads the
---file through store_parse (the Session's log names the planted draft), replaces it by tmp and rename
---(a new inode) and leaves no .tmp.
---@param w review_world.World
---@param file string
---@param i integer
---@param op store_writes.SetupOp
local function run_setup_op(w, file, i, op)
  settle(150)
  local planted = "planted" .. i
  plant(file, planted)
  local replaced = watch_replaced(file)
  op.act()
  wait_for(op.what .. ": its outcome on disk", op.done)
  wait_for(op.what .. ": re-read the file through store_parse", function()
    return dropped_count(w, file, "drafts", planted) > 0
  end)
  truthy(replaced(), op.what .. ": the file was replaced by rename")
  eq({}, no_tmp(file), op.what .. ": no .tmp left")
end

-- Comments (orchestrator/comments.lua) through ReviewState ----------------------------------------------------

---The composer float a key opened (it holds the cursor).
local function composer()
  wait_for("the composer float", function()
    return rw.in_float() and cw.editing() ~= nil
  end)
end

---Replaces the current buffer's text, as typed, ending in normal mode.
local function type_text(text)
  press("<Esc>ggcG" .. text .. "<Esc>")
end

---`c` on a line of the pane's file, `text` typed, :w, the composer closed.
local function comment_at(line, text)
  rw.focus(assert(rw.pane(), "no file pane"), line)
  press("c")
  composer()
  type_text(text)
  vim.api.nvim_cmd({ cmd = "write" }, {})
  if rw.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

---`c` on a line holding a draft or note, which the composer resumes; `:q!` discards it.
local function discard_at(line, text)
  rw.focus(assert(rw.pane(), "no file pane"), line)
  press("c")
  composer()
  eq({ text }, rw.buf_lines(vim.api.nvim_get_current_buf()), "the composer resumed " .. text)
  vim.api.nvim_cmd({ cmd = "quit", bang = true }, {})
end

---`:Review <arg>`; waits for a panel with a Files section.
local function open_review(arg)
  vim.api.nvim_cmd({ cmd = "Review", args = { arg } }, {})
  wait_for("the review panel of " .. arg, function()
    return rw.panel() ~= nil and rw.section(rw.panel_lines(), "Files") ~= nil
  end)
end

---<CR> on a file's panel line; waits until the pane shows it.
local function open_file(path)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
  end)
end

---GitHub's answers to a submission: the first rejected (two threads GitHub cannot place), every later one
---posted (types/submit.lua, "The GitHub boundary"); my reviews read from the reviews that reached it.
---@return table
local function submissions()
  local f = fixture(SUBMIT_FIXTURE)
  local review = f.review
  review.comments.totalCount = 2
  return {
    [SUBMIT_OP] = {
      { stdout = f.rejected.stdout, stderr = f.rejected.stderr, exit = f.rejected.exit },
      {
        stdout_state = { list = REVIEWS, template = { data = { addPullRequestReview = { pullRequestReview = review } } } },
        append = { to = REVIEWS, value = review },
        repeats = true,
      },
    },
    [MY_REVIEWS_OP] = { { stdout_state = { list = REVIEWS, template = f[MY_REVIEWS_OP] }, repeats = true } },
  }
end

---The current tab's submit view: the body editor (acwrite) beside a float with an "Event: " line.
---@return integer? editor_win
local function submit_editor()
  local editor, summary
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if rw.is_safe(buf) then
      if vim.bo[buf].buftype == "acwrite" then
        editor = editor or win
      elseif rw.find(rw.buf_lines(buf), "^Event: ") then
        summary = win
      end
    end
  end
  return summary and editor
end

---`s` in the panel, a body typed into the submit view, <C-s>.
local function submit()
  rw.focus(assert(rw.panel(), "no review panel in the current tab"), 1)
  press("s")
  wait_for("the submit view", submit_editor)
  vim.api.nvim_set_current_win(assert(submit_editor()))
  press('gg"_dGiLooks good.<Esc><C-s>')
end

---The live submission records stored for the repository.
local function records(w)
  return cw.stored(w, function(v)
    return type(v.settle_until) == "number" and type(v.fingerprint) == "string" and type(v.draft_revs) == "table"
  end)
end

describe("persisted writes: sibling orchestrator/comments.lua through setup", function()
  it("sibling: Comments' drafts, refused replies and both submissions reach the review file through ReviewState: re-read through store_parse, written by tmp and rename", function()
    local w = cw.new()
    cw.serve(w, { reply = "locked", review = { responses = submissions() } })
    w:enter()
    require("lookout").setup(w:setup_opts())
    open_review(tostring(rw.PR))
    open_file(AUTH)
    eq(AUTH_HEAD, rw.buf_lines(select(2, rw.pane())), "the pane shows #142's head of " .. AUTH)
    comment_at(45, "seed draft")
    wait_for("the review file holding the seed draft", function()
      return #cw.review_files(w) == 1 and cw.draft(w, "seed draft") ~= nil
    end)
    local file = cw.review_file(w)
    local reply_win
    ---@type store_writes.SetupOp[]
    local ops = {
      {
        what = "c and :w (put_draft)",
        act = function()
          comment_at(32, "kept draft")
        end,
        done = function()
          return cw.draft(w, "kept draft") ~= nil
        end,
      },
      {
        what = "c and :w (put_draft)",
        act = function()
          comment_at(50, "gone draft")
        end,
        done = function()
          return cw.draft(w, "gone draft") ~= nil
        end,
      },
      {
        what = "c and :q! (delete_draft)",
        act = function()
          discard_at(50, "gone draft")
        end,
        done = function()
          return cw.draft(w, "gone draft") == nil
        end,
      },
      {
        what = "a reply GitHub refuses (put_refused)",
        act = function()
          rw.focus_panel("should this be httpOnly%?$")
          press("<CR>")
          wait_for("the reply area", function()
            return cw.editing() ~= nil
          end)
          reply_win = vim.api.nvim_get_current_win()
          type_text("please reconsider")
          press("<C-s>")
        end,
        done = function()
          local r = cw.refused(w)
          return #r == 1 and r[1].id == "PRRT_open" and r[1].text == "please reconsider"
        end,
      },
      {
        what = "the reply sent again and posted (delete_refused)",
        act = function()
          cw.serve(w, { reply = "ok", review = { responses = submissions() } })
          vim.api.nvim_set_current_win(reply_win)
          press("<Esc><C-s>")
        end,
        done = function()
          return #cw.refused(w) == 0 and #cw.calls(cw.OPS.reply) == 1
        end,
      },
      {
        what = "s rejected by GitHub (claim new, settle rejected)",
        act = function()
          vim.api.nvim_set_current_win(reply_win)
          press("q") -- the thread view closes
          wait_for("the thread view closed", function()
            return cw.editing() == nil and not rw.in_float()
          end)
          submit()
        end,
        done = function()
          return #cw.calls(SUBMIT_OP) == 1 and #records(w) == 0
        end,
      },
      {
        what = "s posted by GitHub (claim new, settle posted)",
        act = submit,
        done = function()
          return #cw.calls(SUBMIT_OP) == 2 and #records(w) == 0 and cw.draft(w, "kept draft") == nil
        end,
      },
    }
    for i, op in ipairs(ops) do
      run_setup_op(w, file, i, op)
    end
    eq(1, #gh.list(REVIEWS), "one review reached GitHub")
    eq({}, cw.drafts(w), "the posted review took every draft")
  end)

  it("sibling: Comments' local notes reach the review file through ReviewState: re-read through store_parse, written by tmp and rename", function()
    local w = rw.new()
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    open_review(w:pr().base) -- a commit review: its comments are local notes
    open_file("src/util.lua")
    comment_at(2, "seed note")
    local function note(body)
      return cw.stored(w, function(v)
        return v.body == body and type(v.rev) == "table"
      end)[1]
    end
    wait_for("the review file holding the seed note", function()
      return #cw.review_files(w) == 1 and note("seed note") ~= nil
    end)
    local file = cw.review_file(w)
    ---@type store_writes.SetupOp[]
    local ops = {
      {
        what = "c and :w (put_note)",
        act = function()
          comment_at(5, "gone note")
        end,
        done = function()
          return note("gone note") ~= nil
        end,
      },
      {
        what = "c and :q! (delete_note)",
        act = function()
          discard_at(5, "gone note")
        end,
        done = function()
          return note("gone note") == nil
        end,
      },
    }
    for i, op in ipairs(ops) do
      run_setup_op(w, file, i, op)
    end
    truthy(note("seed note"), "the seed note kept")
  end)

  it("sibling: a whole section store_parse drops is one line of the Session's log, naming the section and no item", function()
    local w = cw.new()
    cw.serve(w, {})
    w:enter()
    require("lookout").setup(w:setup_opts())
    open_review(tostring(rw.PR))
    open_file(AUTH)
    comment_at(45, "seed draft")
    wait_for("the review file holding the seed draft", function()
      return #cw.review_files(w) == 1 and cw.draft(w, "seed draft") ~= nil
    end)
    local file = cw.review_file(w)
    settle(150)
    local raw = vim.json.decode(read_bytes(file))
    raw.notes = "not an object"
    write_bytes(file, vim.json.encode(raw))
    comment_at(32, "next draft")
    local _, ports = require("lookout").health_deps().session_for(w.root)
    local line = ("store %s dropped the whole notes section: is not an object"):format(file)
    wait_for("the log line naming the dropped section", function()
      return vim.iter(assert(ports, "the current directory's Session").log.notes()):any(function(n)
        return n.line == line
      end)
    end)
    truthy(cw.draft(w, "next draft"), "the rest of the file was used and written")
  end)
end)

-- History (orchestrator/history.lua): the commit-prs cache -----------------------------------------------------

local UTIL = "src/util.lua"

---A review world whose main has `n` more local commits, the i-th changing src/util.lua's line i (so
---blaming line i at HEAD names commit i), with GitHub answering every commit's PRs with the fixture:
---#120 merged into main, beside a backport. Entered and set up. Answers the world and the commits.
---@param n integer
---@return review_world.World, string[]
local function history_world(n)
  local w = rw.new()
  local lines = rw.lines("base", UTIL)
  local shas = {}
  for i = 1, n do
    lines[i] = ("local t%d = %d0"):format(i, i)
    shas[i] = w.repo:commit({ [UTIL] = rw.text(lines) }, "util " .. i)
  end
  w:serve({ responses = { [rw.OPS.commit_prs] = { { stdout = fixture(COMMIT_PRS_FIXTURE), repeats = true } } } })
  w:enter()
  require("lookout").setup(w:setup_opts())
  return w, shas
end

---The cache file of the review world's repository.
---@param w review_world.World
local function cache_file(w)
  return ("%s/lookout/commit-prs/%s.json"):format(w.git_dir, repo.repo_key(REPO))
end

---The cache's raw entries as on disk; {} while there is no file.
local function cache_entries(file)
  local bytes = read_bytes(file)
  return bytes and vim.json.decode(bytes).entries or {}
end

---The blame float naming #120 (in its title), or nil.
---@return integer? win
local function blame_float()
  for _, f in ipairs(rw.floats()) do
    if f.safe and cw.title(f.win):find("#120", 1, true) then
      return f.win
    end
  end
  return nil
end

---Waits for the blame float naming #120, then closes it with its own `q`, which puts the cursor back in
---the file.
local function close_blame()
  wait_for("the blame float naming #120", blame_float)
  vim.api.nvim_set_current_win(assert(blame_float()))
  press("q")
  wait_for("the blame float closed", function()
    return #rw.floats() == 0
  end)
end

---<leader>rb on line `line` of src/util.lua.
---@param w review_world.World
local function press_blame(w, line)
  vim.cmd.edit(vim.fn.fnameescape(w:path(UTIL)))
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  press("<leader>rb")
end

---<leader>rb on line `line` of src/util.lua, its float awaited and closed.
---@param w review_world.World
local function blame(w, line)
  press_blame(w, line)
  close_blame()
end

local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

describe("persisted writes: sibling orchestrator/history.lua through setup", function()
  it("sibling: <leader>rb caches a commit's PRs: re-read through store_parse under the lock, merged, written by tmp and rename; a cached commit writes nothing", function()
    local w, shas = history_world(2)
    local file = cache_file(w)
    blame(w, 1)
    wait_for("the first commit's PRs cached", function()
      return cache_entries(file)[shas[1]] ~= nil
    end)

    -- another session's entry and an entry store_parse drops, written outside the lock
    local other = string.rep("c", 40)
    local raw = vim.json.decode(read_bytes(file))
    raw.entries[other] = raw.entries[shas[1]]
    raw.entries.planted = "not a list of PRs"
    write_bytes(file, vim.json.encode(raw))
    local replaced = watch_replaced(file)
    blame(w, 2)
    wait_for("the second commit's PRs cached", function()
      return cache_entries(file)[shas[2]] ~= nil
    end)
    eq(2, dropped_count(w, file, "entries", "planted"), "the lookup's read and the put's re-read under the lock each parsed the file through store_parse")
    eq(sorted_keys({ [other] = 1, [shas[1]] = 1, [shas[2]] = 1 }), sorted_keys(cache_entries(file)), "merged with the file as it was, the dropped entry gone")
    truthy(replaced(), "the cache was replaced by rename")
    eq({}, no_tmp(file), "no .tmp left")

    replaced = watch_replaced(file)
    local lookups = gh.count(rw.OPS.commit_prs)
    blame(w, 1)
    settle(200)
    eq(lookups, gh.count(rw.OPS.commit_prs), "a cached commit asks GitHub nothing")
    eq(false, replaced(), "a cached commit writes nothing")
  end)

  it("sibling: <leader>rb under a concurrent second writer of the cache: the put waits for its lock, every snapshot whole, merged", function()
    local M, N = 5, 20
    local w, shas = history_world(M)
    local file = cache_file(w)
    local release = world.tmpdir("release") .. "/go"
    local saver = start_saver(w.git_dir, "b", N, release, file .. ".lock", "cache")
    await(function()
      return saver.out:find("held", 1, true)
    end, 5000, "the second writer holding the cache's lock")

    -- the first blame's put meets the held lock: its entry appears only after the second writer let go
    local early = false
    press_blame(w, 1)
    wait_for("the commit's PR lookup", function()
      return gh.count(rw.OPS.commit_prs) >= 1
    end)
    vim.wait(400, function()
      early = early or cache_entries(file)[shas[1]] ~= nil
      return early
    end, 10)
    write_bytes(release, "")
    wait_for("the first commit's PRs cached", function()
      local cached = cache_entries(file)[shas[1]] ~= nil
      early = early or (cached and not saver.out:find("releasing", 1, true))
      return cached
    end, 5000)
    eq(false, early, "the put wrote while the second writer held the cache's lock")
    close_blame()

    local parse_failures = {}
    for i = 2, M do
      blame(w, i)
      snapshot_whole(file, parse_failures)
      settle(PAUSE_MS)
    end
    local exit = saver.proc:wait(30000)
    eq({ 0, true }, { exit.code, saver.out:find("done", 1, true) ~= nil }, "the second writer's puts; stderr: " .. saver.err)
    eq({}, parse_failures, ("every one of %d snapshots is a whole document"):format(M - 1))

    local expected = vim.list_slice(shas)
    for i = 1, N do
      expected[#expected + 1] = "b" .. ("%039x"):format(i)
    end
    table.sort(expected)
    eq(expected, sorted_keys(cache_entries(file)), "every commit of both writers cached")
    eq({}, no_tmp(file), "no .tmp left")
  end)
end)

-- The static catch-all ---------------------------------------------------------------------------------------------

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
  return assert(read_bytes(ROOT .. "/" .. rel), "cannot read " .. rel)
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

---Each match of any of `patterns` in `code` for which `keep(match)` holds (default: all), as "line N: text".
---@param code string   source with comments blanked
---@param patterns string[]
---@param keep (fun(match: string): boolean)?
---@return string[]
local function hits(code, patterns, keep)
  local out = {}
  for _, pattern in ipairs(patterns) do
    local from = 1
    while true do
      local s, e = code:find(pattern, from)
      if not s then
        break
      end
      local m = code:sub(s, e)
      if not keep or keep(m) then
        out[#out + 1] = ("line %d: %s"):format(line_of(code, s), m)
      end
      from = e + 1
    end
  end
  return out
end

---The doors to the file system's write side, and flock.
local WRITE_DOORS = {
  "%f[%w_]fs_open%f[^%w_]",
  "%f[%w_]fs_write%f[^%w_]",
  "%f[%w_]fs_rename%f[^%w_]",
  "%f[%w_]fs_unlink%f[^%w_]",
  "%f[%w_]writefile%f[^%w_]",
  "%f[%w_]os%s*%.%s*rename%f[^%w_]",
  "%f[%w_]os%s*%.%s*remove%f[^%w_]",
  "%f[%w_]flock%f[^%w_]",
}

---io.open calls; kept only when the mode is not a read-only literal ("r", "rb") or absent.
local IO_OPEN = { "%f[%w_]io%s*%.%s*open%s*%b()" }

---@param call string  `io.open(...)`
---@return boolean
local function opens_for_write(call)
  local args = call:match("%((.*)%)$")
  local depth, split = 0, nil
  for i = 1, #args do
    local c = args:sub(i, i)
    if c == "(" or c == "{" or c == "[" then
      depth = depth + 1
    elseif c == ")" or c == "}" or c == "]" then
      depth = depth - 1
    elseif c == "," and depth == 0 then
      split = i
      break
    end
  end
  if not split then
    return false -- io.open(path): read mode
  end
  local mode = vim.trim(args:sub(split + 1))
  return not (mode:match("^[\"']rb?[\"']$") ~= nil)
end

---@param code string
---@return string[]
local function file_writes(code)
  return vim.list_extend(hits(code, WRITE_DOORS), hits(code, IO_OPEN, opens_for_write))
end

---Calls on a store value: a receiver ending in `store`, then one of the review-document methods.
---@param code string
---@return string[]
local function store_calls(code)
  local patterns = {}
  for _, method in ipairs({ "load", "save", "claim_submission", "settle_submission" }) do
    patterns[#patterns + 1] = "[%w_]*[Ss]tore%s*[%.:]%s*" .. method .. "%s*%("
  end
  return hits(code, patterns)
end

---@param code string
---@return string[]
local function cache_calls(code)
  return hits(code, { "%f[%w_]commit_prs_get%s*%(", "%f[%w_]commit_prs_put%s*%(" })
end

---Whether an annotated type word (`T`, `T?`, `A|T|nil`) is `type_name`, possibly optional.
---@param word string
---@param type_name string
---@return boolean
local function is_type(word, type_name)
  for part in word:gmatch("[^|]+") do
    if (part:gsub("%?$", "")) == type_name then
      return true
    end
  end
  return false
end

---Every field whose type is `type_name`, with the class or alias it is declared in: `---@field f T`
---under the last `---@class`, and `f: T` inside a table literal on an annotation line. A function
---returning or taking the type is not a field of that type.
---@param src string
---@param type_name string   e.g. "lookout.StorePort"
---@return { line: integer, owner: string? }[]
local function field_types(src, type_name)
  local found, n, owner = {}, 0, nil
  local in_literal = "{[^}]*[%w_]+%??%s*:%s*" .. vim.pesc(type_name) .. "%f[^%w_.]"
  for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    owner = line:match("^%s*%-%-%-%s*@class%s+([%w_.]+)") or line:match("^%s*%-%-%-%s*@alias%s+([%w_.]+)") or owner
    local word = line:match("^%s*%-%-%-%s*@field%s+[%w_]+%??%s+([^%s]+)")
    if (word and is_type(word, type_name)) or (line:match("^%s*%-%-%-") and line:find(in_literal)) then
      found[#found + 1] = { line = n, owner = owner }
    end
  end
  return found
end

---Every hit of `scan` outside `allowed`, as "file line N: text"; also answers how many hits `allowed`
---files had.
local function offences(scan, allowed)
  local out, inside = {}, 0
  for _, file in ipairs(shipped_lua()) do
    local found = scan(strip_comments(read(file)))
    if allowed[file] then
      inside = inside + #found
    else
      for _, h in ipairs(found) do
        out[#out + 1] = file .. " " .. h
      end
    end
  end
  return out, inside
end

describe("persisted writes: catch-all", function()
  it("catch-all: file writes and flock appear only in shell/store.lua", function()
    local found, in_owner = offences(file_writes, { [OWNER] = true })
    eq({}, found)
    truthy(in_owner > 0, "the scan found no write in " .. OWNER)
  end)

  it("catch-all: review documents are loaded, saved, claimed and settled on a store only by review_state.lua, the commit-prs cache only by history.lua", function()
    local found = offences(store_calls, { [REVIEW_STATE] = true })
    eq({}, found, "store load/save/claim/settle outside " .. REVIEW_STATE)
    found = offences(cache_calls, { [HISTORY] = true, [OWNER] = true })
    eq({}, found, "commit_prs_get/put outside " .. HISTORY)
  end)

  it("catch-all: lookout.StorePort is a field type only in ReviewStatePorts, HistoryStorePort only in HistoryPorts and the ReviewParts seam", function()
    ---Each type -> the "<file> <class>" fields of it may be declared in. ReviewParts.store (init.lua) is
    ---the composition seam that hands History the Session's one Store: wiring/review builds the Store and
    ---wiring/history, which may not require it (AD-1), receives it as the HistoryStorePort its
    ---HistoryPorts takes. It carries the port and nothing reads the cache through it, so it is the one
    ---carrier admitted beside the port's consumer.
    local allowed = {
      ["lookout.StorePort"] = { ["lua/lookout/types/store.lua lookout.ReviewStatePorts"] = true },
      ["lookout.HistoryStorePort"] = {
        ["lua/lookout/types/history.lua lookout.HistoryPorts"] = true,
        ["lua/lookout/init.lua lookout.ReviewParts"] = true,
      },
    }
    local bad, seen = {}, {}
    for _, file in ipairs(shipped_lua()) do
      local src = read(file)
      for type_name, owners in pairs(allowed) do
        for _, f in ipairs(field_types(src, type_name)) do
          local where = ("%s %s"):format(file, tostring(f.owner))
          seen[where] = (seen[where] or 0) + 1
          if not owners[where] then
            bad[#bad + 1] = ("%s line %d: a %s field in %s"):format(file, f.line, type_name, tostring(f.owner))
          end
        end
      end
    end
    eq({}, bad)
    eq(1, seen["lua/lookout/types/store.lua lookout.ReviewStatePorts"], "the scan found ReviewStatePorts.store")
    eq(1, seen["lua/lookout/types/history.lua lookout.HistoryPorts"], "the scan found HistoryPorts.store")
    eq(1, seen["lua/lookout/init.lua lookout.ReviewParts"], "the scan found ReviewParts.store")
  end)

  it("catch-all scanners: flag what they name, ignore comments, read-only opens and look-alikes", function()
    local function n_writes(src)
      return #file_writes(strip_comments(src))
    end
    eq(1, n_writes('local fd = io.open(p, "w")'))
    eq(1, n_writes("local fd = io.open(p, mode)"))
    eq(1, n_writes('io.open(vim.fs.joinpath(a, b), "a+")'))
    eq(0, n_writes('io.open(p, "rb")'))
    eq(0, n_writes("io.open(p)"))
    eq(1, n_writes("vim.uv.fs_open(p, 'w', 420)"))
    eq(1, n_writes("local uv = vim.loop; uv.fs_rename(a, b)"))
    eq(1, n_writes("vim.fn.writefile(lines, p)"))
    eq(1, n_writes("os.remove(p)"))
    eq(1, n_writes('ffi.cdef("int flock(int fd, int operation);")'))
    eq(0, n_writes("-- vim.uv.fs_write(fd, data) in a comment"))
    eq(0, n_writes("local my_fs_opener = 1"))
    eq(1, #store_calls("ports.store.save(key, base, mine, cb)"))
    eq(1, #store_calls("self.store:claim_submission(key, c, cb)"))
    eq(0, #store_calls("state:load(cb)"))
    eq(0, #store_calls("self._state.settle_submission(s, cb)"))
    eq(1, #cache_calls("store.commit_prs_put(sha, prs, cb)"))
    eq(0, #cache_calls("gh.commit_prs(sha, cb)"))
    local typed = "---@class lookout.X\n---@field store lookout.StorePort\n---@alias lookout.Y { store: lookout.StorePort }\n---@field h lookout.HistoryStorePort"
    eq({ { line = 2, owner = "lookout.X" }, { line = 3, owner = "lookout.Y" } }, field_types(typed, "lookout.StorePort"))
    eq(1, #field_types(typed, "lookout.HistoryStorePort"))
    eq(0, #field_types("---@class lookout.StorePort : lookout.HistoryStorePort", "lookout.HistoryStorePort"))
    eq(0, #field_types("---@class lookout.M\n---@field new fun(opts: lookout.StoreOpts): lookout.StorePort", "lookout.StorePort"))
    eq(1, #field_types("---@class lookout.M\n---@field store lookout.StorePort?", "lookout.StorePort"))
  end)
end)
