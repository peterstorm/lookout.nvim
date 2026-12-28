-- shell/store: the StorePort over the review files and the commit-prs cache (AD-4, AD-5, AD-26; FR-100,
-- FR-101, FR-104; NFR-020, NFR-023), driven in a temp common directory on the real event loop. A second
-- session is a second store.new over the same directory with another writer; a session after a restart
-- is a new store.new with the same writer. A held lock is a flock this process takes on its own
-- descriptor of `<file>.lock` (flock locks belong to the open file description, so a second open in one
-- process conflicts like a second process would); a killed holder is a real second Neovim.

local repo = require("lookout.core.repo")
local review_doc = require("lookout.core.review_doc")

local MODULE = "lookout.shell.store"
local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local KEY = { kind = "pr", n = 7 }
local SHA = string.rep("a", 40)
local FINGERPRINT = string.rep("f", 64)
local LOCK_WAIT_MS = 2000
-- The wall-clock bounds, scaled for a loaded host (support/budget.lua) and kept below the 2 s lock
-- wait, so a save that waited on the lock still fails them: a call returns to the editor within
-- RETURN_MS (NFR-001), and a save no live holder blocks answers within FREE_MS.
local budget = require("support.budget")
local RETURN_MS = budget.nfr001(LOCK_WAIT_MS).return_ms
local FREE_MS = budget.answer_bound(0, 500, LOCK_WAIT_MS)
local LOST_D = "lookout: your draft at src/a.lua:40 was replaced by a later save in another session"

local ffi = require("ffi")
pcall(ffi.cdef, "int flock(int fd, int operation);")
local LOCK_EX, LOCK_UN = 2, 8

-- A session ---------------------------------------------------------------------------------------------------

---@class store_spec.Session
---@field store lookout.StorePort
---@field lost string[]                                 every line on_lost was given, in order
---@field dropped { path: string, dropped: lookout.Dropped[] }[]
---@field clock { now: integer }

---A fresh common directory.
local function common_dir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return assert(vim.uv.fs_realpath(dir))
end

local revs = 0

