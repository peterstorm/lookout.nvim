-- orchestrator/comments: the drafts, threads, refused replies, local notes and review submission of every
-- review tab (AD-1, AD-5, AD-6, AD-20, AD-24; LC-1; FR-039, FR-050 to FR-058, FR-102, FR-105, FR-107).
-- Types: lookout.CommentsOrchestrator, lookout.CommentsPorts (types/comments.lua, CT-6) and the
-- submission's (types/submit.lua, CT-7). One per Session; Review's on_open hands it each tab's
-- ReviewHandle (attach). Its keys (]t [t K s c S C y) are registered by its wiring, not here.
--
-- No StorePort and no GitPort: the review document is reached only through the tab's ReviewState (apply's
-- DocChanges, claim_submission, settle_submission), objects only through the ObjectStore. Every public
-- method returns at once. Each finds its tab with tab_of, which drops a closed one (attach is handed the tab's
-- handle), and what needs no await is done there and then. Work that awaits runs in a view flow (async.view)
-- on the tab's token, handle.current: the runtime ends it at the first await answered after the tab closed, so
-- a closed tab gets no float, sign or notification (NFR-006, tests/matrix/stale_work_spec.lua). No flow checks
-- the token itself but through update_thread, whose guard is for a tab closed in the same step, with no await
-- in between.
--
--   attach       a PR's threads read into state:set_threads and the signs drawn; of two reads out at once the one
--                started later is kept, and one that GitHub answered a reply or toggle beside is made again; threads
--                that could not be read are counted in a warning. The panel's thread and draft lines (a note's
--                line is a draft line carrying the note's id) open the thread view and the composer. Every
--                fan-out of the state redraws the signs; a reload (R, FocusGained) reads the threads again.
--   placement    where each draft and note stands is the answer of the handle's Placements, which Review's
--                panel reads too (orchestrator/placements.lua); Comments reads no item drift, and Placements
--                says the ones that could not be read. A PR's drafts are signed there.
--   compose      c, S, C on a PR: a draft at the PR's pushed head (FR-039), its code read from the
--                ObjectStore and the requested lines translated from the buffer they were picked in (both
--                compared sanitized, as the object buffer shows them; the draft keeps git's code); on a
--                target without a PR, a local note on the reviewed commit or the working tree. A draft or
--                note that the Placements stand on exactly those lines is resumed, whatever line numbers it
--                was written with. C on an outdated draft in the panel makes it a file comment (AS-046); on
--                any other draft or note it says why not. The composer's save and q store the text, :q!
--                deletes what was stored. A note is saved onto the note as the document then holds it, which
--                Review may have moved.
--   threads      a reply and a resolve toggle post at once, each at most one in flight per thread and tab: a
--                further one posts nothing and says so. GitHub's refusal is one message. The text of a reply
--                that did not post is stored (put_refused) until a retry posts or :q! drops it, the tab
--                closed meanwhile or not (state:apply_owed); a reply answered after its tab closed draws
--                nothing, and one that did not post is still said, in one line. After a
--                failed toggle the threads are read again. An answer redraws the thread's view only while
--                that view is open: it opens none and closes none.
--   submission   LC-1 (core/submit_machine.lua) over AD-5's claims and settles, branching only on the steps
--                the machine answers. At rest the tab's LC-1 state is hydrate(live record); a press runs
--                one submission from there, and a step the machine refuses is a defect, raised. s with no
--                live record opens the submit view; confirm claims a new record, sends, and settles posted
--                or rejected, any other failure leaving the record live (unknown); confirm while a record
--                is live sends nothing and names when s may retry, and one whose event the PR no longer takes
--                (merged or closed since the view opened) sends nothing and says so. s with a live record queries first: a
--                match settles posted; no match inside the record's window waits (naming settle_until);
--                past it submit.replacement decides what the record becomes, usually a replace claim that
--                sends the same drafts once. A submission ends with its tab like any other flow (FR-034): a
--                post already started completes, and the record stays live for the next s. Every ending of
--                a submission says one line. The body typed in the submit view is kept, and the view opens
--                with it again, until a review holding it is posted.
--   copy_notes   y: every local note as markdown into the unnamed register; in the review of a commit or a
--                catch-up, a note whose lines moved to the commit reviewed (a catch-up's last) is copied, and
--                written back, at its new lines; one whose drift cannot be read is outdated, copied at the
--                lines it was written on, and the message counts it.

local async = require("lookout.async")
local compose_core = require("lookout.core.compose")
local drafts = require("lookout.core.drafts")
local need = require("lookout.core.object_need")
local notes = require("lookout.core.notes")
local renames = require("lookout.core.renames")
local result = require("lookout.core.result")
local submit = require("lookout.core.submit")
local submit_machine = require("lookout.core.submit_machine")
local threads = require("lookout.core.threads")

local M = {}

local ERROR, WARN, INFO = vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO

---The reply area as the user left it.
---@type lookout.ReplyArea
local LEAVE = { kind = "leave" }

-- Pure ----------------------------------------------------------------------------------------------------

---A document section's live values, by id.
---@param section table<string, { deleted: boolean, value: any }>
---@return any[]
local function live_values(section)
  local ids = vim.tbl_keys(section)
  table.sort(ids)
  local out = {}
  for _, id in ipairs(ids) do
    if not section[id].deleted then
      out[#out + 1] = section[id].value
    end
  end
  return out
end

---The live value a section holds under `id`, or nil.
---@param section table<string, { deleted: boolean, value: any }>
---@param id string
---@return any?
local function live_value(section, id)
  local item = section[id]
  return item and not item.deleted and item.value or nil
end

---The document's live submission record (at most one, AD-5), or nil.
---@param doc lookout.ReviewDoc?
---@return lookout.SubmissionRecord?
local function live_record(doc)
  return doc and live_values(doc.submissions)[1] or nil
end

---@param list lookout.Thread[]
---@param id string
---@return lookout.Thread?
local function find_thread(list, id)
  for _, t in ipairs(list) do
    if t.id == id then
      return t
    end
  end
  return nil
end

---The threads with the one named `id` replaced by `change(it)`.
---@param list lookout.Thread[]
---@param id string
---@param change fun(t: lookout.Thread): lookout.Thread
---@return lookout.Thread[]
local function with_thread(list, id, change)
  return vim.tbl_map(function(t)
    return t.id == id and change(t) or t
  end, list)
end

-- Shell ---------------------------------------------------------------------------------------------------

---The current window and its cursor line: where a composer opened from the panel goes.
---@return lookout.ComposerAnchor
local function here()
  local win = vim.api.nvim_get_current_win()
  return { win = win, line = vim.api.nvim_win_get_cursor(win)[1] }
end

---The lines of the buffer `win` shows, or nil when it is no window.
---@param win integer
---@return string[]?
local function shown_lines(win)
  if not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
end

---The tab's review submission (LC-1). At rest no submission runs, and the LC-1 state is the one the
---document's live record hydrates (core/submit_machine.lua), never kept beside it. Running, a press's
---claim, send, query or settle is in flight and `state` is where its steps have taken it: s and confirm do
---nothing until it ends.
---@alias lookout.comments.Submission
---| { kind: "resting" }
---| { kind: "running", state: lookout.SubmitState }

---One attached review tab.
---@class lookout.comments.Tab
---@field h lookout.ReviewHandle
---@field submission lookout.comments.Submission
---@field body string                               the review body typed and not posted yet ("" for none)
---@field reads { started: integer, taken: integer } the reads of the threads: how many were started, and which was
---                                                 the last whose answer was taken
---@field answered integer                          the replies and resolve toggles GitHub has done
---@field unread integer                            how many threads the last warning said could not be read
---@field replying table<string, true>              the threads with a reply in flight, by id
---@field toggling table<string, true>              the threads with a resolve toggle in flight, by id
---@field signed table<lookout.RepoPath, true>       the paths whose signs are drawn
---@field drawing integer                           the latest sign drawing started
---@field unsubscribe fun()

---Starts a flow of the tab: it ends with the tab, and a defect in it surfaces. `ended` runs when the flow
---returns or raises, not when it ends with its tab.
---@param t lookout.comments.Tab
---@param fn fun()
---@param ended fun()?
local function run(t, fn, ended)
  ended = ended or function() end
  async.view(t.h.current, function()
    fn()
    ended()
  end, function(msg)
    ended()
    async.surface(msg)
  end)
end

---Starts a flow for the thread `id` that is the only one of its kind in flight: false, and nothing started,
---while `flights`, the tab's threads with one, holds the thread. A thread is held before the flow's first
---step and let go however the flow ends.
---@param t lookout.comments.Tab
---@param flights table<string, true>
---@param id string
---@param fn fun()
---@return boolean started
local function run_once(t, flights, id, fn)
  if flights[id] then
    return false
  end
  flights[id] = true
  run(t, fn, function()
    flights[id] = nil
  end)
  return true
end

---@param objects lookout.ObjectStore
---@param ports lookout.CommentsPorts
---@return lookout.CommentsOrchestrator
function M.new(objects, ports)
  local view, gh, notify = ports.view, ports.gh, ports.notify
  local tabs = {} ---@type table<integer, lookout.comments.Tab>
  local viewer ---@type string?  the gh account's login, read once per Session
  ---@type lookout.CommentsOrchestrator
  local self = {}

  ---Shows the failure of a user action, every time; an object_missing too, which the ObjectStore only logs.
  ---@param e lookout.Error
  local function report(e)
    notify(result.describe(e), ERROR)
  end

  ---Names the PR of a live record whose outcome is still unknown, and when s may retry it.
  ---@param pr integer
  ---@param retry_after integer
  local function say_pending(pr, retry_after)
    notify(result.describe({ kind = "submit_unknown", pr = pr, retry_after = retry_after }), WARN)
  end

  ---The tab's record while its review is open; a closed tab's is dropped.
  ---@param tab integer
  ---@return lookout.comments.Tab?
  local function tab_of(tab)
    local t = tabs[tab]
    if t and not t.h.current() then
      tabs[tab] = nil
      t.unsubscribe()
      return nil
    end
    return t
  end

  ---@param t lookout.comments.Tab
  ---@return lookout.ReviewDoc?
  local function doc_of(t)
    local loaded = t.h.state:loaded()
    return loaded and loaded.doc
  end

  ---Applies `changes` to the tab's document; `after` runs once they are stored, with the tab still open. A save
  ---that failed is said also when the tab closed meanwhile: what the user wrote is then nowhere.
  ---@param t lookout.comments.Tab
  ---@param changes lookout.DocChange[]
  ---@param after fun()?
  local function apply(t, changes, after)
    t.h.state:apply(changes, function(r)
      if not r.ok then
        report(r.error)
      elseif after and t.h.current() then
        after()
      end
    end)
  end

  -- Reads ---------------------------------------------------------------------------------------------------

  ---The merge base GitHub diffs a PR's head against.
  ---@param reads lookout.ObjectReads
  ---@param pr lookout.PrCore
  ---@return lookout.Result<lookout.Sha>
  local function merge_base_of(reads, pr)
    return async.await(function(cb)
      reads.merge_base(pr.base_oid, pr.head_oid, cb)
    end)
  end

  ---The lines of `path` a new comment on `side` counts, at the commit `origin` names: a PR's RIGHT side
  ---at its pushed head, its LEFT side at the merge base GitHub diffs against, where a file the PR renamed or
  ---copied is at its old path; a note's commit.
  ---@param origin lookout.CommentOrigin  not the working tree
  ---@param side lookout.Side
  ---@param path lookout.RepoPath
  ---@return lookout.Result<string[]>
  local function file_lines(origin, side, path)
    ---@param reads lookout.ObjectReads
    ---@param rev lookout.Sha
    ---@param at lookout.RepoPath
    local function show(reads, rev, at)
      return async.await(function(cb)
        reads.show(rev, at, cb)
      end)
    end
    if origin.kind == "note" then
      local wanted = need.oids({ origin.rev.sha })
      return wanted.ok and show(objects:reads(wanted.value), origin.rev.sha, path) or wanted
    end
    local pr = origin.pr
    local reads = objects:reads(need.pr(pr.number))
    if side == "RIGHT" then
      return show(reads, pr.head_oid, path)
    end
    local base = merge_base_of(reads, pr)
    if not base.ok then
      return base
    end
    local changes = async.await(function(cb)
      reads.diff_files(base.value, pr.head_oid, cb)
    end)
    return changes.ok and show(reads, base.value, renames.base_path(changes.value, path)) or changes
  end

  ---The lines GitHub can place an inline comment on: the PR's -U3 diff from the merge base.
  ---@param pr lookout.PrCore
  ---@return lookout.Result<lookout.submit.Placeable>
  local function placeable_of(pr)
    local reads = objects:reads(need.pr(pr.number))
    local base = merge_base_of(reads, pr)
    if not base.ok then
      return base
    end
    local files = async.await(function(cb)
      reads.diff(base.value, pr.head_oid, {}, 3, cb)
    end)
    return files.ok and result.ok(submit.placeable(files.value)) or files
  end

  ---The gh account's login now: what a send goes by, for the user may have switched accounts since the last one.
  ---@return lookout.Result<string>
  local function current_login()
    local r = async.await(function(cb)
      gh.viewer(cb)
    end)
    if r.ok then
      viewer = r.value
    end
    return r
  end

  ---The gh account's login as last read: enough for what the submit view offers.
  ---@return lookout.Result<string>
  local function viewer_login()
    return viewer and result.ok(viewer) or current_login()
  end

  ---Reads a PR's threads into the tab's state (open, R); a target without a PR has none. An answer older than one
  ---already taken is dropped, a failure too: a later read tells more. One that GitHub answered a reply or toggle
  ---beside may lack it, so the threads are read again.
  ---@param t lookout.comments.Tab
  local function read_threads(t)
    local pr = t.h.target.pr
    if not pr then
      return
    end
    local mine, answered, r ---@type integer, integer, lookout.Result<lookout.ReadThreads>
    repeat
      mine, answered = t.reads.started + 1, t.answered
      t.reads.started = mine
      r = async.await(function(cb)
        gh.threads(pr.number, cb)
      end)
      if mine < t.reads.taken then
        return
      end
    until t.answered == answered or not r.ok
    if not r.ok then
      return report(r.error)
    end
    t.reads.taken = mine
    local read = r.value --[[@as lookout.ReadThreads]]
    local changed = read.unread ~= t.unread
    t.unread = read.unread
    t.h.state:set_threads(read.threads)
    if read.unread > 0 and changed then
      local one = read.unread == 1
      notify(("lookout: %s on PR #%d could not be read and %s not shown; look at the PR on GitHub (:Lookout log says why)"):format(
        one and "1 thread" or ("%d threads"):format(read.unread), pr.number, one and "is" or "are"
      ), WARN)
    end
  end

  -- Signs (AS-038) ------------------------------------------------------------------------------------------

  ---The tab's drafts and notes where its Placements stand them, the drifts they need read first.
  ---@param t lookout.comments.Tab
  ---@return lookout.PlacedItems
  local function placed_items(t)
    local r = async.await(function(cb)
      t.h.placements:placed(function(items)
        cb(result.ok(items))
      end)
    end)
    if not r.ok then
      error("Placements answers with the items, never a failure", 0)
    end
    return r.value
  end

  ---Draws the signs of every path with a thread or, in a PR's review, a placed draft, and clears those of a
  ---path signed before that has none left. Only the latest drawing started draws: an earlier one may be
  ---answered after it.
  ---@param t lookout.comments.Tab
  local function draw_signs(t)
    t.drawing = t.drawing + 1
    local mine = t.drawing
    local placed = {} ---@type lookout.PlacedDraft[]
    if t.h.target.pr then
      local items = placed_items(t)
      if mine ~= t.drawing then
        return
      end
      placed = items.drafts
    end
    local list = t.h.state:threads()
    local paths = vim.tbl_extend("force", {}, t.signed)
    for _, th in ipairs(list) do
      paths[th.path] = true
    end
    for _, p in ipairs(placed) do
      paths[p.draft.path] = true
    end
    local sorted, signed = vim.tbl_keys(paths), {}
    table.sort(sorted)
    for _, path in ipairs(sorted) do
      local signs = threads.signs(list, placed, path)
      view.signs.set(t.h.tab, path, signs)
      if #signs > 0 then
        signed[path] = true
      end
    end
    t.signed = signed
  end

  ---The tab's document as a submission takes it: its drafts on the lines of the PR's head they stand on now
  ---(drafts.follow). The placements are read first, the document as that read ended.
  ---@param t lookout.comments.Tab
  ---@return lookout.ReviewDoc
  local function doc_to_send(t)
    local placed = placed_items(t).drafts
    return drafts.follow(assert(doc_of(t), "a review tab's document is loaded"), placed, t.h.target.pr.head_oid)
  end

  -- The composer (AS-042, AS-043) -----------------------------------------------------------------------------

  ---Opens the composer on `d`; its save and q hand the text to `store`. `stored`: `d` is in the document,
  ---so :q! has something to delete. A text that says nothing is not kept: what was stored of it goes.
  ---@param t lookout.comments.Tab
  ---@param d lookout.Draft
  ---@param at lookout.ComposerAnchor
  ---@param stored boolean
  ---@param store fun(text: lookout.Draft)  `d` with the composer's text
  local function open_composer(t, d, at, stored, store)
    local tab = t.h.tab
    local function discard()
      if stored then
        stored = false
        self:discard(tab, d.id)
      end
    end
    local function keep(lines)
      local text = drafts.with_text(d, lines)
      if drafts.is_blank(text) then
        return discard()
      end
      stored = true
      store(text)
    end
    view.composer.open(drafts.composer_model(d), at, { save = keep, keep = keep, discard = discard })
  end

  ---@param t lookout.comments.Tab
  ---@param d lookout.Draft
  ---@param at lookout.ComposerAnchor
  ---@param stored boolean
  local function compose_draft(t, d, at, stored)
    open_composer(t, d, at, stored, function(text)
      self:save(t.h.tab, text)
    end)
  end

  ---The local note `n` in the composer, shown as the draft it would be (notes.as_draft). Its text is stored in
  ---the note the document then holds: Review may have moved it with its code while the composer was open.
  ---@param t lookout.comments.Tab
  ---@param n lookout.Note
  ---@param at lookout.ComposerAnchor
  ---@param stored boolean
  local function compose_note(t, n, at, stored)
    open_composer(t, notes.as_draft(n), at, stored, function(text)
      local doc = doc_of(t)
      local live = doc and live_value(doc.notes, n.id) or n
      apply(t, { { kind = "put_note", note = vim.tbl_extend("force", live, { body = text.body }) } })
    end)
  end

  ---c, S, C: the composer on the draft or note that stands on `req`'s lines, or on a fresh one.
  ---@param t lookout.comments.Tab
  ---@param req lookout.ComposeRequest
  ---@param at lookout.ComposerAnchor
  local function compose(t, req, at)
    local origin = compose_core.origin(t.h.target)
    local refusal = compose_core.refusal(origin, req)
    if refusal then
      return notify(refusal, WARN)
    end
    local shown = shown_lines(at.win)
    local lines = shown or {}
    if req.kind ~= "file" and not (origin.kind == "note" and origin.rev.kind == "worktree") then
      local r = file_lines(origin, req.side or "RIGHT", req.path)
      if not r.ok then
        return report(r.error)
      end
      lines = r.value
    end
    local wanted = compose_core.on_file(req, shown, lines)
    if not wanted then
      return notify(compose_core.unanchored(origin, req), WARN)
    end
    if not doc_of(t) then
      return
    end
    local placed = placed_items(t)
    if not vim.api.nvim_win_is_valid(at.win) then
      return notify(("lookout: the window showing %s closed before the composer could open, so nothing was started"):format(req.path), WARN)
    end
    if origin.kind == "draft" then
      local found = drafts.resume(placed.drafts, wanted)
      return compose_draft(t, found or drafts.start(ports.new_id(), wanted, origin.pr.head_oid, lines), at, found ~= nil)
    end
    local found = notes.resume(placed.notes, wanted)
    compose_note(t, found or notes.start(ports.new_id(), wanted, origin.rev, lines), at, found ~= nil)
  end

  -- Threads (AS-039 to AS-041) --------------------------------------------------------------------------------

  ---:q! in the reply area: drops the thread's kept refused reply.
  ---@param t lookout.comments.Tab
  ---@param id string
  local function drop_refused(t, id)
    local doc = doc_of(t)
    if doc and live_value(doc.refused, id) then
      apply(t, { { kind = "delete_refused", id = id } })
    end
  end

  ---Stores what the answer `r` to the reply `text` leaves in the document: the text of one that did not post, and
  ---no text kept earlier for one that did. It is stored with the tab open or closed: the text is the user's, and
  ---one kept after it posted would be sent twice. `after` hears how the save went, when there is one.
  ---@param t lookout.comments.Tab
  ---@param id string  the thread's
  ---@param text string
  ---@param r lookout.Result<lookout.ThreadComment>
  ---@param after lookout.Callback<lookout.ReviewDoc>
  local function store_reply(t, id, text, r, after)
    if r.ok then
      local doc = doc_of(t)
      if doc and live_value(doc.refused, id) then
        t.h.state:apply_owed({ { kind = "delete_refused", id = id } }, after)
      end
      return
    end
    local reason = r.error.kind == "reply_refused" and r.error.reason or result.reason(r.error)
    t.h.state:apply_owed({ { kind = "put_refused", refused = { id = id, text = text, reason = reason } } }, after)
  end

  ---@param saved lookout.Result<lookout.ReviewDoc>
  local function report_unsaved(saved)
    if not saved.ok then
      report(saved.error)
    end
  end

  ---The answer to a reply whose tab closed meanwhile: nothing to draw. One that did not post is said once its text
  ---was stored, and shown with it when it could not be.
  ---@param t lookout.comments.Tab
  ---@param id string
  ---@param text string
  ---@param r lookout.Result<lookout.ThreadComment>
  local function reply_answered_late(t, id, text, r)
    if r.ok then
      return store_reply(t, id, text, r, report_unsaved)
    end
    store_reply(t, id, text, r, function(saved)
      local why = result.describe(r.error)
      if saved.ok then
        return notify(why .. "; the review was closed meanwhile, so the reply's text is kept: open the thread again to send it", ERROR)
      end
      notify(("%s; the review was closed meanwhile and the reply's text could not be kept (%s). It was:\n%s"):format(why, result.reason(saved.error), text), ERROR)
    end)
  end

  ---Redraws the thread `id` as the tab's state now holds it, if its view is still open; the user may have
  ---closed it or opened another thread since. Nothing for a closed tab: a flow draws right after it set the
  ---tab's threads or said a message, and what that ran (a subscriber, the user's notify) may have closed the
  ---tab with no await in between.
  ---@param t lookout.comments.Tab
  ---@param id string
  ---@param reply lookout.ReplyArea
  local function update_thread(t, id, reply)
    local thread = find_thread(t.h.state:threads(), id)
    if thread and t.h.current() then
      view.thread.update(t.h.tab, { thread = thread, markdown = threads.markdown(thread), reply = reply })
    end
  end

  -- Submission (LC-1, AD-5) -----------------------------------------------------------------------------------

  ---The LC-1 state of the tab's running submission, where its next step starts.
  ---@param t lookout.comments.Tab
  ---@return lookout.SubmitState
  local function running_state(t)
    local running = t.submission
    assert(running.kind == "running", "an LC-1 step needs a running submission")
    return running.state
  end

  ---Moves the tab's running submission to the state of `s`, the step it just took. Every flow below takes
  ---only the steps the machine declares from where it stands, so a refused step is a defect: raised, and
  ---the submission ends.
  ---@param t lookout.comments.Tab
  ---@param s lookout.SubmitStep|lookout.UnmatchedStep
  local function adopt(t, s)
    if not s.ok then
      error(("LC-1 refused %s from %s"):format(s.illegal.event, s.illegal.from), 0)
    end
    t.submission = { kind = "running", state = s.state }
  end

  ---One LC-1 step of the tab's running submission, on any event but unmatched.
  ---@param t lookout.comments.Tab
  ---@param event lookout.SubmitSettledEvent
  local function step(t, event)
    local s = submit_machine.transition(running_state(t), event)
    adopt(t, s)
  end

  ---LC-1's unmatched step of the tab's running submission: the step, naming the next action.
  ---@param t lookout.comments.Tab
  ---@param queried_at integer
  ---@return lookout.UnmatchedStep
  local function unmatched_step(t, queried_at)
    local s = submit_machine.unmatched(running_state(t), queried_at)
    adopt(t, s)
    return s
  end

  ---Runs a submission flow for the tab from LC-1's state at rest, hydrate(live record). While it runs, s
  ---and confirm do nothing; when it returns or raises, the tab is at rest again. One that ends with its tab
  ---is left as it stands: no key reaches a closed tab, and a new one starts from the record.
  ---@param t lookout.comments.Tab
  ---@param flow fun()
  local function submission(t, flow)
    t.submission = { kind = "running", state = submit_machine.hydrate(live_record(doc_of(t))) }
    run(t, flow, function()
      t.submission = { kind = "resting" }
    end)
  end

  ---Settles the record (AD-5). Answers why not when the settle failed: the record then stays live, so the
  ---next s reconciles.
  ---@param t lookout.comments.Tab
  ---@param s lookout.SubmissionSettle
  ---@return string? failure
  local function settle(t, s)
    local r = async.await(function(cb)
      t.h.state:settle_submission(s, cb)
    end)
    return not r.ok and result.reason(r.error) or nil
  end

  ---Settles posted: GitHub holds the review (succeed, match), so its body needs no keeping.
  ---@param t lookout.comments.Tab
  ---@param record lookout.SubmissionRecord
  local function posted(t, record)
    t.h.note_review_work()
    if record.typed == t.body then
      t.body = ""
    end
    local line = ("lookout: the review on PR #%d was posted"):format(record.pr)
    local failure = settle(t, { kind = "posted", record_id = record.id })
    if failure then
      return notify(("%s, but its record could not be settled (%s); s finishes it, posting nothing"):format(line, failure), WARN)
    end
    step(t, { kind = "clear" })
    notify(line, INFO)
    run(t, function() -- its comments are threads now; a flow of its own, so s need not wait for it
      read_threads(t)
    end)
  end

  ---Keeps `typed`, the text of a review that will not be sent, for the next submit view; what the user typed since
  ---comes first.
  ---@param t lookout.comments.Tab
  ---@param typed string
  local function keep_body(t, typed)
    if t.body == "" then
      t.body = typed
    end
  end

  ---Settles rejected, saying `line`, why nothing was posted, and with it that the record stayed when its settle
  ---failed. True once it is settled.
  ---@param t lookout.comments.Tab
  ---@param record lookout.SubmissionRecord
  ---@param line string
  ---@param level integer
  ---@return boolean
  local function rejected(t, record, line, level)
    local failure = settle(t, { kind = "rejected", record_id = record.id })
    if failure then
      line = ("%s; its record could not be settled (%s), so s asks GitHub about it again first"):format(line, failure)
    end
    notify(line, level)
    return failure == nil
  end

  ---addPullRequestReview of `plan`, whose record a won claim stored. Posted and rejected settle; any other
  ---failure leaves the outcome unknown and the record live, so the next s reconciles. Its cause (a timeout, an
  ---error of GitHub's, gh missing, a spawn error) is named after the unknown line and written to the log, so an
  ---environment problem reads as one and not only as "may have posted". Of an answer that came after the tab
  ---closed nothing is said (FR-034); one that did not post is in the log.
  ---@param t lookout.comments.Tab
  ---@param plan lookout.SubmitPlan
  ---@param record lookout.SubmissionRecord
  local function send(t, plan, record)
    step(t, { kind = "send" })
    ---@param e lookout.Error
    ---@return string
    local function cause_of(e)
      return e.kind == "submit_unknown" and e.cause or result.reason(e)
    end
    local r = async.await(function(cb)
      gh.submit_review(plan, cb)
    end, function(late)
      if not late.ok then
        ports.log(("submit of the review on PR #%d, answered after its review was closed: %s"):format(record.pr, cause_of(late.error)))
      end
    end)
    if r.ok then
      step(t, { kind = "succeed" })
      return posted(t, record)
    elseif r.error.kind == "submit_rejected" then
      step(t, { kind = "reject" })
      if rejected(t, record, result.describe(r.error), ERROR) then
        step(t, { kind = "clear" })
      end
      return
    end
    step(t, { kind = "lose" })
    local cause = cause_of(r.error)
    ports.log(("submit of the review on PR #%d: outcome unknown, the cause: %s"):format(record.pr, cause))
    notify(result.describe({ kind = "submit_unknown", pr = record.pr, cause = cause }), WARN)
  end

  ---A lost claim, in which nothing was sent. The claim's step goes by the document: unknown while a record is
  ---live in it, idle when none is. What is said goes by why the claim lost:
  ---  drafts_changed   another session changed the drafts it would have sent; a replace leaves its old record
  ---                   live, so the next s asks GitHub again
  ---  another record   its session's submission is out: named with its window
  ---  none             a replace found its old record already settled by another session
  ---@param t lookout.comments.Tab
  ---@param outcome lookout.ClaimOutcome
  local function lost(t, outcome)
    local existing = live_record(outcome.doc)
    step(t, existing and { kind = "claim_lost_record", existing = existing } or { kind = "claim_lost_none" })
    if outcome.kind == "drafts_changed" then
      local next_s = existing and "s asks GitHub about it again, then sends them as they are now" or "s shows them again"
      return notify(("lookout: the drafts changed in another session before the review was sent, so nothing was sent; %s"):format(next_s), WARN)
    elseif existing then
      return say_pending(existing.pr, existing.settle_until)
    end
    notify("lookout: another session settled the recorded review meanwhile, so nothing was sent; s shows the drafts still pending", WARN)
  end

  ---Claims `claim`; a won claim sends `plan`, a lost or failed one ends the press. The claim's kind names its
  ---steps: a new one won is `record`, and failed takes none (the press ends where it began); a replace won is
  ---`replaced`, failed `reconcile_failed`.
  ---@param t lookout.comments.Tab
  ---@param claim lookout.SubmissionClaim
  ---@param plan lookout.SubmitPlan
  local function claim_and_send(t, claim, plan)
    local replacing = claim.kind == "replace"
    local r = async.await(function(cb)
      t.h.state:claim_submission(claim, cb)
    end)
    if not r.ok then
      if replacing then
        step(t, { kind = "reconcile_failed" })
      end
      return report(r.error)
    end
    if r.value.kind ~= "claimed" then
      return lost(t, r.value)
    end
    step(t, { kind = replacing and "replaced" or "record" })
    send(t, plan, claim.record)
  end

  ---confirm: plans the tab's drafts with the chosen event and body, claims a new record and sends. The target
  ---may have been read again since the event was offered: one it no longer takes claims and sends nothing.
  ---@param t lookout.comments.Tab
  ---@param choice lookout.PermittedEvent
  ---@param body string
  local function send_new(t, choice, body)
    local pr = t.h.target.pr
    local login = current_login()
    if not login.ok then
      return report(login.error)
    end
    local at = submit.review_at(pr, login.value)
    if not at.ok then
      return report(at.error)
    end
    local placeable = placeable_of(pr)
    if not placeable.ok then
      return report(placeable.error)
    end
    if not submit.permitted_for(t.h.target, login.value, choice.event) then
      local event = choice.event:lower():gsub("_", " ")
      return notify(("lookout: PR #%d no longer takes the chosen event (%s), so nothing was sent; s offers what it takes now, your text kept"):format(pr.number, event), WARN)
    end
    local doc = doc_to_send(t)
    local plan = submit.plan(live_values(doc.drafts), placeable.value, choice, body, at.value)
    local record = submit.record_of(ports.new_id(), plan, doc, ports.now(), ports.config.timeouts.submit_ms)
    claim_and_send(t, { kind = "new", record = record }, plan)
  end

  ---Past the window with no review found, `old` becomes what submit.replacement answers: replaced in one
  ---claim and its drafts sent once; settled rejected, nothing posted and every draft and its text kept, when the
  ---target no longer offers its event or gh is logged in as someone else; or left live when the drafts cannot be
  ---placed or the login not read. It is asked first without the
  ---placeable lines, so they are read only when its answer needs them, and again with the document (its
  ---drafts on the head's lines) and clock as the reads ended.
  ---@param t lookout.comments.Tab
  ---@param old lookout.SubmissionRecord
  local function replace(t, old)
    local login = current_login()
    if not login.ok then
      step(t, { kind = "reconcile_failed" })
      return report(login.error)
    end
    local id = ports.new_id()
    ---@param doc lookout.ReviewDoc
    ---@param placeable lookout.Result<lookout.submit.Placeable>?
    ---@return lookout.Replacement
    local function ask(doc, placeable)
      return submit.replacement({
        target = t.h.target,
        old = old,
        viewer = login.value,
        doc = doc,
        placeable = placeable,
        id = id,
        now = ports.now(),
        submit_ms = ports.config.timeouts.submit_ms,
      })
    end
    local answer = ask(assert(doc_of(t), "a review tab's document is loaded"), nil)
    if answer.kind == "needs_placeable" then
      local placeable = placeable_of(t.h.target.pr)
      answer = ask(doc_to_send(t), placeable)
    end
    if answer.kind == "replace" then
      return claim_and_send(t, answer.claim, answer.plan)
    end
    step(t, { kind = "reconcile_failed" })
    if answer.kind == "unplaceable" then
      return report(answer.error)
    end
    assert(answer.kind ~= "needs_placeable", "submit.replacement asked again for the placeable lines it was given")
    keep_body(t, old.typed)
    local why = answer.kind == "unofferable" and "this PR no longer takes its event"
      or ("it was written as @%s, while gh is now logged in as @%s"):format(old.login, login.value)
    rejected(t, old, ("lookout: the review recorded for PR #%d never reached GitHub and %s, so it was not sent; its drafts stay pending"):format(old.pr, why), WARN)
  end

  ---s with a live record (AS-051): the viewer's reviews first. A match settles posted; no match ends
  ---inside the record's window (nothing sent) or, past it, replaces the record. While one of the reviews could
  ---not be read and may be it, nothing is sent and the record stays: it could be posted twice.
  ---@param t lookout.comments.Tab
  ---@param record lookout.SubmissionRecord
  local function reconcile(t, record)
    local queried_at = ports.now()
    local r = async.await(function(cb)
      gh.my_reviews(record.pr, record.login, cb)
    end)
    if not r.ok then
      step(t, { kind = "reconcile_failed" })
      return report(r.error)
    end
    local found = submit.match(record, r.value)
    if found.kind == "posted" then
      step(t, { kind = "match" })
      return posted(t, record)
    elseif found.kind == "unsure" then
      step(t, { kind = "reconcile_failed" })
      local which = found.unread == 1 and "one of your reviews" or ("%d of your reviews"):format(found.unread)
      return notify(("lookout: %s on PR #%d could not be read and may be the one sent before, so nothing was sent; look at the PR on GitHub (:Lookout log says what could not be read)"):format(which, record.pr), WARN)
    end
    local unmatched = unmatched_step(t, queried_at)
    if unmatched.next == "replace" then
      return replace(t, unmatched.state.record)
    end
    say_pending(record.pr, unmatched.state.wait_until)
  end

  ---s with no live record: the submit view, offering the events allowed and the drafts as a plan of them
  ---splits (placement depends on neither event nor body).
  ---@param t lookout.comments.Tab
  local function open_submit(t)
    local h, pr = t.h, t.h.target.pr
    local login = viewer_login()
    if not login.ok then
      return report(login.error)
    end
    local at = submit.review_at(pr, login.value)
    if not at.ok then
      return report(at.error)
    end
    local events = submit.allowed_events(h.target, login.value)
    if #events == 0 then
      return
    end
    local placeable = placeable_of(pr)
    if not placeable.ok then
      return report(placeable.error)
    end
    local doc = doc_to_send(t)
    if t.submission.kind == "running" then
      return -- an earlier s opened a view, already confirmed: a second would offer what is being sent
    end
    local plan = submit.plan(live_values(doc.drafts), placeable.value, events[1], "", at.value)
    local model = {
      pr = pr.number,
      events = events,
      inline = vim.tbl_map(function(thread)
        return live_value(doc.drafts, thread.draft_id)
      end, plan.inline),
      to_body = plan.to_body,
      body = t.body,
    }
    view.submit.open(h.tab, model, {
      confirm = function(choice, body)
        self:confirm(h.tab, choice, body)
      end,
      cancel = function(body)
        t.body = body
      end,
    })
  end

  -- Local notes (FR-058, FR-107) ------------------------------------------------------------------------------

  ---y: every note as markdown into the unnamed register. In the review of a commit or a catch-up, whose notes
  ---are on the commit reviewed (a catch-up's last), the notes are first brought to that commit by where the
  ---tab's Placements stand them (notes.follow): the moved ones are stored there too, and the message counts
  ---those whose drift could not be read. Notes of the other reviews are copied as stored: a branch review's
  ---stored range already follows the working tree, and a PR's comments are drafts.
  ---@param t lookout.comments.Tab
  local function copy_notes(t)
    local origin = compose_core.origin(t.h.target)
    local head = origin.kind == "note" and origin.rev.kind == "commit" and origin.rev.sha or nil
    local placed = head and placed_items(t).notes
    -- the document as it is now, which the placements were answered from: an edit made meanwhile is copied
    local list = live_values(assert(doc_of(t), "a review tab's document is loaded").notes)
    if #list == 0 then
      return notify("lookout: no local notes to copy", INFO)
    end
    local copy = placed and notes.follow(list, placed, head) or { notes = list, changes = {}, unread = 0 }
    vim.fn.setreg('"', notes.markdown(copy.notes))
    local line = ("lookout: copied %d local note%s as markdown"):format(#list, #list == 1 and "" or "s")
    if copy.unread == 0 then
      notify(line, INFO)
    else
      local one = copy.unread == 1
      notify(("%s; %d could not be placed on commit %s (%s code could not be read), so %s copied as outdated, at the lines %s written on"):format(
        line, copy.unread, head:sub(1, 7), one and "its" or "their", one and "it is" or "they are", one and "it was" or "they were"
      ), WARN)
    end
    if #copy.changes > 0 then
      apply(t, copy.changes)
    end
  end

  -- Fan-out ---------------------------------------------------------------------------------------------------

  ---Every change of the tab's document or threads (AD-24).
  ---@param t lookout.comments.Tab
  ---@param why lookout.ReviewStateWhy
  local function on_change(t, why)
    if tabs[t.h.tab] ~= t then
      return
    end
    if why == "reloaded" then
      run(t, function()
        read_threads(t)
      end)
    end
    run(t, function()
      draw_signs(t)
    end)
  end

  -- Public ----------------------------------------------------------------------------------------------------

  function self:attach(h)
    local t = { h = h, submission = { kind = "resting" }, body = "", reads = { started = 0, taken = 0 }, answered = 0, unread = 0, replying = {}, toggling = {}, signed = {}, drawing = 0 }
    local unsubscribe_state = h.state:subscribe(function(_, why)
      on_change(t, why)
    end)
    local unsubscribe_items = h.on_panel_item(function(action)
      if action.kind == "thread" then
        self:open_thread(h.tab, action.id)
      elseif action.kind == "draft" then
        self:edit(h.tab, action.id)
      end
    end)
    function t.unsubscribe()
      unsubscribe_state()
      unsubscribe_items()
    end
    tabs[h.tab] = t
    run(t, function()
      read_threads(t)
    end)
    run(t, function()
      draw_signs(t)
    end)
  end

  function self:compose(tab, req, at)
    local t = tab_of(tab)
    if t then
      run(t, function()
        compose(t, req, at)
      end)
    end
  end

  function self:edit(tab, draft_id)
    local t = tab_of(tab)
    if not t then
      return
    end
    local doc = doc_of(t)
    if not doc then
      return
    end
    local d = live_value(doc.drafts, draft_id)
    if d then
      return compose_draft(t, d, here(), true)
    end
    local n = live_value(doc.notes, draft_id)
    if n then
      compose_note(t, n, here(), true)
    end
  end

  function self:to_file(tab, draft_id)
    local t = tab_of(tab)
    if not t then
      return
    end
    local doc = doc_of(t)
    if doc and live_value(doc.notes, draft_id) then
      return notify("lookout: C makes a file comment of an outdated draft; this is a local note", WARN)
    end
    local d = doc and live_value(doc.drafts, draft_id)
    if not d then
      return
    elseif d.kind == "file" then
      return notify("lookout: this draft is a comment on the whole file already", WARN)
    end
    local at = here()
    run(t, function()
      local placed = vim.iter(placed_items(t).drafts):find(function(p)
        return p.draft.id == draft_id
      end)
      if not placed or placed.kind ~= "lines" then
        return -- deleted or turned into one meanwhile
      elseif placed.relocation.kind ~= "outdated" then
        return notify("lookout: this draft still stands on its lines, so it stays there; C makes a file comment of an outdated one", WARN)
      end
      compose_draft(t, drafts.to_file(placed.draft, t.h.target.pr.head_oid), at, false)
    end)
  end

  function self:save(tab, draft)
    local t = tab_of(tab)
    if t then
      apply(t, { { kind = "put_draft", draft = draft } }, t.h.note_review_work)
    end
  end

  function self:discard(tab, draft_id)
    local t = tab_of(tab)
    if not t then
      return
    end
    local doc = doc_of(t)
    if not doc then
      return
    end
    local note = live_value(doc.notes, draft_id)
    apply(t, { note and { kind = "delete_note", id = draft_id } or { kind = "delete_draft", id = draft_id } })
  end

  function self:threads_at(tab, path, line, in_buffer)
    local t = tab_of(tab)
    return t and threads.at_line(t.h.state:threads(), path, line, in_buffer) or {}
  end

  function self:peek(tab, path, at, in_buffer)
    local found = self:threads_at(tab, path, at.line, in_buffer)
    if #found == 0 then
      return ports.hover()
    end
    view.thread.peek(found, at)
  end

  function self:open_thread(tab, thread_id)
    local t = tab_of(tab)
    if not t then
      return
    end
    local thread = find_thread(t.h.state:threads(), thread_id)
    if not thread then
      return
    end
    local doc = doc_of(t)
    local kept = doc and live_value(doc.refused, thread_id)
    local reply = kept and { kind = "restore", text = kept.text } or LEAVE
    view.thread.show(tab, { thread = thread, markdown = threads.markdown(thread), reply = reply }, {
      send = function(text)
        return self:reply(tab, thread_id, text)
      end,
      toggle_resolved = function()
        self:toggle_resolved(tab, thread_id)
      end,
      discard = function()
        drop_refused(t, thread_id)
      end,
    })
  end

  function self:reply(tab, thread_id, text)
    local t = tab_of(tab)
    if not t then
      return false
    end
    local started = run_once(t, t.replying, thread_id, function()
      local r = async.await(function(cb)
        gh.reply(thread_id, text, cb)
      end, function(late)
        reply_answered_late(t, thread_id, text, late)
      end)
      -- before anything is drawn or said, either of which may close the tab
      store_reply(t, thread_id, text, r, report_unsaved)
      if r.ok then
        t.answered = t.answered + 1
        t.h.state:set_threads(with_thread(t.h.state:threads(), thread_id, function(th)
          return threads.with_reply(th, r.value)
        end))
        update_thread(t, thread_id, { kind = "posted", text = text })
        return t.h.note_review_work()
      end
      report(r.error)
      update_thread(t, thread_id, { kind = "restore", text = text })
    end)
    if not started then
      notify("lookout: the last reply to this thread is still being sent, so this one was not; send it once GitHub has answered", WARN)
    end
    return started
  end

  function self:toggle_resolved(tab, thread_id)
    local t = tab_of(tab)
    if not t then
      return
    end
    local thread = find_thread(t.h.state:threads(), thread_id)
    if not thread then
      return
    end
    local started = run_once(t, t.toggling, thread_id, function()
      local r = async.await(function(cb)
        gh.set_resolved(thread_id, not thread.resolved, cb)
      end)
      if r.ok then
        t.answered = t.answered + 1
        t.h.state:set_threads(with_thread(t.h.state:threads(), thread_id, function(th)
          return vim.tbl_extend("force", th, { resolved = r.value })
        end))
        return update_thread(t, thread_id, LEAVE)
      end
      report(r.error)
      -- the state GitHub has (AS-041), read in a flow of its own: GitHub answered, so the next toggle may go
      run(t, function()
        read_threads(t)
        update_thread(t, thread_id, LEAVE)
      end)
    end)
    if not started then
      notify("lookout: GitHub has not answered the last resolve or unresolve of this thread yet, so nothing was sent", WARN)
    end
  end

  function self:submit(tab)
    local t = tab_of(tab)
    if not t then
      return
    end
    local doc = doc_of(t)
    if not (doc and t.h.target.pr) or t.submission.kind == "running" then
      return
    end
    local record = live_record(doc)
    if not record then
      return run(t, function()
        open_submit(t)
      end)
    end
    submission(t, function()
      step(t, { kind = "retry", record = record })
      reconcile(t, record)
    end)
  end

  function self:confirm(tab, choice, body)
    local t = tab_of(tab)
    if not t then
      return
    end
    t.body = body -- the view that held it is closed: kept until a review holding it is posted
    local doc = doc_of(t)
    if not (doc and t.h.target.pr) or t.submission.kind == "running" then
      return
    end
    -- A record went live since the view opened (a reload brought another session's): a new claim would
    -- lose to it, so nothing is claimed and the next s reconciles it.
    local record = live_record(doc)
    if record then
      return say_pending(record.pr, record.settle_until)
    end
    submission(t, function()
      send_new(t, choice, body)
    end)
  end

  function self:copy_notes(tab)
    local t = tab_of(tab)
    if t and doc_of(t) then
      run(t, function()
        copy_notes(t)
      end)
    end
  end

  return self
end

return M
