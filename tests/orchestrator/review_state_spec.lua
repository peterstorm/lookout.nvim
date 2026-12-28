-- orchestrator/review_state (AD-24): one review tab's document and threads. The only caller of a store's
-- load, save, claim_submission and settle_submission for review documents; its operations queue, one at a
-- time per tab, against one merge base (the document last loaded, saved, or answered by a claim or settle);
-- each operation runs to its end whatever the tab does (AS-025), and a stale or closed tab fans nothing out.
--
-- Driven through ReviewState.new over an in-memory StorePort whose documents come from the pure core
-- (review_doc, store_merge), so its answers are what a store would answer; answers can be held to model a
-- late store. The last group runs two ReviewStates over two real shell/store writers in one common
-- directory: one key, two sessions, the file merged.

local review_doc = require("lookout.core.review_doc")
local store_merge = require("lookout.core.store_merge")

local MODULE = "lookout.orchestrator.review_state"
local KEY = { kind = "pr", n = 7 }
local SHA = string.rep("a", 40)
local FINGERPRINT = string.rep("f", 64)
local NOW = 1000000
local FILE = "/common/lookout/reviews/github.com_lookout_demo/pr-7.json"

local results = require("support.results")
local ok, err = results.ok, results.err

-- Values ----------------------------------------------------------------------------------------------------------

local function draft(id, body)
  return { kind = "file", id = id, path = "src/a.lua", side = "RIGHT", commit = SHA, body = body or ("body " .. id) }
end

local function viewed(path)
  return { path = path, blob = SHA }
end

local function note(id)
  return { kind = "file", id = id, path = "src/a.lua", rev = { kind = "worktree" }, body = "note " .. id }
end

local function refused(id)
  return { id = id, text = "my reply", reason = "rate limited" }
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
    inline_count = vim.tbl_count(draft_revs or {}),
    draft_revs = draft_revs or {},
    fingerprint = FINGERPRINT,
    started_at = 1000,
    settle_until = 1061,
  }
end

local function put_draft(id, body)
  return { kind = "put_draft", draft = draft(id, body) }
end

---The live value of section[id], or nil.
local function live(doc, section, id)
  local item = doc[section][id]
  return item and not item.deleted and item.value or nil
end

-- An in-memory store --------------------------------------------------------------------------------------------