---A store session over `common` as `writer`, built by `module` (default: the store module).
---@return store_spec.Session
local function session(common, writer, module)
  local s = { lost = {}, dropped = {}, clock = { now = 1000000 } }
  s.store = (module or require(MODULE)).new({
    common_dir = common,
    repo = REPO,
    writer = writer,
    rev_id = function()
      revs = revs + 1
      return ("rev-%d"):format(revs)
    end,
    now = function()
      return s.clock.now
    end,
    on_lost = function(lines)
      vim.list_extend(s.lost, lines)
    end,
    on_dropped = function(path, dropped)
      s.dropped[#s.dropped + 1] = { path = path, dropped = dropped }
    end,
  })
  return s
end

---Starts a store call; answers its Result once the callback ran (the event loop runs meanwhile).
local function call(start, ms)
  local answer
  start(function(r)
    answer = r
  end)
  return await(function()
    return answer
  end, ms or LOCK_WAIT_MS + 2000, "the store's answer")
end

local function ok_value(r, what)
  if not r.ok then
    error(("%s failed: %s"):format(what or "the store call", vim.inspect(r.error)), 2)
  end
  return r.value
end

local function load(s, key)
  return call(function(cb)
    s.store.load(key or KEY, cb)
  end)
end

local function save(s, base, mine, key)
  return call(function(cb)
    s.store.save(key or KEY, base, mine, cb)
  end)
end

local function claim(s, c)
  return call(function(cb)
    s.store.claim_submission(KEY, c, cb)
  end)
end

local function settle(s, st)
  return call(function(cb)
    s.store.settle_submission(KEY, st, cb)
  end)
end

-- Values --------------------------------------------------------------------------------------------------------

local function line_draft(id, line, body)
  return { kind = "line", id = id, path = "src/a.lua", side = "RIGHT", commit = SHA, line = line, snapshot = { "x" }, body = body }
end

local function file_draft(id, body)
  return { kind = "file", id = id, path = "src/a.lua", side = "RIGHT", commit = SHA, body = body or ("body " .. id) }
end

local function record(id, draft_revs)
  return {
    id = id,
    login = "octo",
    pr = 7,
    commit = SHA,
    event = "COMMENT",
    typed = "",
    body = "",
    inline_count = 0,
    draft_revs = draft_revs or {},
    fingerprint = FINGERPRINT,
    started_at = 1000,
    settle_until = 1061,
  }
end

local function stamp_ids(n)
  local ids = {}
  for i = 1, n do
    revs = revs + 1
    ids[i] = ("edit-%d"):format(revs)
  end
  return ids
end

---`doc` after putting each draft (one change each).
local function put(doc, ...)
  local changes = vim.tbl_map(function(d)
    return { kind = "put_draft", draft = d }
  end, { ... })
  return review_doc.apply(doc, changes, { now = 1000000, rev_ids = stamp_ids(#changes) })
end

---Saves the drafts over `base`; answers the stored document.
local function save_drafts(s, base, ...)
  return ok_value(save(s, base, put(base, ...)), "save").doc
end

local function body_of(doc, id)
  local item = doc.drafts[id]
  return item and not item.deleted and item.value.body or nil
end

-- The disk ------------------------------------------------------------------------------------------------------

local function review_file(common, key)
  return ("%s/lookout/reviews/%s/%s.json"):format(common, repo.repo_key(REPO), repo.key_string(key or KEY))
end

local function cache_file(common)
  return ("%s/lookout/commit-prs/%s.json"):format(common, repo.repo_key(REPO))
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

local function decoded(path)
  return vim.json.decode(assert(read_bytes(path), "no file " .. path), { luanil = { object = true, array = true } })
end

local function tmp_files(dir)
  return vim.fn.glob(dir .. "/*.tmp", false, true)
end

---Holds flock(LOCK_EX) on `path` (created when missing) through this process's own descriptor; answers
---the release.
local function hold(path)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = assert(vim.uv.fs_open(path, "a", 420))
  assert(ffi.C.flock(fd, LOCK_EX) == 0, "the spec could not take the lock")
  local released = false
  return function()
    if not released then
      released = true
      ffi.C.flock(fd, LOCK_UN)
      vim.uv.fs_close(fd)
    end
  end
end

local function now_ms()
  return vim.uv.hrtime() / 1e6
end

-- The specs -----------------------------------------------------------------------------------------------------

describe("store load and save", function()
  it("loads a review with no file as a writable empty document and writes nothing", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    eq({ loaded = { kind = "writable", doc = review_doc.empty(KEY) }, lost = {} }, ok_value(load(s)))
    eq(nil, vim.uv.fs_stat(common .. "/lookout/reviews"), "a load creates nothing")
  end)

  it("saves to <common>/lookout/reviews/<repo key>/<review key>.json and loads it back, in a second session too", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local base = ok_value(load(s)).loaded.doc
    local stored = save_drafts(s, base, line_draft("d1", 40, "first"), file_draft("d2"))
    eq("first", body_of(stored, "d1"))
    local on_disk = decoded(review_file(common))
    eq(1, on_disk.schema)
    eq(KEY, on_disk.key)
    eq("first", on_disk.drafts.d1.value.body)
    local other = session(common, "/w/two")
    eq({ kind = "writable", doc = stored }, ok_value(load(other)).loaded)
  end)

  it("keeps a second session's save of other drafts: the save re-reads the file and merges", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local base_a = ok_value(load(a)).loaded.doc
    local base_b = ok_value(load(b)).loaded.doc
    save_drafts(a, base_a, line_draft("mine", 40, "a's"))
    local r = ok_value(save(b, base_b, put(base_b, line_draft("theirs", 41, "b's"))))
    eq({}, r.conflicts)
    eq("a's", body_of(r.doc, "mine"), "the answer holds the other session's draft")
    local final = ok_value(load(a)).loaded.doc
    eq("a's", body_of(final, "mine"))
    eq("b's", body_of(final, "theirs"))
  end)

  it("takes the other session's edit of an item this save did not change", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local base = save_drafts(a, ok_value(load(a)).loaded.doc, line_draft("d", 40, "original"))
    local base_b = ok_value(load(b)).loaded.doc
    save_drafts(b, base_b, line_draft("d", 40, "b edited"))
    local stored = save_drafts(a, base, line_draft("e", 41, "new"))
    eq("b edited", body_of(stored, "d"))
    eq("new", body_of(stored, "e"))
  end)

  it("keeps the later save's edit when both sessions edited one item, and lists it as a conflict", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local base = save_drafts(a, ok_value(load(a)).loaded.doc, line_draft("d", 40, "original"))
    local base_b = ok_value(load(b)).loaded.doc
    save_drafts(b, base_b, line_draft("d", 40, "theirs"))
    local r = ok_value(save(a, base, put(base, line_draft("d", 40, "mine, later"))))
    eq({ { section = "drafts", id = "d" } }, r.conflicts)
    eq("mine, later", body_of(ok_value(load(b)).loaded.doc, "d"))
  end)

  it("writes by tmp and rename: a new inode each save, no .tmp left, an orphan .tmp ignored", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = review_file(common)
    local base = save_drafts(s, ok_value(load(s)).loaded.doc, line_draft("d", 40, "one"))
    local orphan = file .. ".99999.deadbeef.tmp"
    write_bytes(orphan, "half a docu")
    local before = assert(vim.uv.fs_stat(file)).ino
    save_drafts(s, base, line_draft("d", 40, "two"))
    truthy(assert(vim.uv.fs_stat(file)).ino ~= before, "the file was replaced by a rename, not rewritten")
    eq({ orphan }, tmp_files(vim.fs.dirname(file)), "only the orphan .tmp remains")
    eq("two", body_of(ok_value(load(s)).loaded.doc, "d"), "the orphan is never read")
  end)

  it("drops a malformed stored item, reports it through on_dropped and loads the rest", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    save_drafts(s, ok_value(load(s)).loaded.doc, line_draft("good", 40, "kept"))
    local file = review_file(common)
    local raw = decoded(file)
    raw.drafts.bad = { rev = "r", at = 1, deleted = false, value = vim.tbl_extend("force", line_draft("bad", 41, "x"), { commit = "nothex" }) }
    write_bytes(file, vim.json.encode(raw))
    local reader = session(common, "/w/two")
    local loaded = ok_value(load(reader)).loaded
    eq("writable", loaded.kind)
    eq("kept", body_of(loaded.doc, "good"))
    eq(nil, loaded.doc.drafts.bad)
    eq(1, #reader.dropped)
    eq(file, reader.dropped[1].path)
    eq({ { kind = "item", section = "drafts", id = "bad", reason = "commit is not a SHA" } }, reader.dropped[1].dropped)
  end)

  ---Plants a draft the parser drops in the review file, beside what it holds.
  local function plant_bad(file, id)
    local raw = decoded(file)
    raw.drafts[id] = { rev = "r", at = 1, deleted = false, value = vim.tbl_extend("force", line_draft(id, 41, "x"), { commit = "nothex" }) }
    write_bytes(file, vim.json.encode(raw))
  end

  it("FR-100: a draft it cannot read is said once per file, naming the file, before the write that erases it", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    save_drafts(s, ok_value(load(s)).loaded.doc, line_draft("good", 40, "kept"))
    local file = review_file(common)
    plant_bad(file, "bad")
    local reader = session(common, "/w/two")
    local base = ok_value(load(reader)).loaded.doc
    local line = ("lookout: cannot read 1 draft in %s; the next write to that file erases what it cannot read, so copy the file first (:Lookout log says why)"):format(file)
    eq({ line }, reader.lost)
    truthy(decoded(file).drafts.bad, "still on disk when the line is shown")
    ok_value(load(reader))
    save_drafts(reader, base, line_draft("good", 40, "edited"))
    eq(nil, decoded(file).drafts.bad, "erased by the save")
    eq({ line }, reader.lost, "said once, however often the file is read or written")
  end)

  it("FR-100: a draft first found unreadable by the write that erases it is said to be erased; one a lost claim leaves in place is not", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = review_file(common)
    local base = save_drafts(s, ok_value(load(s)).loaded.doc, line_draft("good", 40, "kept"))
    plant_bad(file, "bad")
    save_drafts(s, base, line_draft("good", 40, "edited"))
    local erased = ("lookout: could not read 1 draft in %s; a write to that file just erased what it could not read (:Lookout log says why)"):format(file)
    eq({ erased }, s.lost)

    ok_value(claim(s, { kind = "new", record = record("s1") }))
    plant_bad(file, "bad2")
    eq({ erased }, s.lost, "precondition: the claim read a clean file")
    eq("record_exists", ok_value(claim(s, { kind = "new", record = record("s2") })).kind)
    truthy(decoded(file).drafts.bad2, "a lost claim writes nothing")
    truthy(s.lost[2] and s.lost[2]:find("the next write to that file erases", 1, true), vim.inspect(s.lost))
  end)

  it("a viewed mark it cannot read, and a draft in a newer lookout's file, which is never written, are logged only", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    save_drafts(s, ok_value(load(s)).loaded.doc, line_draft("good", 40, "kept"))
    local file = review_file(common)
    local raw = decoded(file)
    raw.viewed["../up"] = { rev = "r", at = 1, deleted = false, value = {} }
    write_bytes(file, vim.json.encode(raw))
    local reader = session(common, "/w/two")
    ok_value(load(reader))
    eq({ 1, 0 }, { #reader.dropped, #reader.lost })

    raw.schema, raw.viewed = 2, vim.empty_dict()
    write_bytes(file, vim.json.encode(raw))
    plant_bad(file, "bad")
    local later = session(common, "/w/two")
    eq("readonly", ok_value(load(later)).loaded.kind)
    eq({ 1, 0 }, { #later.dropped, #later.lost })
  end)

  it("answers each call's callback exactly once", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local count = 0
    s.store.load(KEY, function()
      count = count + 1
    end)
    local base = review_doc.empty(KEY)
    s.store.save(KEY, base, put(base, file_draft("d")), function()
      count = count + 1
    end)
    vim.wait(100, function()
      return false
    end, 10)
    eq(2, count)
  end)
end)

describe("store lock", function()
  it("a lock file with no holder is locked at once; the lock file is kept after the save", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = review_file(common)
    write_bytes(file .. ".lock", "")
    local base = review_doc.empty(KEY)
    local t0 = now_ms()
    ok_value(save(s, base, put(base, file_draft("d"))))
    truthy(now_ms() - t0 < FREE_MS, "the save waited on a lock nobody held")
    truthy(vim.uv.fs_stat(file .. ".lock"), "the lock file is kept")
  end)

  it("while another descriptor holds the lock a save returns at once, waits 2 s, answers local_failed{op = lock} and writes nothing", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = review_file(common)
    local base = save_drafts(s, review_doc.empty(KEY), line_draft("d", 40, "before"))
    local bytes = read_bytes(file)
    local release = hold(file .. ".lock")
    local answers = {}
    local t0 = now_ms()
    s.store.save(KEY, base, put(base, line_draft("d", 40, "while locked")), function(r)
      answers[#answers + 1] = { r = r, at = now_ms() }
    end)
    truthy(now_ms() - t0 < RETURN_MS, "save blocked the editor while waiting for the lock")
    await(function()
      return answers[1]
    end, LOCK_WAIT_MS + 2000, "the locked save's answer")
    release()
    local answer = answers[1]
    eq(false, answer.r.ok)
    eq("local_failed", answer.r.error.kind)
    eq("lock", answer.r.error.op)
    truthy(answer.r.error.detail:find(file .. ".lock", 1, true), "the detail names the lock file: " .. answer.r.error.detail)
    truthy(answer.at - t0 >= LOCK_WAIT_MS - 50, ("gave up after %.0f ms, before the 2 s wait"):format(answer.at - t0))
    eq(bytes, read_bytes(file), "nothing written")
    vim.wait(100, function()
      return false
    end, 10)
    eq(1, #answers, "answered once")
    eq("after", body_of(save_drafts(s, base, line_draft("d", 40, "after")), "d"), "after release the next save lands")
    truthy(vim.uv.fs_stat(file .. ".lock"), "the lock file still exists")
  end)

  it("while the locks are held a claim, a settle and a commit-prs put each answer local_failed{op = lock} after 2 s of its turn and write nothing", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file, cache = review_file(common), cache_file(common)
    ok_value(claim(s, { kind = "new", record = record("s1") }))
    ok_value(call(function(cb)
      s.store.commit_prs_put(SHA, {}, cb)
    end))
    local bytes, cache_bytes = read_bytes(file), read_bytes(cache)
    local releases = { hold(file .. ".lock"), hold(cache .. ".lock") }
    local answers, t0 = {}, now_ms()
    local function answer(what, lock)
      return function(r)
        answers[what] = { r = r, at = now_ms(), lock = lock }
      end
    end
    s.store.claim_submission(KEY, { kind = "replace", expected_id = "s1", record = record("s2") }, answer("claim", file .. ".lock"))
    s.store.settle_submission(KEY, { kind = "posted", record_id = "s1" }, answer("settle", file .. ".lock"))
    s.store.commit_prs_put(string.rep("b", 40), {}, answer("commit_prs_put", cache .. ".lock"))
    truthy(now_ms() - t0 < RETURN_MS, "a call blocked the editor while waiting for the lock")
    await(function()
      return answers.claim and answers.settle and answers.commit_prs_put
    end, 2 * LOCK_WAIT_MS + 2000, "the three locked answers") -- the settle's turn comes after the claim's
    for _, release in ipairs(releases) do
      release()
    end
    for what, a in pairs(answers) do
      eq(false, a.r.ok, what)
      eq({ "local_failed", "lock" }, { a.r.error.kind, a.r.error.op }, what)
      truthy(a.r.error.detail:find(a.lock, 1, true), what .. " names its lock file: " .. a.r.error.detail)
      truthy(a.at - t0 >= LOCK_WAIT_MS - 50, ("%s gave up after %.0f ms"):format(what, a.at - t0))
    end
    eq(bytes, read_bytes(file), "nothing written to the review file")
    eq(cache_bytes, read_bytes(cache), "nothing written to the cache")
  end)

  it("a claim or settle that raises releases the lock, answers local_failed naming the defect and surfaces it", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local schedule, surfaced = vim.schedule, {}
    vim.schedule = function(fn) -- a defect surfaces on the next tick (async.surface)
      schedule(function()
        local good, raised = pcall(fn)
        surfaced[#surfaced + 1] = not good and tostring(raised) or nil
      end)
    end
    local ran, answers = pcall(function()
      return {
        claim(s, { kind = "bogus", record = record("s1") }),
        settle(s, { kind = "bogus", record_id = "s1" }),
      }
    end)
    vim.wait(1000, function()
      return #surfaced == 2
    end, 5)
    vim.schedule = schedule
    truthy(ran, answers)
    eq(2, #surfaced, vim.inspect(surfaced))
    for i, want in ipairs({ { "store.claim", 'unknown SubmissionClaim kind "bogus"' }, { "store.settle", 'unknown SubmissionSettle kind "bogus"' } }) do
      eq({ false, "local_failed", want[1] }, { answers[i].ok, answers[i].error.kind, answers[i].error.op })
      truthy(answers[i].error.detail:find(want[2], 1, true), answers[i].error.detail)
      truthy(surfaced[i]:find(want[2], 1, true), surfaced[i])
    end
    local base = review_doc.empty(KEY)
    local t0 = now_ms()
    ok_value(save(s, base, put(base, file_draft("d"))))
    truthy(now_ms() - t0 < FREE_MS, ("the next save waited %.0f ms on a lock nobody should hold"):format(now_ms() - t0))
  end)

  ---Runs `fn` with a disk whose every flush takes `ms`; restores the real one even when `fn` raises.
  local function on_slow_disk(ms, fn)
    local fsync = vim.uv.fs_fsync
    vim.uv.fs_fsync = function(fd, cb)
      if not cb then
        vim.uv.sleep(ms)
        return fsync(fd)
      end
      local timer = assert(vim.uv.new_timer())
      timer:start(ms, 0, function()
        timer:close()
        fsync(fd, cb)
      end)
    end
    local good, e = xpcall(fn, debug.traceback)
    vim.uv.fs_fsync = fsync
    if not good then
      error(e, 0)
    end
  end

  ---Starts a save of a draft of `s`; answers a box its Result comes in.
  local function start_save(s, id)
    local base, box = review_doc.empty(KEY), {}
    s.store.save(KEY, base, put(base, file_draft(id)), function(r)
      box.r = r
    end)
    return box
  end

  it("on a slow disk a save returns at once, the editor runs on, and the answer comes once the file is stored", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local FLUSH_MS = 600
    local bound = budget.nfr001(FLUSH_MS)
    on_slow_disk(FLUSH_MS, function()
      local last, gap = now_ms(), 0
      local ticks = assert(vim.uv.new_timer())
      ticks:start(0, 10, vim.schedule_wrap(function()
        gap, last = math.max(gap, now_ms() - last), now_ms()
      end))
      local t0 = now_ms()
      local box = start_save(s, "d")
      local returned = now_ms() - t0
      eq(nil, read_bytes(review_file(common)), "renamed before it was flushed")
      await(function()
        return box.r
      end, 5 * FLUSH_MS + 2000, "the save")
      ticks:close()
      truthy(returned <= bound.return_ms, ("save returned after %.0f ms"):format(returned))
      truthy(gap <= bound.gap_ms, ("the editor stood still for %.0f ms"):format(gap))
      ok_value(box.r)
      eq("body d", body_of(ok_value(load(s)).loaded.doc, "d"))
    end)
  end)

  it("the calls on one file take turns: a load asked for while a save flushes answers what the save stored", function()
    local common = common_dir()
    local s, other = session(common, "/w/one"), session(common, "/w/two")
    on_slow_disk(100, function()
      local first, second = start_save(s, "a"), start_save(other, "b")
      local doc = ok_value(load(s)).loaded.doc
      eq({ "body a", "body b" }, { body_of(doc, "a"), body_of(doc, "b") })
      truthy(ok_value(first.r) and ok_value(second.r), "the load answered before the saves asked for first")
      eq({ {}, {} }, { s.lost, other.lost })
    end)
  end)

  it("frees the lock once the file is written, though something holds the main loop up", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = review_file(common)
    local box = start_save(s, "d")
    local free = vim.wait(5000, function()
      local fd = vim.uv.fs_stat(file) and vim.uv.fs_open(file .. ".lock", "a", 420)
      if not fd then
        return false
      end
      local got = ffi.C.flock(fd, LOCK_EX + 4) == 0
      vim.uv.fs_close(fd)
      return got
    end, 5, true) -- fast events only: what runs while Neovim waits in a prompt
    eq({ true, nil }, { free, box.r })
    await(function()
      return box.r
    end, 5000, "the answer, once the main loop runs")
    ok_value(box.r)
  end)

  it("finish waits for the calls under way and for those their answers make, and says when it ran out of time", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local store = require(MODULE)
    eq(true, store.finish(0), "nothing under way")
    on_slow_disk(150, function()
      local base = review_doc.empty(KEY)
      s.store.save(KEY, base, put(base, file_draft("a")), function(r)
        s.store.save(KEY, r.value.doc, put(r.value.doc, file_draft("b")), function() end)
      end)
      eq(false, store.finish(20))
      eq(true, store.finish(10000))
      local doc = decoded(review_file(common))
      eq({ "body a", "body b" }, { body_of(doc, "a"), body_of(doc, "b") })
    end)
  end)

  it("a save started while the lock is held lands once the holder releases within 2 s", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = review_file(common)
    local release = hold(file .. ".lock")
    vim.defer_fn(release, 300)
    local base = review_doc.empty(KEY)
    local t0 = now_ms()
    local r = ok_value(save(s, base, put(base, file_draft("d", "waited"))))
    truthy(now_ms() - t0 >= 250, "the save did not wait for the holder")
    eq("waited", body_of(r.doc, "d"))
  end)

  it("a SIGKILLed holder in another process frees the lock at once", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local lock = review_file(common) .. ".lock"
    vim.fn.mkdir(vim.fs.dirname(lock), "p")
    local script = vim.fn.tempname() .. ".lua"
    write_bytes(
      script,
      table.concat({
        'local ffi = require("ffi")',
        'ffi.cdef("int flock(int fd, int operation);")',
        "local fd = assert(vim.uv.fs_open(arg[1], 'a', 420))",
        "assert(ffi.C.flock(fd, 2) == 0)",
        'io.stdout:write("held\\n") io.stdout:flush()',
        "vim.uv.sleep(60000)",
      }, "\n")
    )
    local out = ""
    local proc = vim.system({ vim.v.progpath, "--headless", "-l", script, lock }, {
      stdout = function(_, data)
        out = out .. (data or "")
      end,
    })
    await(function()
      return out:find("held", 1, true)
    end, 5000, "the holder process locking")
    proc:kill("sigkill")
    proc:wait()
    local base = review_doc.empty(KEY)
    local t0 = now_ms()
    ok_value(save(s, base, put(base, file_draft("d"))))
    truthy(now_ms() - t0 < FREE_MS, ("the save took %.0f ms after the holder died"):format(now_ms() - t0))
  end)

  it("without LuaJIT ffi every write answers local_failed{op = lock} and loads still work", function()
    local common = common_dir()
    local real_loaded, real_preload = package.loaded.ffi, package.preload.ffi
    package.loaded[MODULE] = nil
    package.loaded.ffi = nil
    package.preload.ffi = function()
      error("no ffi in this Neovim")
    end
    local ok, module = pcall(require, MODULE)
    package.loaded.ffi, package.preload.ffi = real_loaded, real_preload
    package.loaded[MODULE] = nil
    truthy(ok, "the store loads without ffi: " .. tostring(module))
    local s = session(common, "/w/one", module)
    eq("writable", ok_value(load(s)).loaded.kind)
    local base = review_doc.empty(KEY)
    local want = { kind = "local_failed", op = "lock", detail = "this Neovim has no LuaJIT ffi" }
    eq({ ok = false, error = want }, save(s, base, put(base, file_draft("d"))))
    eq({ ok = false, error = want }, claim(s, { kind = "new", record = record("s1") }))
    eq({ ok = false, error = want }, settle(s, { kind = "posted", record_id = "s1" }))
    eq({ ok = false, error = want }, call(function(cb)
      s.store.commit_prs_put(SHA, {}, cb)
    end))
    eq(nil, vim.uv.fs_stat(review_file(common)), "nothing written")
  end)
end)

describe("store read-only files", function()
  it("a file that is not JSON loads readonly{unparseable} empty, and every write answers local_failed naming it and leaves it as it was", function()
    local common = common_dir()
    local file = review_file(common)
    local bytes = "this is not a lookout review file {\n"
    write_bytes(file, bytes)
    local s = session(common, "/w/one")
    eq({ kind = "readonly", doc = review_doc.empty(KEY), reason = "unparseable" }, ok_value(load(s)).loaded)
    local base = review_doc.empty(KEY)
    for what, r in pairs({
      save = save(s, base, put(base, file_draft("d"))),
      claim = claim(s, { kind = "new", record = record("s1") }),
      settle = settle(s, { kind = "rejected", record_id = "s1" }),
    }) do
      eq(false, r.ok, what)
      eq("local_failed", r.error.kind, what)
      truthy(r.error.detail:find(file .. " is not a lookout review file", 1, true), what .. ": " .. r.error.detail)
    end
    eq(bytes, read_bytes(file), "the file is left byte for byte")
  end)

  it("FR-101: a load of a file that is not this review's document announces one line naming it, local_failed{op = store.load}, once until the file changes", function()
    local common = common_dir()
    local file = review_file(common)
    local _, json_error = pcall(vim.json.decode, "{ half")
    write_bytes(file, "{ half")
    local s = session(common, "/w/one")
    local announced = ("lookout: local operation store.load failed: %s is not a lookout review file: not JSON: %s"):format(file, json_error)
    eq("unparseable", ok_value(load(s)).loaded.reason)
    eq({ announced }, s.lost)
    ok_value(load(s))
    eq({ announced }, s.lost, "a reload of the same file says nothing more")

    write_bytes(file, vim.json.encode({ key = KEY }))
    ok_value(load(s))
    eq({ announced, ("lookout: local operation store.load failed: %s is not a lookout review file: no schema"):format(file) }, s.lost, "another cause is announced")

    vim.uv.fs_unlink(file)
    eq("writable", ok_value(load(s)).loaded.kind)
    write_bytes(file, "{ half")
    ok_value(load(s))
    eq(announced, s.lost[3], "unreadable again after a readable load: announced again")
    eq(3, #s.lost)
  end)

  it("a file of a newer schema or no file at all announces nothing on load", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    ok_value(load(s))
    save_drafts(s, review_doc.empty(KEY), file_draft("d"))
    local raw = decoded(review_file(common))
    raw.schema = 2
    write_bytes(review_file(common), vim.json.encode(raw))
    eq("newer_schema", ok_value(load(s)).loaded.reason)
    eq({}, s.lost)
  end)

  it("a file holding another review's key is not this review's file", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    save_drafts(s, review_doc.empty(KEY), file_draft("d"))
    local other = { kind = "pr", n = 8 }
    local raw = read_bytes(review_file(common))
    write_bytes(review_file(common, other), raw)
    eq("unparseable", ok_value(load(s, other)).loaded.reason)
  end)

  it("a write to an unparseable file names why it is not this review's file: the JSON error, the parse refusal or the other key", function()
    local not_json = "{ half a document"
    local _, json_error = pcall(vim.json.decode, not_json)
    local other = { kind = "pr", n = 8 }
    local cases = {
      { what = "not JSON", bytes = not_json, cause = "not JSON: " .. json_error },
      { what = "no schema", bytes = vim.json.encode({ key = KEY }), cause = "no schema" },
      { what = "another key", bytes = vim.json.encode(review_doc.empty(other)), cause = "it holds the review " .. repo.key_string(other) },
    }
    for _, case in ipairs(cases) do
      local common = common_dir()
      local s = session(common, "/w/one")
      local file = review_file(common)
      write_bytes(file, case.bytes)
      local bytes = read_bytes(file)
      eq({ kind = "readonly", doc = review_doc.empty(KEY), reason = "unparseable" }, ok_value(load(s)).loaded, case.what)
      local base = review_doc.empty(KEY)
      local want = ("%s is not a lookout review file: %s"):format(file, case.cause)
      for what, r in pairs({
        save = save(s, base, put(base, file_draft("e"))),
        claim = claim(s, { kind = "new", record = record("s1") }),
        settle = settle(s, { kind = "rejected", record_id = "s1" }),
      }) do
        eq({ ok = false, error = { kind = "local_failed", op = "store." .. what, detail = want } }, r, case.what .. ", " .. what)
      end
      eq(bytes, read_bytes(file), case.what .. ": the file is left byte for byte")
    end
  end)

  it("a file of a newer schema loads readonly{newer_schema} with its drafts, and a save answers local_failed and leaves it as it was", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    save_drafts(s, review_doc.empty(KEY), line_draft("d", 40, "from the future"))
    local file = review_file(common)
    local raw = decoded(file)
    raw.schema = 2
    local bytes = vim.json.encode(raw)
    write_bytes(file, bytes)
    local reader = session(common, "/w/two")
    local loaded = ok_value(load(reader)).loaded
    eq("readonly", loaded.kind)
    eq("newer_schema", loaded.reason)
    eq("from the future", body_of(loaded.doc, "d"))
    local r = save(reader, loaded.doc, put(loaded.doc, file_draft("e")))
    local want = ("%s was written by a newer lookout (schema 2); it is read-only here"):format(file)
    eq({ ok = false, error = { kind = "local_failed", op = "store.save", detail = want } }, r)
    eq(bytes, read_bytes(file), "the file is left byte for byte")
  end)
end)

describe("store write failures", function()
  ---Runs `fn` with `dir` read-only, restoring it after, also when `fn` raised.
  local function read_only(dir, fn)
    assert(vim.uv.fs_chmod(dir, 365)) -- 0555
    local ran, err = pcall(fn)
    assert(vim.uv.fs_chmod(dir, 493)) -- 0755
    if not ran then
      error(err, 0)
    end
  end

  it("a review directory it cannot write to answers local_failed{op = store.save}, leaves the file as it was and no .tmp", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = review_file(common)
    local base = save_drafts(s, review_doc.empty(KEY), line_draft("d", 40, "before"))
    local bytes = read_bytes(file)
    read_only(vim.fs.dirname(file), function()
      local r = save(s, base, put(base, line_draft("d", 40, "after")))
      eq(false, r.ok)
      eq({ "local_failed", "store.save" }, { r.error.kind, r.error.op })
      truthy(r.error.detail:find("EACCES", 1, true), "the detail carries the open error: " .. r.error.detail)
    end)
    eq(bytes, read_bytes(file), "the file is left byte for byte")
    eq({}, tmp_files(vim.fs.dirname(file)), "no .tmp left")
  end)

  it("a failed saved-revs write fails the save after the review file is written; the memory keeps the adopted revs and the next save merges the same document again", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local base_a = save_drafts(a, ok_value(load(a)).loaded.doc, line_draft("d", 40, "original"))
    local base_b = ok_value(load(b)).loaded.doc
    base_a = save_drafts(a, base_a, line_draft("d", 40, "mine"))
    save_drafts(b, base_b, line_draft("d", 40, "theirs"))
    local writer16 = require("lookout.core.sha256").hex("/w/one"):sub(1, 16)
    local saved_dir = ("%s/lookout/saved/%s/%s"):format(common, repo.repo_key(REPO), writer16)
    local saved_file = ("%s/%s.json"):format(saved_dir, repo.key_string(KEY))
    local saved_bytes = read_bytes(saved_file)
    -- the saved-revs file becomes a directory: the write's rename over it fails after the .tmp is written
    assert(os.remove(saved_file))
    vim.fn.mkdir(saved_file .. "/blocker", "p")
    local mine = put(base_a, line_draft("e", 41, "E"))
    local r = save(a, base_a, mine)
    eq(false, r.ok)
    eq({ "local_failed", "store.saved_revs" }, { r.error.kind, r.error.op })
    eq({}, tmp_files(saved_dir), "the failed write's .tmp is removed")
    eq({ LOST_D }, a.lost, "the lost edit is announced though its disk write failed")
    local stored = ok_value(load(b)).loaded.doc
    eq("E", body_of(stored, "e"), "the review file was written before the saved revs")
    eq({ LOST_D }, a.lost, "the memory kept the adopted rev: no second line")
    vim.fn.delete(saved_file, "rf")
    local again = ok_value(save(a, base_a, mine), "the repeated save")
    eq(stored, again.doc, "merging the same document again changes nothing")
    eq({}, again.lost)
    eq({ LOST_D }, a.lost)
    local saved = decoded(saved_file)
    eq(stored.drafts.d.rev, saved.drafts.d, "the adopted winner's rev is on disk now")
    eq(stored.drafts.e.rev, saved.drafts.e, "and the rev this writer saved")
    truthy(read_bytes(saved_file) ~= saved_bytes)
  end)
end)

describe("store lost edits", function()
  ---Writer A saves D ("original"); B loads it; A saves "mine"; B then saves "theirs", the later save.
  local function contested(common)
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local base_a = save_drafts(a, ok_value(load(a)).loaded.doc, line_draft("d", 40, "original"))
    local base_b = ok_value(load(b)).loaded.doc
    base_a = save_drafts(a, base_a, line_draft("d", 40, "mine"))
    save_drafts(b, base_b, line_draft("d", 40, "theirs"))
    return a, b, base_a
  end

  it("a save that finds my item replaced reports it once through on_lost and answers it in lost", function()
    local common = common_dir()
    local a, _, base = contested(common)
    local r = ok_value(save(a, base, put(base, line_draft("e", 41, "E"))))
    eq({ LOST_D }, a.lost)
    eq(1, #r.lost)
    eq({ "drafts", "d", "theirs" }, { r.lost[1].section, r.lost[1].id, r.lost[1].item.value.body })
    eq("theirs", body_of(r.doc, "d"), "the later save's text stays")
    eq("E", body_of(r.doc, "e"))
    ok_value(load(a))
    save_drafts(a, r.doc, line_draft("f", 42, "F"))
    eq({ LOST_D }, a.lost, "no second line from a further load or save")
  end)

  it("a load reports it once, and so does a load after a restart, never twice", function()
    local common = common_dir()
    local a = contested(common)
    local r = ok_value(load(a))
    eq({ LOST_D }, a.lost)
    eq({ { "drafts", "d" } }, vim.tbl_map(function(e)
      return { e.section, e.id }
    end, r.lost))
    ok_value(load(a))
    eq({ LOST_D }, a.lost, "a reload says nothing more")
    local restarted = session(common, "/w/one")
    ok_value(load(restarted))
    eq({}, restarted.lost, "the reported item stays reported across a restart")
  end)

  it("the first load after a restart reports what another session replaced while this one was closed", function()
    local common = common_dir()
    contested(common)
    local restarted = session(common, "/w/one")
    eq("theirs", body_of(ok_value(load(restarted)).loaded.doc, "d"))
    eq({ LOST_D }, restarted.lost)
    ok_value(load(restarted))
    eq({ LOST_D }, restarted.lost, "once")
    local again = session(common, "/w/one")
    ok_value(load(again))
    eq({}, again.lost, "and not after another restart")
  end)

  it("when my save is the later one I am told nothing and the other session is told once on its next load", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local base_a = save_drafts(a, ok_value(load(a)).loaded.doc, line_draft("d", 40, "original"))
    local base_b = ok_value(load(b)).loaded.doc
    save_drafts(b, base_b, line_draft("d", 40, "theirs"))
    save_drafts(a, base_a, line_draft("d", 40, "mine, later"))
    eq({}, a.lost)
    ok_value(load(b))
    eq({ "lookout: your draft at src/a.lua:40 was replaced by a later save in another session" }, b.lost)
    ok_value(load(b))
    eq(1, #b.lost)
  end)

  it("NFR-023: announces a saved-revs file with drops once through on_lost, naming it and what is weakened", function()
    local common = common_dir()
    local a = session(common, "/w/one")
    save_drafts(a, review_doc.empty(KEY), line_draft("d", 40, "mine"))
    local writer16 = require("lookout.core.sha256").hex("/w/one"):sub(1, 16)
    local path = ("%s/lookout/saved/%s/%s/%s.json"):format(common, repo.repo_key(REPO), writer16, repo.key_string(KEY))
    local line = ("lookout: local operation store.saved_revs failed: %s is unreadable in part, so an edit another session made while this one was closed may not be named as lost"):format(path)

    write_bytes(path, "not json")
    local whole = session(common, "/w/one")
    ok_value(load(whole))
    eq({ line }, whole.lost)
    ok_value(load(whole))
    eq({ line }, whole.lost, "once: the next load reads the revs it kept")
    local again = session(common, "/w/one")
    ok_value(load(again))
    eq({}, again.lost, "the load rewrote the file whole: nothing to announce after the next restart")
  end)

  it("keeps a writer's saved revs in <common>/lookout/saved/<repo key>/<writer hash>/, and reports a corrupt one through on_dropped", function()
    local common = common_dir()
    local a = session(common, "/w/one")
    local doc = save_drafts(a, review_doc.empty(KEY), line_draft("d", 40, "mine"))
    local writer16 = require("lookout.core.sha256").hex("/w/one"):sub(1, 16)
    local path = ("%s/lookout/saved/%s/%s/%s.json"):format(common, repo.repo_key(REPO), writer16, repo.key_string(KEY))
    eq(doc.drafts.d.rev, decoded(path).drafts.d)
    eq({}, vim.fn.glob(common .. "/lookout/reviews/**/*.saved*", false, true), "nothing beside the review file")
    write_bytes(path, "not json")
    local restarted = session(common, "/w/one")
    eq("writable", ok_value(load(restarted)).loaded.kind)
    eq(1, #restarted.dropped, "what parse_saved dropped (tests/core/store_parse_spec.lua), given once")
    eq(path, restarted.dropped[1].path)
    eq(nil, decoded(path).drafts.d, "the load wrote what it kept, a whole file without the lost revs")
    local again = session(common, "/w/one")
    ok_value(load(again))
    eq({}, again.dropped, "nothing dropped after the next restart")
  end)

  it("an edit another session made after loading my save is no lost edit", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    save_drafts(a, ok_value(load(a)).loaded.doc, line_draft("d", 40, "mine"))
    save_drafts(b, ok_value(load(b)).loaded.doc, line_draft("d", 40, "edited after seeing mine"))
    ok_value(load(a))
    eq({}, a.lost)
  end)
end)

describe("store submissions", function()
  it("a new claim on a file with no live record wins and is written; the answer is the fresh document", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local out = ok_value(claim(s, { kind = "new", record = record("s1") }))
    eq("claimed", out.kind)
    eq(false, out.doc.submissions.s1.deleted)
    eq(false, decoded(review_file(common)).submissions.s1.deleted)
  end)

  it("claims evaluate on the fresh file: a second session's new claim meets the live record and writes nothing", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    ok_value(load(b))
    ok_value(claim(a, { kind = "new", record = record("s1") }))
    local bytes = read_bytes(review_file(common))
    local out = ok_value(claim(b, { kind = "new", record = record("s2") }))
    eq("record_exists", out.kind)
    eq("s1", out.existing.id)
    eq(bytes, read_bytes(review_file(common)), "a lost claim writes nothing")
  end)

  it("a replace claim wins over its expected record and loses over any other", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    ok_value(claim(s, { kind = "new", record = record("s1") }))
    local won = ok_value(claim(s, { kind = "replace", expected_id = "s1", record = record("s2") }))
    eq("claimed", won.kind)
    eq(true, won.doc.submissions.s1.deleted)
    eq(false, won.doc.submissions.s2.deleted)
    local bytes = read_bytes(review_file(common))
    local lost = ok_value(claim(s, { kind = "replace", expected_id = "s1", record = record("s3") }))
    eq("record_changed", lost.kind)
    eq("s2", lost.existing.id)
    eq(bytes, read_bytes(review_file(common)))
  end)

  it("a claim whose sent drafts another session edited answers drafts_changed and writes nothing", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local doc = save_drafts(a, review_doc.empty(KEY), line_draft("d", 40, "sent"))
    local sent_rev = doc.drafts.d.rev
    save_drafts(b, ok_value(load(b)).loaded.doc, line_draft("d", 40, "edited elsewhere"))
    local bytes = read_bytes(review_file(common))
    local out = ok_value(claim(a, { kind = "new", record = record("s1", { d = sent_rev }) }))
    eq("drafts_changed", out.kind)
    eq(bytes, read_bytes(review_file(common)))
  end)

  it("a posted settle tombstones the record and the drafts still at their sent revs; one edited since stays", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local doc = save_drafts(a, review_doc.empty(KEY), line_draft("d1", 40, "one"), line_draft("d2", 41, "two"))
    local sent = { d1 = doc.drafts.d1.rev, d2 = doc.drafts.d2.rev }
    ok_value(claim(a, { kind = "new", record = record("s1", sent) }))
    save_drafts(b, ok_value(load(b)).loaded.doc, line_draft("d2", 41, "edited during the send"))
    local out = ok_value(settle(a, { kind = "posted", record_id = "s1" }))
    eq(true, out.doc.submissions.s1.deleted)
    eq(true, out.doc.drafts.d1.deleted)
    eq("edited during the send", body_of(out.doc, "d2"))
    eq(out.doc, ok_value(load(b)).loaded.doc, "written")
  end)

  it("a rejected settle tombstones only the record; settling a record no longer live writes nothing", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local doc = save_drafts(s, review_doc.empty(KEY), line_draft("d", 40, "kept"))
    ok_value(claim(s, { kind = "new", record = record("s1", { d = doc.drafts.d.rev }) }))
    local out = ok_value(settle(s, { kind = "rejected", record_id = "s1" }))
    eq(true, out.doc.submissions.s1.deleted)
    eq("kept", body_of(out.doc, "d"))
    local bytes = read_bytes(review_file(common))
    local file = review_file(common)
    local ino = assert(vim.uv.fs_stat(file)).ino
    local again = ok_value(settle(s, { kind = "posted", record_id = "s1" }))
    eq(out.doc, again.doc)
    eq(bytes, read_bytes(file))
    eq(ino, assert(vim.uv.fs_stat(file)).ino, "no write")
  end)
end)

describe("store commit-prs cache", function()
  local PR = { number = 3, title = "Fix it", author = { kind = "user", login = "octo" }, base_ref = "main", state = { kind = "merged", at = 99 } }
  local OTHER = string.rep("b", 40)

  local function get(s, sha)
    return call(function(cb)
      s.store.commit_prs_get(sha, cb)
    end)
  end

  local function put_prs(s, sha, prs)
    return call(function(cb)
      s.store.commit_prs_put(sha, prs, cb)
    end)
  end

  it("answers nil for a commit never looked up, and what was put after a put, a looked-up empty list included", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    eq({ ok = true }, get(s, SHA))
    eq({ ok = true }, put_prs(s, SHA, { PR }))
    eq({ PR }, ok_value(get(s, SHA)))
    ok_value(put_prs(s, OTHER, {}))
    eq({}, ok_value(get(s, OTHER)))
    eq(1, decoded(cache_file(common)).schema)
  end)

  it("merges two sessions' puts as a union, each commit's lists joined by PR number with the newer answer winning", function()
    local common = common_dir()
    local a, b = session(common, "/w/one"), session(common, "/w/two")
    local backport = { number = 8, title = "Backport", author = { kind = "user", login = "octo" }, base_ref = "release/1.x", state = { kind = "open" } }
    local merged = vim.tbl_extend("force", backport, { state = { kind = "merged", at = 120 } })
    ok_value(put_prs(a, SHA, { backport }))
    ok_value(put_prs(b, OTHER, { PR }))
    ok_value(put_prs(b, SHA, { PR, merged }))
    eq({ merged, PR }, ok_value(get(a, SHA)))
    eq({ PR }, ok_value(get(a, OTHER)))
  end)

  it("a put that changes nothing writes nothing", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    ok_value(put_prs(s, SHA, { PR }))
    local ino = assert(vim.uv.fs_stat(cache_file(common))).ino
    ok_value(put_prs(s, SHA, { PR }))
    ok_value(put_prs(s, SHA, {}))
    eq({ PR }, ok_value(get(s, SHA)))
    eq(ino, assert(vim.uv.fs_stat(cache_file(common))).ino)
  end)

  it("an unreadable cache answers local_failed and is never overwritten", function()
    local common = common_dir()
    local s = session(common, "/w/one")
    local file = cache_file(common)
    write_bytes(file, "garbage")
    local _, json_error = pcall(vim.json.decode, "garbage")
    local want = ("%s is not a lookout commit-prs file: not JSON: %s"):format(file, json_error)
    eq({ ok = false, error = { kind = "local_failed", op = "commit_prs.get", detail = want } }, get(s, SHA))
    eq({ ok = false, error = { kind = "local_failed", op = "commit_prs.put", detail = want } }, put_prs(s, SHA, { PR }))
    eq("garbage", read_bytes(file))
    write_bytes(file, vim.json.encode({ schema = 2, entries = {} }))
    want = ("%s is not a lookout commit-prs file: schema is not 1"):format(file)
    eq({ ok = false, error = { kind = "local_failed", op = "commit_prs.get", detail = want } }, get(s, SHA), "the parser's refusal")
  end)
end)
