-- orchestrator/comments: the drafts, threads, refused replies and local notes of every review tab, and its submission
-- (AD-1, AD-5, AD-6, AD-20, AD-24; LC-1; FR-039, FR-050 to FR-058, FR-102, FR-105, FR-107).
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
--   submission   s and its confirm: orchestrator/comments_submission, one per tab.
--   copy_notes   y: every local note as markdown into the unnamed register; in the review of a commit or a
--                catch-up, a note whose lines moved to the commit reviewed (a catch-up's last) is copied, and
--                written back, at its new lines; one whose drift cannot be read is outdated, copied at the
--                lines it was written on, and the message counts it.

local async = require("lookout.async")
local compose_core = require("lookout.core.compose")
local drafts = require("lookout.core.drafts")
local notes = require("lookout.core.notes")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local text = require("lookout.core.text")
local threads = require("lookout.core.threads")

local comments_reads = require("lookout.orchestrator.comments_reads")
local comments_submission = require("lookout.orchestrator.comments_submission")

local M = {}

local ERROR, WARN, INFO = vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO

---The reply area as the user left it.
---@type lookout.ReplyArea
local LEAVE = { kind = "leave" }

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

---One attached review tab.
---@class lookout.comments.Tab
---@field h lookout.ReviewHandle
---@field log fun(line: string)                     the Session's log: given each defect in a flow of the tab
---@field submission lookout.comments_submission.Submission
---@field reads { started: integer, taken: integer } the reads of the threads: how many were started, and which was
---                                                 the last whose answer was taken
---@field answered integer                          the replies and resolve toggles GitHub has done
---@field unread integer                            how many threads the last warning said could not be read
---@field replying table<string, true>              the threads with a reply in flight, by id
---@field toggling table<string, true>              the threads with a resolve toggle in flight, by id
---@field signed table<lookout.RepoPath, true>       the paths whose signs are drawn
---@field drawing integer                           the latest sign drawing started
---@field unsubscribe fun()

---Starts a flow of the tab: it ends with the tab, and a defect in it is logged and surfaces. `ended` runs when the flow
---returns or raises, not when it ends with its tab.
---@param t lookout.comments.Tab
---@param fn fun()
---@param ended fun()?
local function run(t, fn, ended)
  async.view(t.h.current, function()
    fn()
    if ended then
      ended()
    end
  end, { log = t.log, on_defect = ended })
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
  local reads = comments_reads.new(objects)
  ---@type lookout.CommentsOrchestrator
  local self = {}

  ---Shows the failure of a user action, every time; an object_missing too, which the ObjectStore only logs.
  ---@param e lookout.Error
  local function report(e)
    notify(result.describe(e), ERROR)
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

  ---Applies `changes` to the tab's document; `after` runs once they are stored. Both that and a save that failed,
  ---which is said, come also when the tab closed meanwhile: what the user wrote is then stored, or nowhere.
  ---@param t lookout.comments.Tab
  ---@param changes lookout.DocChange[]
  ---@param after fun()?
  local function apply(t, changes, after)
    t.h.state:apply(changes, function(r)
      if not r.ok then
        report(r.error)
      elseif after then
        after()
      end
    end)
  end

  -- Reads ---------------------------------------------------------------------------------------------------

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
      local live = doc and review_doc.live_value(doc.notes, n.id) or n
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
      local r = reads.file_lines(origin, req.side or "RIGHT", req.path)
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
    local changes = threads.forget_refused(doc_of(t), id)
    if #changes > 0 then
      apply(t, changes)
    end
  end

  ---Stores what the answer `r` to the reply `text` leaves in the document, with the tab open or closed: the text is
  ---the user's. `after` hears how the save went, when there is one.
  ---@param t lookout.comments.Tab
  ---@param id string  the thread's
  ---@param text string
  ---@param r lookout.Result<lookout.ThreadComment>
  ---@param after lookout.Callback<lookout.ReviewDoc>
  local function store_reply(t, id, text, r, after)
    local changes = threads.after_reply(doc_of(t), id, text, r)
    if #changes > 0 then
      t.h.state:apply_owed(changes, after)
    end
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
    local thread = threads.find(t.h.state:threads(), id)
    if thread and t.h.current() then
      view.thread.update(t.h.tab, { thread = thread, markdown = threads.markdown(thread), reply = reply })
    end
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
    local list = review_doc.live(assert(doc_of(t), "a review tab's document is loaded").notes)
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
        line, copy.unread, text.short_sha(assert(head, "only notes brought to a commit go unread")), one and "its" or "their", one and "it is" or "they are", one and "it was" or "they were"
      ), WARN)
    end
    if #copy.changes > 0 then
      apply(t, copy.changes)
    end
  end

  local submissions = comments_submission.new({
    gh = gh,
    open = view.submit.open,
    placeable_of = reads.placeable_of,
    notify = notify,
    report = report,
    log = ports.log,
    now = ports.now,
    new_id = ports.new_id,
    submit_ms = ports.config.timeouts.submit_ms,
  })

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
    local t = { h = h, log = ports.log, reads = { started = 0, taken = 0 }, answered = 0, unread = 0, replying = {}, toggling = {}, signed = {}, drawing = 0 }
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
    t.submission = submissions({
      h = h,
      placed_drafts = function()
        return placed_items(t).drafts
      end,
      run = function(fn, ended)
        run(t, fn, ended)
      end,
      read_threads = function()
        read_threads(t)
      end,
    })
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
    local d = review_doc.live_value(doc.drafts, draft_id)
    if d then
      return compose_draft(t, d, here(), true)
    end
    local n = review_doc.live_value(doc.notes, draft_id)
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
    if doc and review_doc.live_value(doc.notes, draft_id) then
      return notify("lookout: C makes a file comment of an outdated draft; this is a local note", WARN)
    end
    local d = doc and review_doc.live_value(doc.drafts, draft_id)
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
    local note = review_doc.live_value(doc.notes, draft_id)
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
    local thread = threads.find(t.h.state:threads(), thread_id)
    if not thread then
      return
    end
    local doc = doc_of(t)
    local kept = doc and review_doc.live_value(doc.refused, thread_id)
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
        t.h.state:set_threads(threads.with_reply(t.h.state:threads(), thread_id, r.value))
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
    local thread = threads.find(t.h.state:threads(), thread_id)
    if not thread then
      return
    end
    local started = run_once(t, t.toggling, thread_id, function()
      local r = async.await(function(cb)
        gh.set_resolved(thread_id, not thread.resolved, cb)
      end)
      if r.ok then
        t.answered = t.answered + 1
        t.h.state:set_threads(threads.with_resolved(t.h.state:threads(), thread_id, r.value))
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
    if t then
      t.submission.press()
    end
  end

  function self:confirm(tab, choice, body)
    local t = tab_of(tab)
    if t then
      t.submission.confirm(choice, body)
    end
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
