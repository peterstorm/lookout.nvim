-- orchestrator/review_state: one review tab's document and threads (AD-24; types/store.lua, CT-8). The only
-- caller of a store's load, save, claim_submission and settle_submission for review documents
-- (tests/matrix/store_writes_spec.lua): Review and Comments change the document only through `apply`'s
-- DocChanges and the submission's claims and settles, so the tab has one writer and one merge base.
--
-- An edit is held, and shown, the moment it is made; storing it is the queue's work. So a key pressed while an
-- earlier edit is still on its way to the disk acts on what the tab shows, however slow the disk is.
--
-- Store operations queue, one at a time per tab, each against the base: the document last loaded, saved, or
-- answered by a claim or settle. A save sends every edit made by its turn, so one whose edits an earlier save
-- took has nothing to send. Edits it did not send (made while it ran, or whose save failed) stay in the held
-- document, laid over the one the operation answers through store_merge, as a save would, mine kept where both
-- sessions changed an item; the next save (any apply) stores them. Those conflicts stay in the merge base
-- (`rebase`), so the save that stores the edits reports them and the other session is told, by its lost check,
-- that its edit was replaced. A claim stores such edits first, and is refused when they cannot be: it is
-- checked against the file, which lacks them, so it would lose and read as if another session had changed the
-- drafts. Failures the store answers (a held lock, a saved-revs file it cannot read or write, a readonly file)
-- reach the caller's callback as they came; a defect raised while an operation runs (a subscriber's too) answers its caller local_failed
-- once, then surfaces, and the operations queued behind it still run.
--
-- A readonly document (FR-101) is written like any other: the store re-reads the file under its lock and
-- refuses every write to one it cannot parse or that a later lookout wrote, naming the file and why, and
-- writes nothing. Only the store knows the file, so its refusal is the one the caller gets; the edit stays
-- shown in memory as after any failed save.
--
-- Fan-out: every change of the held document calls the subscribers with it, so each sees the same last
-- document: `loaded` (load), `reloaded` (reload), `edited` (an apply, before its save), `saved` (a successful
-- claim or settle, and a save that brought in another session's changes) and `threads` (set_threads).
-- An operation is an effect flow: it runs to its end and answers its caller whatever the tab does (the caller
-- checks its own token), so an edit the user made is stored even when the tab closes first.
-- The fan-out is a view flow on the tab's token, started once the store answered: a tab gone stale, or
-- closed, fans nothing out. A subscriber that raises does not keep the others from hearing. Calls made after
-- `close` are refused without reaching the store; calls queued before it still run. The one exception is
-- `apply_owed`: what the answer to something the user sent while the tab was open leaves in the document (the
-- text of a reply that did not post). It is saved whenever that answer comes, merged as any save is.

local async = require("lookout.async")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local store_merge = require("lookout.core.store_merge")

local M = {}

---The merge base for edits still unsaved after store_merge laid them over `fresh`: `fresh`, except that
---each conflicting item keeps `old`'s. The next save then meets the conflict again, reports it, and stores
---mine as having replaced the other session's edit unseen (prev_rev `old`'s rev), which store_merge.lost
---reports to that session, as when the save itself had met the other session's edit.
---@param old lookout.ReviewDoc  the base the unsaved edits were made on
---@param fresh lookout.ReviewDoc
---@param conflicts lookout.Conflict[]
---@return lookout.ReviewDoc
local function rebase(old, fresh, conflicts)
  local out = vim.tbl_extend("force", {}, fresh)
  for _, c in ipairs(conflicts) do
    if out[c.section] == fresh[c.section] then
      out[c.section] = vim.tbl_extend("force", {}, fresh[c.section])
    end
    out[c.section][c.id] = old[c.section][c.id]
  end
  return out
end

