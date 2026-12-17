-- orchestrator/review_state: one review tab's document and threads (AD-24; types/store.lua, CT-8). The only
-- caller of a store's load, save, claim_submission and settle_submission for review documents
-- (tests/matrix/store_writes_spec.lua): Review and Comments change the document only through `apply`'s
-- DocChanges and the submission's claims and settles, so the tab has one writer and one merge base.
--
-- Store operations queue, one at a time per tab, each against the base: the document last loaded, saved, or
-- answered by a claim or settle. A save that fails keeps the applied document in memory, so the tab still
-- shows the edit, and the next save (any apply) stores it; a reload, claim or settle lays such unsaved edits
-- over the fresh document through store_merge, as a save would, mine kept where both sessions changed an
-- item. Those conflicts stay in the merge base (`rebase`), so the save that stores the edits reports them
-- and the other session is told, by its lost check, that its edit was replaced. Failures the store answers
-- (a held lock, a saved-revs file it cannot read or write, a readonly file) reach the caller's callback as
-- they came; a defect raised while an operation runs (a subscriber's) answers its caller local_failed once
-- and then surfaces.
--
-- A readonly document (FR-101) is written like any other: the store re-reads the file under its lock and
-- refuses every write to one it cannot parse or that a later lookout wrote, naming the file and why, and
-- writes nothing. Only the store knows the file, so its refusal is the one the caller gets; the edit stays
-- shown in memory as after any failed save.
--
-- Fan-out: every change of the held document calls the subscribers with it, so each sees the same last
-- document: `loaded` (load), `reloaded` (reload), `saved` (an apply, a claim, a settle) and `threads`
-- (set_threads). After every store answer the tab's token is called; once it is stale, or the tab closed,
-- nothing is fanned out, and the caller is still answered (it checks its own token). Calls made after
-- `close` are refused without reaching the store; calls queued before it still run, so an edit the user
-- made is stored.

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
  local held ---@type lookout.Loaded?  what the tab shows, unsaved edits included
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

  ---@param why lookout.ReviewStateWhy
  local function fan_out(why)
    if closed or not held then
      return
    end
    local doc = held.doc
    for _, s in ipairs(vim.list_slice(subscribers)) do
      if s.active then
        s.fn(doc, why)
      end
    end
  end

  ---Takes `fresh` as the stored document. Edits a failed save left unsaved stay laid over it, merged as a
  ---save would; the next base is `fresh` rebased so that the next save meets each conflict again.
  ---@param fresh lookout.Loaded
  local function adopt(fresh)
    if not (held and held.doc ~= base) then
      base, held = fresh.doc, fresh
      return
    end
    local merged = store_merge.merge(base, held.doc, fresh.doc, ports.now())
    base = rebase(base, fresh.doc, merged.conflicts)
    held = vim.tbl_extend("force", fresh, { doc = merged.doc })
  end

  ---@class lookout.review_state.Pending
  ---@field op string
  ---@field body fun(): lookout.Result
  ---@field cb lookout.Callback<any>
  ---@field answered boolean

  local function run_next()
    local head = queue[1] ---@type lookout.review_state.Pending
    local function finish()
      table.remove(queue, 1)
      if queue[1] then
        run_next()
      end
    end
    async.run(function()
      local r = head.body()
      head.answered = true
      head.cb(r)
      finish()
    end, function(msg)
      -- a defect raised by a subscriber or the caller: the caller is answered once, the tab's later store
      -- operations still run, and the defect surfaces (with the callback's own, when answering it raised)
      if not head.answered then
        head.answered = true
        local answered, cb_msg = pcall(head.cb, refused(head.op, "stopped on a defect: " .. msg:match("[^\n]*")))
        if not answered then
          msg = ("%s\nand its caller's callback raised on that answer: %s"):format(msg, tostring(cb_msg))
        end
      end
      finish()
      error(msg, 0)
    end)
  end

  ---Runs `body` after the tab's earlier store operations and answers `cb` with its Result; refused once closed.
  ---@param op string
  ---@param body fun(): lookout.Result
  ---@param cb lookout.Callback<any>
  local function enqueue(op, body, cb)
    if closed then
      return cb(refused(op, "is closed"))
    end
    queue[#queue + 1] = { op = op, body = body, cb = cb, answered = false }
    if #queue == 1 then
      run_next()
    end
  end

  ---@param why "loaded" | "reloaded"
  ---@return lookout.Result  Result<lookout.Loaded>
  local function read(why)
    local r = async.await(function(cb)
      ports.store.load(key, cb)
    end)
    local current = token()
    if not r.ok then
      return r
    end
    adopt(r.value.loaded)
    if current then
      fan_out(why)
    end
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
    local current = token()
    if not r.ok then
      return r
    end
    adopt({ kind = "writable", doc = r.value.doc })
    if current then
      fan_out("saved")
    end
    return r
  end

  ---@type lookout.ReviewState
  local state = {}

  function state:load(cb)
    enqueue("store.load", function()
      return read("loaded")
    end, cb)
  end

  function state:reload(cb)
    enqueue("store.load", function()
      return read("reloaded")
    end, cb)
  end

  function state:loaded()
    return held
  end

  function state:apply(changes, cb)
    enqueue("store.save", function()
      if not held then
        return refused("store.save", "is not loaded")
      end
      local rev_ids = {}
      for i = 1, #changes do
        rev_ids[i] = ports.rev_id()
      end
      local mine = review_doc.apply(held.doc, changes, { now = ports.now(), rev_ids = rev_ids })
      held = vim.tbl_extend("force", held, { doc = mine })
      local r = async.await(function(done)
        ports.store.save(key, base, mine, done)
      end)
      local current = token()
      if r.ok then
        base = r.value.doc
        held = { kind = "writable", doc = r.value.doc }
      end
      if current then
        fan_out("saved")
      end
      return r.ok and result.ok(held.doc) or r
    end, cb)
  end

  function state:claim_submission(claim, cb)
    enqueue("store.claim", function()
      return submission("store.claim", function(done)
        ports.store.claim_submission(key, claim, done)
      end)
    end, cb)
  end

  function state:settle_submission(s, cb)
    enqueue("store.settle", function()
      local r = submission("store.settle", function(done)
        ports.store.settle_submission(key, s, done)
      end)
      return r.ok and result.ok(held.doc) or r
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