---A StorePort over one review document held in memory, answering what shell/store would: save merges
---base, mine and the stored document through store_merge; claims and settles run review_doc on it; on a
---`readonly` file (its reason) each write answers local_failed naming FILE and stores nothing. Every call
---is recorded. `hold = true` keeps answers until `land()`; `fail[method]` answers that error once.
local function fake_store()
  local f = { disk = nil, readonly = nil, calls = {}, held = {}, hold = false, fail = {}, other_revs = 0 }

  local function stored()
    return f.disk or review_doc.empty(KEY)
  end

  local function answer(cb, r)
    if f.hold then
      f.held[#f.held + 1] = function()
        cb(r)
      end
    else
      cb(r)
    end
  end

  local READONLY = {
    unparseable = FILE .. " is not a lookout review file: not JSON",
    newer_schema = FILE .. " was written by a newer lookout (schema 2); it is read-only here",
  }

  ---The error `method` fails with once, if one is set; else shell/store's refusal of a write (`op`) to a
  ---readonly file.
  local function failure(method, op)
    local e = f.fail[method]
    f.fail[method] = nil
    if not e and op and f.readonly then
      e = { kind = "local_failed", op = op, detail = READONLY[f.readonly] }
    end
    return e
  end

  local function stamp()
    f.other_revs = f.other_revs + 1
    return { now = NOW, rev_ids = { ("store-%d"):format(f.other_revs) } }
  end

  function f.load(key, cb)
    f.calls[#f.calls + 1] = { method = "load", key = key }
    local e = failure("load")
    if e then
      return answer(cb, err(e))
    end
    local doc = vim.deepcopy(stored())
    local loaded = f.readonly and { kind = "readonly", doc = doc, reason = f.readonly } or { kind = "writable", doc = doc }
    answer(cb, ok({ loaded = loaded, lost = {} }))
  end

  function f.save(key, base, mine, cb)
    f.calls[#f.calls + 1] = { method = "save", key = key, base = vim.deepcopy(base), mine = vim.deepcopy(mine) }
    local e = failure("save", "store.save")
    if e then
      return answer(cb, err(e))
    end
    local merged = store_merge.merge(base, mine, stored(), NOW)
    f.calls[#f.calls].conflicts = merged.conflicts
    f.disk = merged.doc
    answer(cb, ok({ doc = vim.deepcopy(merged.doc), conflicts = merged.conflicts, lost = {} }))
  end

  function f.claim_submission(key, c, cb)
    f.calls[#f.calls + 1] = { method = "claim_submission", key = key, claim = c }
    local e = failure("claim_submission", "store.claim")
    if e then
      return answer(cb, err(e))
    end
    local outcome = review_doc.claim(stored(), c, stamp())
    if outcome.kind == "claimed" then
      f.disk = outcome.doc
    end
    answer(cb, ok(vim.deepcopy(outcome)))
  end

  function f.settle_submission(key, s, cb)
    f.calls[#f.calls + 1] = { method = "settle_submission", key = key, settle = s }
    local e = failure("settle_submission", "store.settle")
    if e then
      return answer(cb, err(e))
    end
    f.disk = review_doc.settle(stored(), s, stamp())
    answer(cb, ok({ doc = vim.deepcopy(f.disk) }))
  end

  ---Another session's save of `changes` straight into the stored document.
  function f.other(changes)
    local rev_ids = {}
    for i = 1, #changes do
      f.other_revs = f.other_revs + 1
      rev_ids[i] = ("other-%d"):format(f.other_revs)
    end
    f.disk = review_doc.apply(stored(), changes, { now = NOW, rev_ids = rev_ids })
  end

  ---Answers the oldest held call.
  function f.land()
    local next = table.remove(f.held, 1)
    assert(next, "no store answer is held")
    next()
  end

  ---The recorded calls of `method`.
  function f.of(method)
    return vim.tbl_filter(function(c)
      return c.method == method
    end, f.calls)
  end

  return f
end

-- A tab -------------------------------------------------------------------------------------------------------------

---A ReviewState over `store`, with a token the test controls, counting rev ids, and a subscriber that
---records every fan-out.
local function tab(store)
  local t = { store = store, current = true, seen = {}, rev_ids = 0 }
  t.state = require(MODULE).new(KEY, {
    store = store,
    rev_id = function()
      t.rev_ids = t.rev_ids + 1
      return ("tab-%d"):format(t.rev_ids)
    end,
    now = function()
      return NOW
    end,
  }, function()
    return t.current
  end)
  t.unsubscribe = t.state:subscribe(function(doc, why)
    t.seen[#t.seen + 1] = { doc = doc, why = why }
  end)
  return t
end

---Calls `method` on the tab's state and answers what its callback got (nil: not answered yet).
local function call(t, method, ...)
  local box = {}
  local args = { ... }
  args[#args + 1] = function(r)
    assert(box.answered == nil, method .. " answered twice")
    box.answered, box.r = true, r
  end
  t.state[method](t.state, unpack(args))
  return box
end

---Calls `method` and answers its Result, failing when it did not answer synchronously.
local function now(t, method, ...)
  local box = call(t, method, ...)
  truthy(box.answered, method .. " did not answer")
  return box.r
end

local function value(r)
  if not r.ok then
    error("expected success, got " .. vim.inspect(r.error), 2)
  end
  return r.value
end

local function whys(t)
  return vim.tbl_map(function(s)
    return s.why
  end, t.seen)
end

local function loaded_tab(store)
  local t = tab(store or fake_store())
  value(now(t, "load"))
  return t
end

---Runs fn and the loop until what it scheduled ran; answers every error raised on a later tick, the way a
---defect surfaces (async.surface), and raises what fn itself raises.
---@param fn fun()
---@return string[]
local function surfaced_by(fn)
  local original, surfaced, drained = vim.schedule, {}, false
  vim.schedule = function(cb)
    original(function()
      local good, e = pcall(cb)
      if not good then
        surfaced[#surfaced + 1] = tostring(e)
      end
    end)
  end
  local good, e = xpcall(fn, debug.traceback)
  vim.schedule(function()
    vim.schedule(function() -- after what the first tick scheduled
      drained = true
    end)
  end)
  local waited = pcall(await, function()
    return drained
  end)
  vim.schedule = original
  if not good then
    error(e, 0)
  end
  truthy(waited, "the scheduled work did not run")
  return surfaced
end

---Fails unless surfaced is one error naming defect, with a traceback.
---@param surfaced string[]
---@param defect string
local function surfaced_once(surfaced, defect)
  eq(1, #surfaced, vim.inspect(surfaced))
  truthy(surfaced[1]:find(defect, 1, true), surfaced[1])
  truthy(surfaced[1]:find("stack traceback", 1, true), surfaced[1])
end

-- Load ----------------------------------------------------------------------------------------------------------

describe("ReviewState: load", function()
  it("answers the stored Loaded, holds it, and fans it out as loaded", function()
    local store = fake_store()
    store.other({ put_draft("d1") })
    local t = tab(store)
    eq(nil, t.state:loaded())
    local loaded = value(now(t, "load"))
    eq("writable", loaded.kind)
    eq(draft("d1"), live(loaded.doc, "drafts", "d1"))
    eq(loaded, t.state:loaded())
    eq({ "loaded" }, whys(t))
    eq(loaded.doc, t.seen[1].doc)
    eq({ { method = "load", key = KEY } }, store.calls)
  end)

  it("answers the store's failure itself, holds nothing and fans nothing out (a saved-revs file the store cannot write or read)", function()
    local store = fake_store()
    local failure = { kind = "local_failed", op = "store.saved_revs", detail = "/c/lookout/saved/x.json: EACCES" }
    store.fail.load = failure
    local t = tab(store)
    eq(err(failure), now(t, "load"))
    eq(nil, t.state:loaded())
    eq({}, t.seen)
  end)

  it("holds a readonly document with its reason", function()
    local store = fake_store()
    store.readonly = "newer_schema"
    local t = tab(store)
    local loaded = value(now(t, "load"))
    eq({ kind = "readonly", doc = review_doc.empty(KEY), reason = "newer_schema" }, loaded)
    eq(loaded, t.state:loaded())
  end)
end)

-- Apply --------------------------------------------------------------------------------------------------------

describe("ReviewState: apply", function()
  it("applies through review_doc with the ports' clock and one fresh rev id per change, then saves against the loaded base", function()
    local t = loaded_tab()
    local base = t.state:loaded().doc
    local doc = value(now(t, "apply", { put_draft("d1"), { kind = "put_viewed", viewed = viewed("src/a.lua") } }))
    local saves = t.store.of("save")
    eq(1, #saves)
    eq(KEY, saves[1].key)
    eq(base, saves[1].base)
    eq(review_doc.apply(base, { put_draft("d1"), { kind = "put_viewed", viewed = viewed("src/a.lua") } }, { now = NOW, rev_ids = { "tab-1", "tab-2" } }), saves[1].mine)
    eq("tab-1", doc.drafts.d1.rev)
    eq("tab-2", doc.viewed["src/a.lua"].rev)
    eq(NOW, doc.drafts.d1.at)
  end)

  it("adopts the saved document, fans it out as saved when another session's changes came with it, and answers it", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.other({ put_draft("theirs") }) -- another session's save, merged in by this one
    local doc = value(now(t, "apply", { put_draft("mine") }))
    eq(store.disk, doc)
    eq(draft("theirs"), live(doc, "drafts", "theirs"))
    eq(draft("mine"), live(doc, "drafts", "mine"))
    eq({ kind = "writable", doc = doc }, t.state:loaded())
    eq({ "loaded", "edited", "saved" }, whys(t))
    eq(doc, t.seen[3].doc)
    value(now(t, "apply", { put_draft("alone") }))
    eq({ "loaded", "edited", "saved", "edited" }, whys(t), "a save that stored what the tab shows is no news")
  end)

  it("holds and fans out an edit at once, though the store has not answered: a key pressed next acts on it", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    local a = call(t, "apply", { put_draft("d1", "one") })
    local b = call(t, "apply", { put_draft("d1", "two"), put_draft("d2") })
    eq({ nil, nil }, { a.answered, b.answered })
    eq({ draft("d1", "two"), draft("d2") }, { live(t.state:loaded().doc, "drafts", "d1"), live(t.state:loaded().doc, "drafts", "d2") })
    eq({ "loaded", "edited", "edited" }, whys(t))
    eq(t.state:loaded().doc, t.seen[3].doc)
  end)

  it("an edit made over one still being saved is stored after it, as an edit that knew it", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    local a = call(t, "apply", { put_draft("d1", "one") })
    local first = t.state:loaded().doc.drafts.d1.rev
    local b = call(t, "apply", { put_draft("d1", "two") })
    store.land()
    truthy(a.answered)
    eq(draft("d1", "one"), live(store.of("save")[2].base, "drafts", "d1"))
    eq(draft("d1", "two"), live(t.state:loaded().doc, "drafts", "d1"), "the first save's answer took the later edit off the screen")
    store.land()
    truthy(value(b.r))
    eq(draft("d1", "two"), live(store.disk, "drafts", "d1"))
    eq({}, store.of("save")[2].conflicts)
    eq({}, store_merge.lost({ drafts = { d1 = first } }, store.disk))
  end)

  it("a save sends every edit made by its turn, and one whose edits are stored already asks the store for nothing", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    local reload = call(t, "reload")
    local a = call(t, "apply", { put_draft("d1") })
    local b = call(t, "apply", { put_draft("d2") })
    store.land()
    store.land()
    truthy(reload.answered and value(a.r) and value(b.r))
    eq(1, #store.of("save"))
    eq({ draft("d1"), draft("d2") }, { live(store.disk, "drafts", "d1"), live(store.disk, "drafts", "d2") })
  end)

  it("saves each apply against the document the previous save answered: one merge base per tab", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.other({ put_draft("theirs") })
    local first = value(now(t, "apply", { put_draft("d1") }))
    value(now(t, "apply", { put_draft("d2") }))
    local saves = store.of("save")
    eq(first, saves[2].base)
    eq(draft("theirs"), live(saves[2].mine, "drafts", "theirs"))
  end)

  it("queues store operations one at a time: a second apply waits for the first save's answer and builds on it", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    local a = call(t, "apply", { put_draft("d1") })
    local b = call(t, "apply", { put_draft("d2") })
    eq(1, #store.of("save"), "the second save starts before the first answered")
    store.land()
    truthy(a.answered)
    eq(nil, b.answered)
    local saves = store.of("save")
    eq(2, #saves)
    eq({ draft("d1"), nil }, { live(saves[2].base, "drafts", "d1"), live(saves[2].base, "drafts", "d2") })
    eq(draft("d1"), live(saves[2].mine, "drafts", "d1"))
    store.land()
    local doc = value(b.r)
    eq(draft("d1"), live(doc, "drafts", "d1"))
    eq(draft("d2"), live(doc, "drafts", "d2"))
  end)

  it("queues behind a load: an apply called before the load answers runs on the loaded document", function()
    local store = fake_store()
    store.other({ put_draft("theirs") })
    store.hold = true
    local t = tab(store)
    local l = call(t, "load")
    local a = call(t, "apply", { put_draft("mine") })
    eq(0, #store.of("save"))
    store.land()
    truthy(l.answered)
    store.land()
    local doc = value(a.r)
    eq(draft("theirs"), live(doc, "drafts", "theirs"))
    eq(draft("mine"), live(doc, "drafts", "mine"))
  end)

  it("a failed save keeps the applied document in memory, fans it out, answers the failure, and the next apply saves it again", function()
    local store = fake_store()
    local t = loaded_tab(store)
    local base = t.state:loaded().doc
    local lock = { kind = "local_failed", op = "lock", detail = "/c/7.json.lock is held by another session" }
    store.fail.save = lock
    eq(err(lock), now(t, "apply", { put_draft("d1") }))
    eq(draft("d1"), live(t.state:loaded().doc, "drafts", "d1"))
    eq({ "loaded", "edited" }, whys(t))
    eq(t.state:loaded().doc, t.seen[2].doc)
    eq(nil, store.disk)
    local doc = value(now(t, "apply", { put_draft("d2") }))
    eq(base, store.of("save")[2].base, "the base moves only with a stored document")
    eq(draft("d1"), live(doc, "drafts", "d1"))
    eq(draft("d1"), live(store.disk, "drafts", "d1"))
    eq(draft("d2"), live(store.disk, "drafts", "d2"))
  end)

  it("FR-101: on a readonly document answers the store's local_failed naming the file and the reason, stores nothing, and shows the edit in memory", function()
    for reason, why in pairs({ newer_schema = "a newer lookout", unparseable = "not a lookout review file" }) do
      local store = fake_store()
      store.readonly = reason
      local t = loaded_tab(store)
      local r = now(t, "apply", { put_draft("d1") })
      eq(false, r.ok)
      eq("local_failed", r.error.kind)
      eq("store.save", r.error.op)
      truthy(r.error.detail:find(FILE, 1, true), r.error.detail)
      truthy(r.error.detail:find(why, 1, true), r.error.detail)
      eq(nil, store.disk, "nothing stored")
      local held = t.state:loaded()
      eq("readonly", held.kind)
      eq(reason, held.reason)
      eq(draft("d1"), live(held.doc, "drafts", "d1"))
      eq({ "loaded", "edited" }, whys(t))
    end
  end)

  it("before any load answers local_failed and calls no store", function()
    local store = fake_store()
    local t = tab(store)
    local r = now(t, "apply", { put_draft("d1") })
    eq(false, r.ok)
    eq("local_failed", r.error.kind)
    truthy(r.error.detail:find("not loaded", 1, true), r.error.detail)
    eq({}, store.calls)
  end)
end)

-- Reload ----------------------------------------------------------------------------------------------------------

describe("ReviewState: reload", function()
  it("re-reads the store, adopts another session's document and fans it out as reloaded", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.other({ put_draft("theirs") })
    local loaded = value(now(t, "reload"))
    eq(draft("theirs"), live(loaded.doc, "drafts", "theirs"))
    eq(loaded, t.state:loaded())
    eq({ "loaded", "reloaded" }, whys(t))
    eq(2, #store.of("load"))
    value(now(t, "apply", { put_draft("mine") }))
    eq(loaded.doc, store.of("save")[1].base, "the reloaded document is the next save's base")
  end)

  it("keeps edits a failed save left unsaved, laid over the reloaded document, and the next save stores them", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.fail.save = { kind = "local_failed", op = "lock", detail = "held" }
    now(t, "apply", { put_draft("mine") })
    store.other({ put_draft("theirs") })
    local loaded = value(now(t, "reload"))
    eq(draft("mine"), live(loaded.doc, "drafts", "mine"))
    eq(draft("theirs"), live(loaded.doc, "drafts", "theirs"))
    value(now(t, "apply", {}))
    eq(draft("mine"), live(store.disk, "drafts", "mine"))
    eq(draft("theirs"), live(store.disk, "drafts", "theirs"))
  end)

  it("answers the store's failure and keeps the document it held", function()
    local store = fake_store()
    local t = loaded_tab(store)
    local held = t.state:loaded()
    local failure = { kind = "local_failed", op = "store.read", detail = "EIO" }
    store.fail.load = failure
    eq(err(failure), now(t, "reload"))
    eq(held, t.state:loaded())
    eq({ "loaded" }, whys(t))
  end)
end)

-- Unsaved edits laid over a fresh document ----------------------------------------------------------------------

describe("ReviewState: a reload, claim or settle over edits a failed save left unsaved", function()
  local LOCK = { kind = "local_failed", op = "lock", detail = "held" }

  ---Each operation that adopts a fresh document, as `{ method, arg }`.
  local ADOPTERS = {
    { "reload" },
    { "claim_submission", { kind = "new", record = record("rec1") } },
    { "settle_submission", { kind = "rejected", record_id = "rec1" } },
  }

  for _, op in ipairs(ADOPTERS) do
    it(("%s keeps the unsaved edits laid over the fresh document, and the next save stores them over it"):format(op[1]), function()
      local store = fake_store()
      local t = loaded_tab(store)
      if op[1] == "settle_submission" then
        value(now(t, "claim_submission", { kind = "new", record = record("rec1") }))
      end
      store.fail.save = LOCK
      eq(err(LOCK), now(t, "apply", { put_draft("mine") }))
      store.other({ put_draft("theirs") })
      value(now(t, op[1], op[2]))
      local held = t.state:loaded().doc
      eq(draft("mine"), live(held, "drafts", "mine"))
      eq(draft("theirs"), live(held, "drafts", "theirs"))
      eq(held, t.seen[#t.seen].doc)
      value(now(t, "apply", {}))
      local save = store.of("save")[#store.of("save")]
      eq({}, save.conflicts)
      eq(draft("mine"), live(store.disk, "drafts", "mine"))
      eq(draft("theirs"), live(store.disk, "drafts", "theirs"))
    end)

    it(("%s over another session's edit of an unsaved item keeps mine shown, and the save that stores mine reports the conflict and replaces theirs blind, so that session is told it lost the edit"):format(op[1]), function()
      local store = fake_store()
      local t = loaded_tab(store)
      if op[1] == "settle_submission" then
        value(now(t, "claim_submission", { kind = "new", record = record("rec1") }))
      end
      value(now(t, "apply", { put_draft("d1", "first") }))
      store.fail.save = LOCK
      eq(err(LOCK), now(t, "apply", { put_draft("d1", "mine") }))
      store.other({ put_draft("d1", "theirs"), put_draft("t1") })
      local their_rev = store.disk.drafts.d1.rev
      value(now(t, op[1], op[2]))
      eq(draft("d1", "mine"), live(t.state:loaded().doc, "drafts", "d1"))
      eq(draft("t1"), live(t.state:loaded().doc, "drafts", "t1"))
      value(now(t, "apply", {}))
      local save = store.of("save")[3] -- after the first and the failed one: a claim's own, else the next edit's
      eq({ { section = "drafts", id = "d1" } }, save.conflicts)
      eq(draft("d1", "mine"), live(store.disk, "drafts", "d1"))
      eq(draft("t1"), live(store.disk, "drafts", "t1"))
      eq(
        { { section = "drafts", id = "d1", item = store.disk.drafts.d1 } },
        store_merge.lost({ drafts = { d1 = their_rev } }, store.disk),
        "the other session's lost check does not name the draft it lost"
      )
    end)
  end

  it("a claim over them stores them first, and answers why it cannot, asking the store for no claim", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.fail.save = LOCK
    eq(err(LOCK), now(t, "apply", { put_draft("mine") }))
    store.fail.save = LOCK
    eq(err(LOCK), now(t, "claim_submission", { kind = "new", record = record("rec1") }))
    eq({}, store.of("claim_submission"))
    eq(draft("mine"), live(t.state:loaded().doc, "drafts", "mine"))
    eq("claimed", value(now(t, "claim_submission", { kind = "new", record = record("rec1") })).kind)
    eq(draft("mine"), live(store.disk, "drafts", "mine"))
  end)

  it("an edit made on the shown document after the conflict still saves as that conflict, and a second reload keeps it", function()
    local store = fake_store()
    local t = loaded_tab(store)
    value(now(t, "apply", { put_draft("d1", "first") }))
    store.fail.save = LOCK
    now(t, "apply", { put_draft("d1", "mine") })
    store.other({ put_draft("d1", "theirs") })
    local their_rev = store.disk.drafts.d1.rev
    value(now(t, "reload"))
    store.fail.save = LOCK
    now(t, "apply", { put_draft("d1", "mine again") })
    value(now(t, "reload"))
    eq(draft("d1", "mine again"), live(t.state:loaded().doc, "drafts", "d1"))
    value(now(t, "apply", {}))
    eq({ { section = "drafts", id = "d1" } }, store.of("save")[#store.of("save")].conflicts)
    eq(1, #store_merge.lost({ drafts = { d1 = their_rev } }, store.disk))
  end)
end)

-- Claims and settles ------------------------------------------------------------------------------------------------

describe("ReviewState: claim_submission and settle_submission", function()
  it("a won claim answers the store's outcome and adopts its document as the next base", function()
    local store = fake_store()
    local t = loaded_tab(store)
    local d = value(now(t, "apply", { put_draft("d1") }))
    local c = { kind = "new", record = record("rec1", { d1 = d.drafts.d1.rev }) }
    local outcome = value(now(t, "claim_submission", c))
    eq("claimed", outcome.kind)
    eq({ method = "claim_submission", key = KEY, claim = c }, store.calls[#store.calls])
    eq(outcome.doc, t.state:loaded().doc)
    eq(record("rec1", { d1 = d.drafts.d1.rev }), live(t.state:loaded().doc, "submissions", "rec1"))
    eq({ "loaded", "edited", "saved" }, whys(t))
    value(now(t, "apply", { put_draft("d2") }))
    eq(outcome.doc, store.of("save")[2].base)
  end)

  it("a lost claim answers record_exists and still adopts the fresh document the store answered", function()
    local store = fake_store()
    local t = loaded_tab(store)
    local other = loaded_tab(store)
    value(now(other, "claim_submission", { kind = "new", record = record("theirs") }))
    local outcome = value(now(t, "claim_submission", { kind = "new", record = record("mine") }))
    eq("record_exists", outcome.kind)
    eq(record("theirs"), outcome.existing)
    eq(record("theirs"), live(t.state:loaded().doc, "submissions", "theirs"))
  end)

  it("a replace claim wins only over the expected record", function()
    local store = fake_store()
    local t = loaded_tab(store)
    value(now(t, "claim_submission", { kind = "new", record = record("rec1") }))
    eq("record_changed", value(now(t, "claim_submission", { kind = "replace", expected_id = "other", record = record("rec2") })).kind)
    local won = value(now(t, "claim_submission", { kind = "replace", expected_id = "rec1", record = record("rec2") }))
    eq("claimed", won.kind)
    eq(nil, live(t.state:loaded().doc, "submissions", "rec1"))
    eq(record("rec2"), live(t.state:loaded().doc, "submissions", "rec2"))
  end)

  it("settle posted answers the settled document, holds it and fans it out; the sent drafts are gone", function()
    local store = fake_store()
    local t = loaded_tab(store)
    local d = value(now(t, "apply", { put_draft("d1"), put_draft("d2") }))
    value(now(t, "claim_submission", { kind = "new", record = record("rec1", { d1 = d.drafts.d1.rev }) }))
    local doc = value(now(t, "settle_submission", { kind = "posted", record_id = "rec1" }))
    eq({ method = "settle_submission", key = KEY, settle = { kind = "posted", record_id = "rec1" } }, store.calls[#store.calls])
    eq(doc, t.state:loaded().doc)
    eq(nil, live(doc, "submissions", "rec1"))
    eq(nil, live(doc, "drafts", "d1"))
    eq(draft("d2"), live(doc, "drafts", "d2"))
    eq("saved", t.seen[#t.seen].why)
    eq(doc, t.seen[#t.seen].doc)
  end)

  it("settle rejected keeps the drafts", function()
    local store = fake_store()
    local t = loaded_tab(store)
    local d = value(now(t, "apply", { put_draft("d1") }))
    value(now(t, "claim_submission", { kind = "new", record = record("rec1", { d1 = d.drafts.d1.rev }) }))
    local doc = value(now(t, "settle_submission", { kind = "rejected", record_id = "rec1" }))
    eq(nil, live(doc, "submissions", "rec1"))
    eq(draft("d1"), live(doc, "drafts", "d1"))
  end)

  it("a claim or settle that fails answers the failure and keeps the held document", function()
    local store = fake_store()
    local t = loaded_tab(store)
    local held = t.state:loaded()
    local failure = { kind = "local_failed", op = "lock", detail = "held" }
    store.fail.claim_submission = failure
    eq(err(failure), now(t, "claim_submission", { kind = "new", record = record("rec1") }))
    store.fail.settle_submission = failure
    eq(err(failure), now(t, "settle_submission", { kind = "posted", record_id = "rec1" }))
    eq(held, t.state:loaded())
    eq({ "loaded" }, whys(t))
  end)

  it("FR-101: on a readonly document both answer the store's local_failed naming the file, store nothing and keep the held document", function()
    local store = fake_store()
    store.readonly = "unparseable"
    local t = loaded_tab(store)
    local held = t.state:loaded()
    local claim = now(t, "claim_submission", { kind = "new", record = record("rec1") })
    local settle = now(t, "settle_submission", { kind = "posted", record_id = "rec1" })
    eq({ false, "local_failed", "store.claim" }, { claim.ok, claim.error.kind, claim.error.op })
    eq({ false, "local_failed", "store.settle" }, { settle.ok, settle.error.kind, settle.error.op })
    truthy(claim.error.detail:find(FILE, 1, true), claim.error.detail)
    truthy(settle.error.detail:find(FILE, 1, true), settle.error.detail)
    eq(nil, store.disk, "nothing stored")
    eq(held, t.state:loaded())
    eq({ "loaded" }, whys(t))
  end)

  it("before any load both answer local_failed and call no store", function()
    local store = fake_store()
    local t = tab(store)
    eq(false, now(t, "claim_submission", { kind = "new", record = record("rec1") }).ok)
    eq(false, now(t, "settle_submission", { kind = "posted", record_id = "rec1" }).ok)
    eq({}, store.calls)
  end)
end)

-- Threads and subscribers -------------------------------------------------------------------------------------------

describe("ReviewState: threads and subscribers", function()
  it("holds the thread list Comments sets and fans out the held document as threads", function()
    local t = loaded_tab()
    eq({}, t.state:threads())
    local threads = { { id = "PRRT_1", path = "src/a.lua", resolved = false, comments = {} } }
    t.state:set_threads(threads)
    eq(threads, t.state:threads())
    eq({ "loaded", "threads" }, whys(t))
    eq(t.state:loaded().doc, t.seen[2].doc)
  end)

  it("threads set before a load are held and fan nothing out (no document yet)", function()
    local t = tab(fake_store())
    t.state:set_threads({ { id = "PRRT_1" } })
    eq({ { id = "PRRT_1" } }, t.state:threads())
    eq({}, t.seen)
  end)

  it("calls every subscriber in subscription order; an unsubscribed one is not called again, and unsubscribing twice is harmless", function()
    local t = tab(fake_store())
    local order = {}
    local un_a = t.state:subscribe(function(_, why)
      order[#order + 1] = "a:" .. why
    end)
    t.state:subscribe(function(_, why)
      order[#order + 1] = "b:" .. why
    end)
    value(now(t, "load"))
    un_a()
    un_a()
    value(now(t, "apply", { put_draft("d1") }))
    eq({ "a:loaded", "b:loaded", "b:edited" }, order)
  end)

  it("a subscriber unsubscribed by an earlier one during a fan-out is not called", function()
    local t = tab(fake_store())
    local called, un_b = {}, nil
    t.state:subscribe(function()
      called[#called + 1] = "a"
      un_b()
    end)
    un_b = t.state:subscribe(function()
      called[#called + 1] = "b"
    end)
    value(now(t, "load"))
    eq({ "a" }, called)
  end)

  ---Subscribes a subscriber that raises on every fan-out until t.raise is false.
  local function subscribe_raising(t)
    t.state:subscribe(function()
      if t.raise ~= false then
        error("subscriber defect")
      end
    end)
  end

  ---Runs method (with arg, when it takes one) on the tab; answers what surfaced and every Result the caller
  ---got. With cb_raises the caller raises on each.
  local function surfaced_and_answers(t, method, arg, cb_raises)
    local answers, args = {}, { arg }
    args[#args + 1] = function(r)
      answers[#answers + 1] = r
      if cb_raises then
        error("caller defect")
      end
    end
    return surfaced_by(function()
      t.state[method](t.state, unpack(args))
    end), answers
  end

  ---Fails unless answers is one local_failed{op} naming the review and the defect on one line.
  local function answered_defect(answers, op, defect)
    eq(1, #answers, op .. ": answers")
    local r = answers[1]
    eq({ false, "local_failed", op }, { r.ok, r.error and r.error.kind, r.error and r.error.op })
    truthy(r.error.detail:find("the review pr-7 stopped on a defect: ", 1, true), r.error.detail)
    truthy(r.error.detail:find(defect, 1, true), r.error.detail)
    eq(nil, r.error.detail:find("\n", 1, true), r.error.detail)
  end

  ---Each operation of a loaded tab: its method, its argument (nil: none), its op, the store method it calls.
  local OPERATIONS = {
    { "reload", nil, "store.load", "load" },
    { "apply", { put_draft("d1") }, "store.save", "save" },
    { "claim_submission", { kind = "new", record = record("rec1") }, "store.claim", "claim_submission" },
    { "settle_submission", { kind = "rejected", record_id = "rec1" }, "store.settle", "settle_submission" },
  }

  it("AS-028: an operation whose fan-out raises answers its caller local_failed once, naming its op and the defect on one line, and surfaces it", function()
    for _, op in ipairs(OPERATIONS) do
      local t = loaded_tab()
      subscribe_raising(t)
      local surfaced, answers = surfaced_and_answers(t, op[1], op[2])
      answered_defect(answers, op[3], "subscriber defect")
      surfaced_once(surfaced, "subscriber defect")
    end
  end)

  it("AS-028: an operation whose store call raises answers its caller local_failed once, surfaces it, and the next queued operation runs", function()
    for _, op in ipairs(OPERATIONS) do
      local store = fake_store()
      local t = loaded_tab(store)
      store.hold = true
      local before = call(t, "claim_submission", { kind = "new", record = record("rec0") }) -- held: the next two queue
      local surfaced, answers = surfaced_and_answers(t, op[1], op[2])
      eq({ {}, {} }, { surfaced, answers }, op[1] .. " ran before its turn")
      local after = call(t, "apply", { put_draft("after") })
      local working = store[op[4]]
      store[op[4]] = function()
        store[op[4]] = working
        error("store defect")
      end
      store.hold = false
      surfaced = surfaced_by(store.land)
      truthy(before.answered)
      answered_defect(answers, op[3], "store defect")
      surfaced_once(surfaced, "store defect")
      eq(draft("after"), live(value(after.r), "drafts", "after"))
      eq(draft("after"), live(store.disk, "drafts", "after"))
    end
  end)

  it("a subscriber that raises does not keep the others from hearing, and every defect surfaces", function()
    local t = tab(fake_store())
    subscribe_raising(t)
    local heard = {}
    for _, defect in ipairs({ "second defect", false }) do
      t.state:subscribe(function(_, why)
        heard[#heard + 1] = why
        if defect then
          error(defect)
        end
      end)
    end
    local surfaced = surfaced_and_answers(t, "load")
    eq({ "loaded", "loaded" }, heard)
    surfaced_once(surfaced, "subscriber defect")
    truthy(surfaced[1]:find("second defect", 1, true), surfaced[1])

    local ran, e = pcall(t.state.set_threads, t.state, {})
    eq({ "loaded", "loaded", "threads", "threads" }, heard)
    eq(false, ran, "set_threads answers nobody: it raises the defect")
    truthy(tostring(e):find("subscriber defect", 1, true), tostring(e))
  end)

  it("a fan-out that raises after a late store answer answers the caller local_failed and runs the next queued operation", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    subscribe_raising(t)
    local a = call(t, "apply", { put_draft("d1") })
    local b = call(t, "apply", { put_draft("d2") })
    surfaced_once(surfaced_by(store.land), "subscriber defect")
    answered_defect({ a.r }, "store.save", "subscriber defect")
    eq(2, #store.of("save"), "the queued apply did not start")
    surfaced_once(surfaced_by(store.land), "subscriber defect")
    truthy(b.answered)
    eq(draft("d2"), live(store.disk, "drafts", "d2"))
  end)

  it("a caller whose callback raises is answered once, and its error surfaces with the queue still running", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    local _, answers = surfaced_and_answers(t, "apply", { put_draft("d1") }, true)
    local b = call(t, "apply", { put_draft("d2") })
    surfaced_once(surfaced_by(store.land), "caller defect")
    eq(1, #answers)
    truthy(answers[1].ok)
    eq(2, #store.of("save"), "the queued apply did not start")
    store.land()
    eq(draft("d2"), live(value(b.r), "drafts", "d2"))
  end)

  it("when the fan-out raises and then the caller's callback raises on its local_failed answer, both errors surface and the queue runs on", function()
    local t = loaded_tab()
    subscribe_raising(t)
    local surfaced, answers = surfaced_and_answers(t, "apply", { put_draft("d1") }, true)
    answered_defect(answers, "store.save", "subscriber defect")
    eq(2, #surfaced, vim.inspect(surfaced))
    local all = table.concat(surfaced, "\n")
    truthy(all:find("subscriber defect", 1, true), all)
    truthy(all:find("caller defect", 1, true), all)
    t.raise = false
    eq(draft("d2"), live(value(now(t, "apply", { put_draft("d2") })), "drafts", "d2"))
  end)
end)

-- Stale token and close ---------------------------------------------------------------------------------------------

describe("ReviewState: stale token and close", function()
  it("a store answer arriving after the token went stale fans nothing out, and the caller is still answered", function()
    for _, op in ipairs({
      { "load" },
      { "reload" },
      { "apply", { put_draft("d1") } },
      { "claim_submission", { kind = "new", record = record("rec1") } },
      { "settle_submission", { kind = "posted", record_id = "rec1" } },
    }) do
      local store = fake_store()
      local t = tab(store)
      if op[1] ~= "load" then
        value(now(t, "load"))
      end
      store.hold = true
      local box = call(t, op[1], op[2])
      local before = #t.seen
      t.current = false
      store.land()
      truthy(box.answered, op[1] .. " left its caller unanswered")
      eq(before, #t.seen, op[1] .. " fanned out after its token went stale")
    end
  end)

  it("AS-025: the saves the queue holds complete and are stored when the tab closes before they answer, and fan nothing out then", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    local a = call(t, "apply", { put_draft("d1") })
    local b = call(t, "apply", { put_draft("d2") }) -- queued: the store has not seen it
    t.current = false
    t.state:close()
    eq(1, #store.of("save"))
    eq({}, surfaced_by(function()
      store.land()
      store.land()
    end))
    eq(draft("d1"), live(value(a.r), "drafts", "d1"))
    eq(draft("d2"), live(value(b.r), "drafts", "d2"))
    eq(draft("d1"), live(store.disk, "drafts", "d1"))
    eq(draft("d2"), live(store.disk, "drafts", "d2"))
    eq({ "loaded", "edited", "edited" }, whys(t))
  end)

  it("threads set once the token is stale are held and fan nothing out", function()
    local t = loaded_tab()
    t.current = false
    t.state:set_threads({ { id = "PRRT_1" } })
    eq({ { id = "PRRT_1" } }, t.state:threads())
    eq({ "loaded" }, whys(t))
  end)

  it("close: an answer in flight fans nothing out, a call queued before close still reaches the store, a later call is refused", function()
    local store = fake_store()
    local t = loaded_tab(store)
    store.hold = true
    local a = call(t, "apply", { put_draft("d1") })
    local b = call(t, "apply", { put_draft("d2") })
    t.state:close()
    store.land()
    store.land()
    truthy(a.answered and b.answered)
    eq(draft("d2"), live(store.disk, "drafts", "d2"), "an edit made before close was not persisted")
    eq({ "loaded", "edited", "edited" }, whys(t))
    local calls = #store.calls
    for _, op in ipairs({
      { "load" },
      { "reload" },
      { "apply", { put_draft("d3") } },
      { "claim_submission", { kind = "new", record = record("rec1") } },
      { "settle_submission", { kind = "posted", record_id = "rec1" } },
    }) do
      local r = now(t, op[1], op[2])
      eq(false, r.ok, op[1])
      eq("local_failed", r.error.kind, op[1])
      truthy(r.error.detail:find("closed", 1, true), r.error.detail)
    end
    eq(calls, #store.calls)
    t.state:set_threads({})
    eq({ "loaded", "edited", "edited" }, whys(t))
  end)

  it("apply_owed: an apply while the tab is open; after close it is still stored, merged as any save, and fans nothing out", function()
    local store = fake_store()
    local t = loaded_tab(store)
    truthy(now(t, "apply_owed", { put_draft("d1") }).ok)
    eq({ "loaded", "edited" }, whys(t))
    t.state:close()
    local other = loaded_tab(store)
    truthy(now(other, "apply", { put_draft("d2") }).ok)
    truthy(now(t, "apply_owed", { put_draft("d3") }).ok)
    for _, id in ipairs({ "d1", "d2", "d3" }) do
      eq(draft(id), live(store.disk, "drafts", id), id)
    end
    eq({ "loaded", "edited" }, whys(t))
  end)
end)

-- Every subscriber sees the same last document ----------------------------------------------------------------

describe("ReviewState: properties", function()
  local TAB_IDS, OTHER_IDS = { "t1", "t2", "t3" }, { "o1", "o2", "o3" }

  ---A random edit among the ids given: a draft put or deleted, a viewed mark put or deleted.
  local function gen_change(rand, ids, prefix)
    local id = ids[rand(#ids)]
    local pick = rand(4)
    if pick == 1 then
      return put_draft(id, ("body %d"):format(rand(3)))
    elseif pick == 2 then
      return { kind = "delete_draft", id = id }
    elseif pick == 3 then
      return { kind = "put_viewed", viewed = viewed(prefix .. id) }
    end
    return { kind = "delete_viewed", path = prefix .. id }
  end

  local function gen_steps(rand)
    local steps = {}
    for i = 1, rand(12) do
      local pick = rand(5)
      if pick <= 2 then
        local changes = {}
        for j = 1, rand(3) do
          changes[j] = gen_change(rand, TAB_IDS, "tab/")
        end
        steps[i] = { kind = "apply", changes = changes }
      elseif pick == 3 then
        steps[i] = { kind = "reload" }
      elseif pick == 4 then
        steps[i] = { kind = "other", changes = { gen_change(rand, OTHER_IDS, "other/") } }
      else
        steps[i] = { kind = "fail_next_save" }
      end
    end
    return steps
  end

  ---section, key and the value a change leaves (false: deleted)
  local function effect(change)
    if change.kind == "put_draft" then
      return "drafts", change.draft.id, change.draft
    elseif change.kind == "delete_draft" then
      return "drafts", change.id, false
    elseif change.kind == "put_viewed" then
      return "viewed", change.viewed.path, change.viewed
    end
    return "viewed", change.path, false
  end

  it("random apply, reload, other-session and failed-save sequences: every subscriber's last document is the held one, which holds each of this tab's last edits", function()
    property(gen_steps, function(steps)
      local store = fake_store()
      local t = loaded_tab(store)
      local second = {}
      t.state:subscribe(function(doc)
        second[#second + 1] = doc
      end)
      local expected = { drafts = {}, viewed = {} }
      for _, step in ipairs(steps) do
        if step.kind == "apply" then
          now(t, "apply", step.changes)
          for _, change in ipairs(step.changes) do
            local section, key, v = effect(change)
            expected[section][key] = v
          end
        elseif step.kind == "reload" then
          value(now(t, "reload"))
        elseif step.kind == "other" then
          store.other(step.changes)
        else
          store.fail.save = { kind = "local_failed", op = "lock", detail = "held" }
        end
      end
      local held = t.state:loaded().doc
      eq(held, t.seen[#t.seen].doc)
      if #second > 0 then
        eq(held, second[#second])
      end
      for section, items in pairs(expected) do
        for key, v in pairs(items) do
          eq(v or nil, live(held, section, key), ("%s %s"):format(section, key))
        end
      end
    end)
  end)
end)

-- A store that answers late ---------------------------------------------------------------------------------------

describe("ReviewState: a store that answers late", function()
  it("whatever is applied, reloaded, failed or stored by another session meanwhile, each last edit stays shown and is stored in the end", function()
    property(function(rand)
      local steps = {}
      for i = 1, rand(16) do
        steps[i] = { kind = ({ "apply", "apply", "land", "land", "reload", "other", "fail" })[rand(7)], id = "d" .. rand(2), body = "body " .. rand(3) }
      end
      return steps
    end, function(steps)
      local store = fake_store()
      local t = loaded_tab(store)
      store.hold = true
      local mine = {}
      for _, step in ipairs(steps) do
        if step.kind == "apply" then
          mine[step.id] = step.body
          call(t, "apply", { put_draft(step.id, step.body) })
        elseif step.kind == "land" and #store.held > 0 then
          store.land()
        elseif step.kind == "reload" then
          call(t, "reload")
        elseif step.kind == "other" then
          store.other({ put_draft("other-" .. step.id, step.body) })
        elseif step.kind == "fail" then
          store.fail.save = { kind = "local_failed", op = "lock", detail = "held" }
        end
        for id, body in pairs(mine) do
          eq(draft(id, body), live(t.state:loaded().doc, "drafts", id), "shown after " .. step.kind)
        end
      end
      while #store.held > 0 do
        store.land()
      end
      store.hold, store.fail.save = false, nil
      value(now(t, "apply", {}))
      for id, body in pairs(mine) do
        eq(draft(id, body), live(store.disk, "drafts", id), "stored")
      end
      eq(t.state:loaded().doc, t.seen[#t.seen].doc)
    end)
  end)
end)

-- Two sessions over the real store ------------------------------------------------------------------------------

describe("ReviewState over shell/store: two writers of one review", function()
  local REPO = { host = "github.com", owner = "lookout", name = "demo" }

  ---A tab over a real store in `common` as `writer` (one writer per checkout toplevel).
  local function session(common, writer)
    local revs = 0
    local store = require("lookout.shell.store").new({
      common_dir = common,
      repo = REPO,
      writer = writer,
      rev_id = function()
        revs = revs + 1
        return ("%s-store-%d"):format(writer, revs)
      end,
      now = function()
        return NOW
      end,
      on_lost = function() end,
      on_dropped = function() end,
    })
    local t = { current = true, seen = {}, rev_ids = 0 }
    t.state = require(MODULE).new(KEY, {
      store = store,
      rev_id = function()
        t.rev_ids = t.rev_ids + 1
        return ("%s-tab-%d"):format(writer, t.rev_ids)
      end,
      now = function()
        return NOW
      end,
    }, function()
      return t.current
    end)
    t.state:subscribe(function(doc, why)
      t.seen[#t.seen + 1] = { doc = doc, why = why }
    end)
    return t
  end

  ---Runs `method` and waits on the event loop for its answer (a held lock is retried every 20 ms).
  local function run(t, method, ...)
    local box = call(t, method, ...)
    return await(function()
      return box.answered and box.r
    end, 4000, method .. "'s answer")
  end

  local function common_dir()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    return assert(vim.uv.fs_realpath(dir))
  end

  it("each DocChange kind is stored, and a second writer's saves merge with this one's", function()
    local common = common_dir()
    local a, b = session(common, "/checkout/a"), session(common, "/checkout/b")
    value(run(a, "load"))
    value(run(b, "load"))
    value(run(a, "apply", {
      put_draft("a1"),
      put_draft("gone"),
      { kind = "put_viewed", viewed = viewed("src/a.lua") },
      { kind = "put_viewed", viewed = viewed("src/gone.lua") },
      { kind = "put_note", note = note("n1") },
      { kind = "put_note", note = note("n2") },
      { kind = "put_refused", refused = refused("PRRT_1") },
      { kind = "put_refused", refused = refused("PRRT_2") },
    }))
    value(run(a, "apply", {
      { kind = "delete_draft", id = "gone" },
      { kind = "delete_viewed", path = "src/gone.lua" },
      { kind = "delete_note", id = "n2" },
      { kind = "delete_refused", id = "PRRT_2" },
    }))
    local doc = value(run(b, "apply", { put_draft("b1") })) -- b's base is the empty document it loaded
    eq(draft("a1"), live(doc, "drafts", "a1"))
    eq(draft("b1"), live(doc, "drafts", "b1"))
    eq(nil, live(doc, "drafts", "gone"))
    eq(viewed("src/a.lua"), live(doc, "viewed", "src/a.lua"))
    eq(nil, live(doc, "viewed", "src/gone.lua"))
    eq(note("n1"), live(doc, "notes", "n1"))
    eq(nil, live(doc, "notes", "n2"))
    eq(refused("PRRT_1"), live(doc, "refused", "PRRT_1"))
    eq(nil, live(doc, "refused", "PRRT_2"))
    local reloaded = value(run(a, "reload"))
    eq(doc, reloaded.doc)
    eq("reloaded", a.seen[#a.seen].why)
    local fresh = session(common, "/checkout/c")
    eq(doc, value(run(fresh, "load")).doc)
  end)

  it("FR-101: over a review file that is not JSON the tab opens read-only, and an apply, a claim and a settle each answer local_failed naming the file and leave it byte for byte", function()
    local common = common_dir()
    local repo = require("lookout.core.repo")
    local file = ("%s/lookout/reviews/%s/%s.json"):format(common, repo.repo_key(REPO), repo.key_string(KEY))
    local bytes = "this is not a lookout review file {\n"
    vim.fn.mkdir(vim.fs.dirname(file), "p")
    local fd = assert(io.open(file, "wb"))
    fd:write(bytes)
    fd:close()
    local a = session(common, "/checkout/a")
    eq({ kind = "readonly", doc = review_doc.empty(KEY), reason = "unparseable" }, value(run(a, "load")))
    for method, args in pairs({
      apply = { { put_draft("d1") } },
      claim_submission = { { kind = "new", record = record("rec1") } },
      settle_submission = { { kind = "posted", record_id = "rec1" } },
    }) do
      local r = run(a, method, unpack(args))
      eq({ false, "local_failed" }, { r.ok, r.error.kind }, method)
      truthy(r.error.detail:find(file .. " is not a lookout review file", 1, true), method .. ": " .. r.error.detail)
    end
    eq(draft("d1"), live(a.state:loaded().doc, "drafts", "d1"), "the edit is shown")
    local check = assert(io.open(file, "rb"))
    eq(bytes, check:read("*a"), "the file is left byte for byte")
    check:close()
  end)

  it("claims and settles run on the fresh file: a new claim won and lost, a replace won and lost, both settles", function()
    local common = common_dir()
    local a, b = session(common, "/checkout/a"), session(common, "/checkout/b")
    value(run(a, "load"))
    value(run(b, "load"))
    local d = value(run(a, "apply", { put_draft("d1"), put_draft("d2") }))
    local rec1 = record("rec1", { d1 = d.drafts.d1.rev })

    eq("claimed", value(run(a, "claim_submission", { kind = "new", record = rec1 })).kind)
    local lost = value(run(b, "claim_submission", { kind = "new", record = record("recB") }))
    eq("record_exists", lost.kind)
    eq(rec1, lost.existing)
    eq(rec1, live(b.state:loaded().doc, "submissions", "rec1"), "b adopts the fresh document its lost claim answered")

    eq("record_changed", value(run(b, "claim_submission", { kind = "replace", expected_id = "recX", record = record("rec2") })).kind)
    local rec2 = record("rec2", { d2 = d.drafts.d2.rev })
    eq("claimed", value(run(b, "claim_submission", { kind = "replace", expected_id = "rec1", record = rec2 })).kind)

    local after_a = value(run(a, "settle_submission", { kind = "posted", record_id = "rec1" }))
    eq(rec2, live(after_a, "submissions", "rec2"), "settling a replaced record removes nothing")
    eq(draft("d1"), live(after_a, "drafts", "d1"))

    local posted = value(run(b, "settle_submission", { kind = "posted", record_id = "rec2" }))
    eq(nil, live(posted, "submissions", "rec2"))
    eq(nil, live(posted, "drafts", "d2"))
    eq(draft("d1"), live(posted, "drafts", "d1"))

    local d1_rev = value(run(a, "reload")).doc.drafts.d1.rev
    eq("claimed", value(run(a, "claim_submission", { kind = "new", record = record("rec3", { d1 = d1_rev }) })).kind)
    local rejected = value(run(a, "settle_submission", { kind = "rejected", record_id = "rec3" }))
    eq(nil, live(rejected, "submissions", "rec3"))
    eq(draft("d1"), live(rejected, "drafts", "d1"))
  end)
end)