---@param key lookout.ReviewKey
---@param ports lookout.ReviewStatePorts
---@param token lookout.Token  the tab's: true while the tab is open
---@return lookout.ReviewState
function M.new(key, ports, token)
  local name = repo.key_string(key)
  local held ---@type lookout.Loaded?  what the tab shows, edits not stored yet included
  local base ---@type lookout.ReviewDoc?  the document last loaded, saved, or answered by a claim or settle
  local threads = {} ---@type lookout.Thread[]
  local subscribers = {} ---@type { fn: fun(doc: lookout.ReviewDoc, why: lookout.ReviewStateWhy), active: boolean }[]
  local queue = {} ---@type lookout.review_state.Pending[]  queue[1] is running
  local closed = false

  ---@param op string
  ---@param why string
  ---@return lookout.Err
  local function refused(op, why)
    return result.err({ kind = "local_failed", op = op, detail = ("the review %s %s"):format(name, why) })
  end

  ---The held document. Only for what runs once a load has answered one: from then on there always is one.
  ---@return lookout.ReviewDoc
  local function doc_now()
    return assert(held, "the review document is not loaded").doc
  end

  ---Calls every subscriber with the held document; what they raised is raised here, after the last of them.
  ---@param why lookout.ReviewStateWhy
  local function fan_out(why)
    local defect ---@type string?
    async.view(token, function()
      if closed or not held then
        return
      end
      local doc = held.doc
      local defects = {} ---@type string[]
      for _, s in ipairs(vim.list_slice(subscribers)) do
        if s.active then
          local good, raised = xpcall(s.fn, debug.traceback, doc, why)
          if not good then
            defects[#defects + 1] = tostring(raised)
          end
        end
      end
      if #defects > 0 then
        error(table.concat(defects, "\n"), 0)
      end
    end, function(msg)
      defect = msg
    end)
    if defect then
      error(defect, 0)
    end
  end

  ---Takes `fresh` as the stored document. The edits it does not hold, those made since `known`, stay laid over
  ---it, merged as a save would; the next base is `fresh` rebased so that the next save meets each conflict again.
  ---@param fresh lookout.Loaded
  ---@param known lookout.ReviewDoc?  the base, or the document a save sent; nil before the first load
  local function adopt(fresh, known)
    if not held or held.doc == known then
      base, held = fresh.doc, fresh
      return
    end
    local merged = store_merge.merge(known, held.doc, fresh.doc, ports.now())
    base = rebase(known, fresh.doc, merged.conflicts)
    held = vim.tbl_extend("force", fresh, { doc = merged.doc })
  end

  ---@class lookout.review_state.Pending
  ---@field op string
  ---@field body fun(): lookout.Result
  ---@field cb lookout.Callback<any>

  local function run_next()
    local head = queue[1] ---@type lookout.review_state.Pending
    local returned = false -- whether the body did: an answer before that is a defect's
    local answer, on_error = async.answering(function(r)
      if not returned and not r.ok and r.error.kind == "local_failed" then
        r = refused(head.op, "stopped on a defect: " .. r.error.detail)
      end
      local good, raised = xpcall(head.cb, debug.traceback, r)
      table.remove(queue, 1)
      if queue[1] then
        run_next()
      end
      if not good then
        error(raised, 0)
      end
    end, head.op)
    async.effect(function()
      local r = head.body()
      returned = true
      answer(r)
    end, on_error)
  end

  ---Runs `body` after the tab's earlier store operations and answers `cb` with its Result.
  ---@param op string
  ---@param body fun(): lookout.Result
  ---@param cb lookout.Callback<any>
  local function enqueue(op, body, cb)
    queue[#queue + 1] = { op = op, body = body, cb = cb }
    if #queue == 1 then
      run_next()
    end
  end

  ---enqueue, refused once closed.
  ---@param op string
  ---@param body fun(): lookout.Result
  ---@param cb lookout.Callback<any>
  local function enqueue_open(op, body, cb)
    if closed then
      return cb(refused(op, "is closed"))
    end
    enqueue(op, body, cb)
  end

  ---@param why "loaded" | "reloaded"
  ---@return lookout.Result  Result<lookout.Loaded>
  local function read(why)
    local r = async.await(function(cb)
      ports.store.load(key, cb)
    end)
    if not r.ok then
      return r
    end
    adopt(r.value.loaded, base)
    fan_out(why)
    return result.ok(held)
  end

  ---A claim or settle: the store evaluates it on the fresh file under the lock (AD-5), and the tab adopts
  ---the document it answers.
  ---@param op string
  ---@param start fun(cb: lookout.Callback<{ doc: lookout.ReviewDoc }>)
  ---@return lookout.Result
  local function submission(op, start)
    if not held then
      return refused(op, "is not loaded")
    end
    local r = async.await(start)
    if not r.ok then
      return r
    end
    adopt({ kind = "writable", doc = r.value.doc }, base)
    fan_out("saved")
    return r
  end

  ---The held document with `changes` applied, held and shown from now on.
  ---@param changes lookout.DocChange[]
  local function edit(changes)
    local rev_ids = {}
    for i = 1, #changes do
      rev_ids[i] = ports.rev_id()
    end
    local doc = review_doc.apply(doc_now(), changes, { now = ports.now(), rev_ids = rev_ids })
    held = vim.tbl_extend("force", held, { doc = doc })
    fan_out("edited")
  end

  ---Saves the edits not stored yet against the base; without any there is nothing to do.
  ---@return lookout.Result  Result<lookout.ReviewDoc>
  local function save()
    local sent = doc_now()
    if sent == base then
      return result.ok(sent)
    end
    local r = async.await(function(done)
      ports.store.save(key, base, sent, done)
    end)
    if not r.ok then
      return r
    end
    local shown = doc_now()
    adopt({ kind = "writable", doc = r.value.doc }, sent)
    if not vim.deep_equal(shown, doc_now()) then
      fan_out("saved")
    end
    return result.ok(doc_now())
  end

  ---Makes the edit now and saves it on its turn. An edit made before the load has answered is made on that turn.
  ---What a subscriber raises on hearing of it is the operation's defect, and keeps the edit from no save.
  ---@param changes lookout.DocChange[]
  ---@param cb lookout.Callback<lookout.ReviewDoc>
  local function apply(changes, cb)
    local made, defect = held ~= nil, nil ---@type boolean, string?
    local function make()
      local good, raised = xpcall(edit, debug.traceback, changes)
      defect = not good and tostring(raised) or nil
    end
    if made then
      make()
    end
    enqueue("store.save", function()
      if not held then
        return refused("store.save", "is not loaded")
      elseif not made then
        make()
      end
      local r = save()
      if defect then
        error(defect, 0)
      end
      return r
    end, cb)
  end

  ---@type lookout.ReviewState
  local state = {}

  function state:load(cb)
    enqueue_open("store.load", function()
      return read("loaded")
    end, cb)
  end

  function state:reload(cb)
    enqueue_open("store.load", function()
      return read("reloaded")
    end, cb)
  end

  function state:loaded()
    return held
  end

  function state:apply(changes, cb)
    if closed then
      return cb(refused("store.save", "is closed"))
    end
    apply(changes, cb)
  end

  function state:apply_owed(changes, cb)
    apply(changes, cb)
  end

  function state:claim_submission(claim, cb)
    enqueue_open("store.claim", function()
      local saved = held and save()
      if saved and not saved.ok then
        return saved
      end
      return submission("store.claim", function(done)
        ports.store.claim_submission(key, claim, done)
      end)
    end, cb)
  end

  function state:settle_submission(s, cb)
    enqueue_open("store.settle", function()
      local r = submission("store.settle", function(done)
        ports.store.settle_submission(key, s, done)
      end)
      return r.ok and result.ok(doc_now()) or r
    end, cb)
  end

  function state:threads()
    return threads
  end

  function state:set_threads(list)
    threads = list
    fan_out("threads")
  end

  function state:subscribe(fn)
    local entry = { fn = fn, active = true }
    subscribers[#subscribers + 1] = entry
    return function()
      entry.active = false
      subscribers = vim.tbl_filter(function(s)
        return s ~= entry
      end, subscribers)
    end
  end

  function state:close()
    closed = true
    subscribers = {}
  end

  return state
end

return M
