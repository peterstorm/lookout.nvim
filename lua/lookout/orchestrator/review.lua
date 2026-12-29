-- orchestrator/review: the review tab (AD-1, AD-20, AD-24, AD-25; FR-030 to FR-040, FR-063, FR-064).
-- Types: lookout.ReviewOrchestrator, lookout.ReviewDeps, lookout.ReviewPorts, lookout.ReviewHandle
-- (types/review.lua, CT-5). One per Session. Every public method returns at once; the work runs in view
-- flows (async.view) on the tab's lookout.Token, so work for a closed tab ends at the await it is at, before
-- it draws or says anything (NFR-006, FR-031, tests/matrix/stale_work_spec.lua). No code here checks it.
--
-- This module holds the tabs: what each shows, what draws it and which of its loads wins. Its parts, which nothing
-- else requires (ADR-0035):
--   review_reads     what a tab reads of its target: the span, the files, a commit's or the interdiff's, an edit's
--   review_checkout  the checkout an open PR is reviewed in
--   review_loads     which of a tab's loads is the latest
--   review_record    a tab's reviewed head, read and recorded
--   review_edits     a branch review's edits, taken one after another
--   review_links     gx and gF
--   review_pick      :Review pick
--
--   open(request, at?)   for the default target of a Session without a good index, a manual refresh first:
--                        that target is my branch's open PR. A refresh that cannot read the PRs opens the
--                        branch review or catch-up all the same, saying so in one WARN line; a Session with
--                        no GitHub index at all (a quiet failure) says nothing. Then
--                        targets:resolve; for an open PR, whether the user's checkout holds its branch
--                        (checked out, with the divergence) or not (snapshot; another repository's PR also
--                        when the checkout lacks a commit of it: the branch may only share its name); the
--                        tab's ReviewState
--                        (deps.states) loaded; only then a new tab (an unresolvable request or an
--                        unloadable state opens none and says why once), with the tab's one Placements
--                        (deps.placements, FR-020); on_open subscribers get the ReviewHandle, whose
--                        `placements` offers that one's `placed` alone; the reviewed head (open PRs,
--                        AD-20); the span the files run between and the files, with generated flags;
--                        then the first file (or `at`),
--                        its base and head read in parallel; only then the panel (it never claims a
--                        count it has not read: files that cannot be read leave its header alone), so
--                        it appears beside the file, never beside an empty pane (a review that is rebuilt,
--                        see refresh, draws its panel first: its pane already shows a file).
--                        A branch review's notes whose code moved since they were stored are put at their new
--                        lines before the panel draws (FR-107).
--   dispatch(tab, ...)   review_core.decide, then its effects in order, in one view flow, until one fails
--                        or is superseded: a <Space> whose save fails records nothing and stays on its file,
--                        and a narrow, widen or interdiff changes the view, its files and its diffs together
--                        once they are read (enter_view), or nothing at all; the pane follows (follow_view):
--                        the file it had, as that view has it, else the view's first, else none. A key whose
--                        effects open a file claims the pane when it is pressed, so a later key's file wins
--                        over one still on its way; when they also redraw the panel (<Space>), the panel cursor is on that
--                        file at the first redraw. gx
--                        (browse) builds its URL here: DecideCtx has no repository; <CR> on the
--                        target's identity or byline line is gx too, opening the target (AS-024).
--                        <CR> on the panel line of the file the pane already shows moves the pane to
--                        that file's next change after the pane's line, wrapping to the first, so
--                        repeated <CR> walks its changes (AS-024). The pane's line is the one Review
--                        last put it at, or saw in a key pressed in the pane: the view port's cursor
--                        is the panel's while <CR> is pressed there, and ]c / [c never reach Review. A file
--                        the pane still has from another view, this one's being read or unreadable, is opened in
--                        this one instead: its lines are that view's.
--                        A key pressed in the split's base window acts at the head's line the base line is, or
--                        was; gx there opens the base's own page.
--   refresh (R)          the Session refreshed, the PR resolved again (adopt) and the state reloaded. The
--                        same PR at the same state, head and base keeps the review, its description taken
--                        anew; another head, state or base, or files that could not be read, rebuilds it: a
--                        new Review whose files are read before anything is drawn. Of two loads of one tab
--                        the later wins, whichever ends last, and of two R the later one asked. When the new
--                        one cannot be read the tab shows its header alone, an empty pane beside it: nothing of
--                        the head before it is left to comment on. The next R shows the file it had again.
--   close(tab)           keys detached from every buffer the tab attached, the state closed, the PR's
--                        pin released and its private checkout offered for removal (checkouts:release),
--                        the tab closed.
--   worktree(tab)        Checkouts:create as the read inside objects:read_objects(need.pr(n)), then the
--                        same tab reopened `checked out · private`; a failure is one message and the
--                        snapshot review stays. An R taken meanwhile keeps what it brought, in that checkout; one
--                        that found the PR no longer open ends it with a message.
--   note_review_work     review work was stored: the tab's recorder records the loaded head, once per head.
--   buf_changed(bufnr)   a branch review's edited file: BranchReview's diff and relocations, applied
--                        through the state, the notes placed on the new content, the panel and pane
--                        redrawn (FR-064): a note BranchReview moved is listed moved (↷), one whose code
--                        the edit rewrote outdated.
--   reload_state(tab)    state:reload (FocusGained, AD-4); the state's subscriber redraws. It and R
--                        have the Placements forget the unreadable item drifts once, as they start, so the
--                        next placement reads each again: in an R that rebuilds the review, the
--                        one on the span it loads; in any other R, and here, the one the state's
--                        "reloaded" draws. R does not forget them again at its "reloaded": the span it
--                        loaded may just have read them, and each would be read a second time.
--
-- The lease (AD-22): Targets answers a target with the lease of the pin it took. The tab holds it until close,
-- and every open that ends before its tab exists releases it: where it fails, or by the await's dispose and
-- async.on_stale when it goes stale. `R` resolves the PR again and releases that lease at once, by dispose
-- when the tab closed meanwhile: the tab keeps its own. Only a PR's resolution pins.
--
-- Spans (core/review_span): the whole target's, a narrowed view's of its commit's own diff, the interdiff's from
-- the reviewed head. Every object read runs through objects:reads(span.need). A failure is one line through
-- `notify` at ERROR, at every key or command it ends; an object_missing too, which the ObjectStore only logs
-- (FR-074).
--
-- What the tab has read of its target is one value, `loaded` (core/review_loaded), and `loads` (review_loads) says
-- which of its loads wins (ADR-0034). After an await a flow asks its load before it uses either.
--
-- Placements: the stored drafts and notes stand on the whole target's span, whatever view is current.
-- Review tells the tab's Placements that span each time it loads the target, before it reads the span's
-- files, and draws the panel from what it answers. So when those files cannot be read, Placements is on the
-- new span while the tab has no files. A span that cannot itself be read
-- is not told: placements stay on the one before it. The ReviewHandle offers `placed` alone, so nothing else
-- sets the span; item drifts, their reads and their one warning are Placements' (orchestrator/placements).

local async = require("lookout.async")
local index_machine = require("lookout.core.index_machine")
local inline = require("lookout.core.inline")
local need = require("lookout.core.object_need")
local pane_file = require("lookout.core.pane_file")
local panel = require("lookout.core.panel")
local placement = require("lookout.core.placement")
local placement_span = require("lookout.core.placement_span")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_core = require("lookout.core.review")
local review_files = require("lookout.core.review_files")
local review_loaded = require("lookout.core.review_loaded")
local target_core = require("lookout.core.target")

local review_checkout = require("lookout.orchestrator.review_checkout")
local review_edits = require("lookout.orchestrator.review_edits")
local review_links = require("lookout.orchestrator.review_links")
local review_loads = require("lookout.orchestrator.review_loads")
local review_pick = require("lookout.orchestrator.review_pick")
local review_reads = require("lookout.orchestrator.review_reads")
local review_record = require("lookout.orchestrator.review_record")

local M = {}

local ERROR, WARN = vim.log.levels.ERROR, vim.log.levels.WARN

---The actions Review handles (every other key is the file pane's, Comments', History's or the help
---view's).
local ACTIONS = {
  "toggle_viewed", "open", "widen", "toggle_layout", "expand_diff", "next_file", "prev_file",
  "next_unviewed", "goto_worktree", "browse", "refresh", "interdiff", "close",
}

---A buffer the tab attached to its keys: the kind it is shown as and the target kind it was attached
---under (a rebuilt review of another kind attaches it again, so the keys follow the target).
---@class lookout.review.Attached
---@field buf_kind lookout.ReviewBufKind
---@field target lookout.ReviewTargetKind

---What the pane shows: the file, the span its lines were read over (another view's until the file of the view
---just entered is read, or when it cannot be), and where the pane's cursor and changes are, in the
---pane's own lines.
---@class lookout.review.Shown
---@field file lookout.PaneFile
---@field span lookout.ReviewSpan
---@field stops lookout.PaneStop[]
---@field line integer   the pane's cursor line as the pane last put it there or Review saw it in a pane key
---@field head integer   the buffer holding its head
---@field base integer?  the split's base buffer

---One review tab.
---@class lookout.review.Tab
---@field page integer
---@field key table                                       its Generations key
---@field live lookout.Token
---@field release lookout.Lease                         lets go of what its target's resolution pinned
---@field state lookout.ReviewState
---@field handle lookout.ReviewHandle
---@field placements lookout.Placements                     the whole of it; the handle offers `placed` alone
---@field review lookout.Review
---@field loaded lookout.review_loaded.Loaded               what is read of its target, and the current view's diffs
---@field loads lookout.review_loads.Loads                  which of its loads wins
---@field follow lookout.RepoPath?                        the file a dispatch that redraws the panel opens:
---                                                       the panel cursor goes to its line at the next draw
---@field description string[]
---@field lines lookout.PanelLine[]
---@field attached table<integer, lookout.review.Attached>
---@field shown lookout.review.Shown?
---@field was_shown lookout.RepoPath?                      the file the pane had before it was emptied
---@field edited fun(snap: lookout.BufferSnapshot)       takes an edit of a branch review's file (review_edits)
---@field recorder lookout.review_record.Recorder         its reviewed head
---@field placed lookout.PlacedItems                      as the Placements last answered: what the panel lists
---@field items { fn: fun(action: lookout.PanelAction) }[]
---@field unsubscribe fun()

---The whole target's view: its own files and diffs.
local WHOLE = result.ok({
  files = function(whole)
    return whole.files
  end,
})

-- Pure ----------------------------------------------------------------------------------------------------

---@param op string
---@param detail string
---@return lookout.Error
local function local_failed(op, detail)
  return { kind = "local_failed", op = op, detail = detail }
end

---The line of the version reviewed that the change after the pane's line starts at, wrapping to the first; nil for a
---file without one.
---@param shown lookout.review.Shown
---@return integer?
local function next_change(shown)
  local stop = pane_file.next_stop(shown.stops, shown.line)
  return stop and stop.version
end

---The open PRs could not be read, so `:Review` alone cannot know my branch's: what it reviews instead may
---not be what was meant.
---@param e lookout.Error
---@return string
local function prs_unread(e)
  return ("lookout: the open PRs could not be read (%s), so this may not be your branch's PR; :Review <number> opens one"):format(result.reason(e))
end

-- Shell ---------------------------------------------------------------------------------------------------

---Gives the tab's review `files`, each with its GitHub thread count from the tab's state.
---@param t lookout.review.Tab
---@param files lookout.FileEntry[]
local function take_files(t, files)
  t.review = review_core.with_files(t.review, review_files.with_threads(files, t.state:threads()))
end

---@param deps lookout.ReviewDeps
---@param ports lookout.ReviewPorts
---@return lookout.ReviewOrchestrator
function M.new(deps, ports)
  local view, keys, notify, log = ports.view, ports.keys, ports.notify, ports.log
  local objects, targets, session, checkouts = deps.objects, deps.targets, deps.session, deps.checkouts
  local gens = async.Generations.new()
  local tabs = {} ---@type table<integer, lookout.review.Tab>
  local subscribers = {} ---@type { fn: fun(h: lookout.ReviewHandle) }[]

  ---@type lookout.ReviewOrchestrator
  local self = {} ---@diagnostic disable-line: missing-fields

  ---The missing objects each flow has shown. A flow is one user action, and two of its reads may miss one object.
  local missed = setmetatable({}, { __mode = "k" }) ---@type table<thread, table<string, true>>

  ---Shows the failure of a user action, every time; an object several reads of one action miss, once in it.
  ---@param e lookout.Error
  local function report(e)
    local flow = coroutine.running()
    if e.kind == "object_missing" and flow then
      local shown = missed[flow] or {}
      if shown[e.sha] then
        return
      end
      shown[e.sha], missed[flow] = true, shown
    end
    notify(result.describe(e), ERROR)
  end

  ---Awaits `start` and shows its failure once.
  ---@param start fun(cb: lookout.Callback<any>)
  ---@param dispose fun(late: lookout.Result<any>)?  hears an answer that came after the tab closed
  ---@return boolean ok
  local function settle(start, dispose)
    local got = async.await(start, dispose)
    if not got.ok then
      report(got.error)
    end
    return got.ok
  end

  local checkout = review_checkout.new(objects, ports.git)
  local reads = review_reads.new({
    objects = objects,
    branch = deps.branch,
    git = ports.git,
    read_file = ports.read_file,
    snapshot = view.snapshot,
    lockfiles = ports.config.generated.lockfiles,
  })
  local links = review_links.new({
    objects = objects,
    session = session,
    lines = reads.lines,
    snapshot = view.snapshot,
    goto_worktree = view.goto_worktree,
    open_url = ports.open_url,
    notify = notify,
    report = report,
  })

  ---Reloads the tab's state (AD-4); the state's subscriber redraws.
  ---@param t lookout.review.Tab
  local function reload(t)
    settle(function(cb)
      t.state:reload(cb)
    end)
  end

  ---Awaits the target `request` names; the pin it took is released when the flow ends stale here.
  ---@param request lookout.TargetRequest
  ---@return lookout.Result<lookout.ResolvedTarget>
  local function resolve(request)
    return async.await(function(cb)
      targets:resolve(request, cb)
    end, function(answer)
      if answer.ok then
        local late = answer.value ---@type lookout.ResolvedTarget
        late.release()
      end
    end)
  end

  ---@param t lookout.review.Tab
  ---@return lookout.ReviewDoc
  local function doc_of(t)
    return t.state:loaded().doc
  end

  ---Attaches `bufnr` as `kind` unless it already is under the review's target kind: a review rebuilt as
  ---another kind (R on a PR merged, closed or reopened since) attaches each buffer it draws again, so
  ---the keys that apply follow the target (`i` only on an open PR).
  ---@param t lookout.review.Tab
  ---@param bufnr integer?
  ---@param kind lookout.ReviewBufKind
  local function attach(t, bufnr, kind)
    if not bufnr then
      return
    end
    local was, target = t.attached[bufnr], t.review.target.kind
    if not (was and was.buf_kind == kind and was.target == target) then
      keys.attach(t.page, bufnr, kind)
      t.attached[bufnr] = { buf_kind = kind, target = target }
    end
  end

  ---Where the current view's files are real files: a checked-out PR's checkout, a branch review's
  ---working tree, a catch-up's checkout; nil for object buffers.
  ---@param t lookout.review.Tab
  ---@return string?
  local function worktree_root(t)
    if t.review.view.kind ~= "full" then
      return nil
    end
    local target = t.review.target
    if target.kind == "open_pr" and target.mode.kind == "checked_out" then
      return target.mode.root
    elseif target.kind == "branch" then
      return target.root
    elseif target.kind == "since_last_look" then
      return session:facts().toplevel
    end
    return nil
  end

  -- Placement (AD-6) ------------------------------------------------------------------------------------------

  ---Applies working-tree notes' relocations, the ranges they move from remembered first.
  ---@param t lookout.review.Tab
  ---@param changes lookout.DocChange[]
  local function apply_relocations(t, changes)
    if #changes == 0 then
      return
    end
    t.placements:remember()
    settle(function(cb)
      t.state:apply(changes, cb)
    end)
  end

  ---A branch review's notes whose code moved in the working tree since they were stored (a commit, an
  ---edit while no review was open) put at their new lines, so `y` copies them there (FR-107). A review
  ---with no working tree has no content to follow.
  ---@param t lookout.review.Tab
  local function follow_notes(t)
    local contents, doc, changes = t.loaded.whole.contents, doc_of(t), {}
    local paths = vim.tbl_keys(contents)
    table.sort(paths)
    for _, path in ipairs(paths) do
      vim.list_extend(changes, placement.worktree_relocations(doc, path, nil, contents[path]))
    end
    apply_relocations(t, changes)
  end

  ---Takes the document's drafts and notes as the tab's Placements places them, once it has read the item
  ---drifts they need (and, before the first span is loaded, once one is). A tab that closes first is never
  ---answered: its flow stays at this await and nothing after it runs, no cleanup either.
  ---@param t lookout.review.Tab
  local function place(t)
    async.await(function(cb)
      t.placements:placed(function(p)
        t.placed = p
        cb(result.ok(nil))
      end)
    end)
  end

  -- Drawing ---------------------------------------------------------------------------------------------------

  ---Draws the panel as what is loaded allows: nothing until its files are read and placed; the header alone (the
  ---lines without a fold: every section's carry one) when they could not be. The cursor goes to the file a
  ---dispatch followed (t.follow), at the first draw after it.
  ---@param t lookout.review.Tab
  local function render_panel(t)
    local loaded = t.loaded
    if loaded.kind == "reading" or loaded.kind == "placing" then
      return
    end
    local doc, now = doc_of(t), ports.now()
    local lines = panel.render(t.review, {
      header = review_core.header(t.review, { now = now }),
      doc = doc,
      drafts = t.placed.drafts,
      outdated = vim.tbl_filter(function(p)
        return p.kind == "lines" and p.relocation.kind == "outdated"
      end, t.placed.drafts),
      threads = t.state:threads(),
      notes = t.placed.notes,
      description = t.description,
      commits = vim.tbl_map(function(c)
        return { sha = c.sha, subject = c.subject }
      end, loaded.whole and loaded.whole.commits or {}),
      expanded_diffs = loaded.view and loaded.view.diffs or {},
      now = now,
    })
    t.lines = loaded.kind == "read" and lines or vim.tbl_filter(function(l)
      return l.fold == nil
    end, lines)
    local cursor = t.follow and panel.file_row(t.lines, t.follow)
    t.follow = nil
    view.draw_panel(t.page, t.lines, cursor)
    attach(t, view.panel_buf(t.page), "panel")
    view.set_label(t.page, review_core.summary(t.review, doc))
  end

  ---Puts `shown` in the pane at `line` and attaches its buffers; a pane that refuses (a real file that
  ---cannot be read) is one local_failed message, and the tab stays. Without a line, the path the pane
  ---already shows keeps its line (file_pane carries the cursor) and another path starts at line 1.
  ---@param t lookout.review.Tab
  ---@param file lookout.PaneFile
  ---@param span lookout.ReviewSpan   the one its lines were read over
  ---@param line integer?   a line of `file.lines`
  local function present(t, file, span, line)
    local drawn, shown = pcall(view.show_file, t.page, file, t.review.layout, line)
    if not drawn then
      return report(local_failed("review.show_file", tostring(shown)))
    elseif not shown then
      return -- the tab is gone
    end
    t.shown = { file = file, span = span, line = shown.line, stops = shown.stops, head = shown.head, base = shown.base }
    attach(t, shown.head, file.kind)
    attach(t, shown.base, "object")
  end

  ---The content of `path` in the tab's working tree as last read or edited; nil for a target without one.
  ---@param t lookout.review.Tab
  ---@return fun(path: lookout.RepoPath): string[]?
  local function content_of(t)
    return function(path)
      return t.loaded.whole and t.loaded.whole.contents[path]
    end
  end

  ---The file the pane is on: the one being read for it, else the one it shows, else the one it had.
  ---@param t lookout.review.Tab
  ---@return lookout.RepoPath?
  local function pane_path(t)
    local opening = t.loads:file()
    return opening and opening.path or t.shown and t.shown.file.path or t.was_shown
  end

  ---Leaves the pane without a file, also of one still being read for it; `pane_path` remembers which it was on.
  ---@param t lookout.review.Tab
  local function empty_pane(t)
    t.was_shown = pane_path(t)
    t.loads:pane()
    if t.shown then
      t.shown = nil
      view.clear_pane(t.page)
    end
  end

  ---Shows `path` of the current view in the pane, at `line`. `claim` is the show a dispatch claimed when
  ---its key was pressed; without one the pane is claimed now. A later claim wins: an earlier one stands
  ---down.
  ---@param t lookout.review.Tab
  ---@param path lookout.RepoPath
  ---@param line integer?
  ---@param claim lookout.review_loads.Latest?
  local function show_path(t, path, line, claim)
    local entry = review_files.find(t.review.files, path)
    if not entry then
      return
    end
    claim = claim or t.loads:pane()
    if not claim() then
      return -- a later file was asked for
    end
    local root = entry.status ~= "D" and worktree_root(t) or nil -- of the view its lines are read in
    t.loads:reading_file({ path = path, line = line })
    local span = t.loaded.view.span
    local got = reads.lines(span, entry, content_of(t))
    if not claim() then
      return -- a later file was asked for
    end
    t.loads:file_read()
    if not got.ok then
      return report(got.error)
    end
    local read = got.value
    local from = { sha = span.base, path = entry.old_path or path }
    present(t, pane_file.of(path, root, span.head or span.base, from, read.base, read.head, entry.status == "D"), span, line)
  end

  ---The pane on the view the tab is in: the file it is on, as that view has it, else the view's first; a view
  ---with no file to open empties it. A file that cannot be read is said, and leaves the pane as it was.
  ---@param t lookout.review.Tab
  local function follow_view(t)
    local path = review_core.file_in_view(t.review, pane_path(t))
    if path then
      show_path(t, path)
    else
      empty_pane(t)
    end
  end

  ---Puts the review in `view` with the files `read` answers for it, all at once. A read that fails is said
  ---once and leaves the review as it was, so the same key tries again; one that a later view or a reload of
  ---the target overtook says and changes nothing. Until the target's files are read there is no other view
  ---of them to be in.
  ---@param t lookout.review.Tab
  ---@param view_asked lookout.ReviewView
  ---@param read fun(): lookout.Result   Result<lookout.review_reads.Listing>
  ---@return boolean entered
  local function enter_view(t, view_asked, read)
    if t.loaded.kind ~= "read" then
      return false
    end
    local latest = t.loads:view(view_asked)
    local got = read()
    if not latest() then
      return false
    end
    t.loads:view_read()
    if not got.ok then
      report(got.error)
      return false
    end
    local read_of = got.value ---@type lookout.review_reads.Listing
    t.loaded = review_loaded.in_view(t.loaded, read_of.own)
    t.review = review_core.with_view(t.review, view_asked, review_files.with_threads(read_of.files(t.loaded.whole), t.state:threads()))
    return true
  end

  ---Reads what the tab's target shows and draws it: the reviewed head (open PRs), the span, the files and
  ---commits, the placements, the first file in panel order (or `at`), then the panel: an empty pane gets
  ---its file before the panel appears, so the panel never shows beside an empty pane. A pane already
  ---showing a file (a rebuilt review) keeps it while the panel draws, then gets the file. A load that a
  ---later one of the same tab overtook ends at the await it is at, having changed nothing since.
  ---@param t lookout.review.Tab
  ---@param at { path: lookout.RepoPath, line: integer }?
  local function load_target(t, at)
    local latest = t.loads:target()
    local function overtaken()
      return not latest()
    end
    local target = t.review.target
    if target.kind == "open_pr" then
      t.recorder.read(overtaken)
      if overtaken() then
        return
      end
    end
    ---The files cannot be read: said once, and the panel is its header alone. What the target before this one
    ---showed goes with it, the pane's file too: a comment made there would be put on this target.
    local function unreadable(e)
      report(e)
      t.loaded = review_loaded.UNREADABLE
      t.handle.target = target
      empty_pane(t)
      render_panel(t)
    end
    local span = reads.span(target)
    if overtaken() then
      return
    elseif not span.ok then
      return unreadable(span.error)
    end
    t.placements:loaded(placement_span.of(span.value, target.pr))
    t.handle.target = target -- with the placements: until now the pane, its signs and its comments were the last one's
    local got = reads.target(target, span.value)
    if overtaken() then
      return
    elseif not got.ok then
      return unreadable(got.error)
    end
    t.loaded = review_loaded.placing(got.value)
    take_files(t, got.value.files)
    follow_notes(t)
    place(t)
    if overtaken() then
      return
    end
    t.loaded = review_loaded.placed(t.loaded)
    local first = review_core.file_in_view(t.review, at and at.path)
    local line = at and at.path == first and at.line or nil
    local rebuilt = t.shown ~= nil -- by R (adopt): the pane holds a file, so the panel waits for none
    if rebuilt then
      render_panel(t)
    end
    if first then
      show_path(t, first, line)
    elseif rebuilt then
      empty_pane(t) -- the head now loaded changes no file
    end
    if not rebuilt then
      render_panel(t)
    end
  end

  ---Takes the target run `ask` resolved (R, :Review worktree), unless a later run's was taken already. The
  ---same PR at the same state, head and base keeps the review and redraws it, the pane's file first (it is
  ---then read from the checkout the panel is about to name); while that target is still being read, its load
  ---goes on and draws it. Another head, base or state (open to merged or closed, or back), or files that
  ---could not be read, is a new Review (its reviewed head read again, AD-20; the panel it had stays until
  ---the new one's files are read), the user's layout and folds kept.
  ---@param t lookout.review.Tab
  ---@param ask integer
  ---@param fresh lookout.ReviewTarget
  ---@return boolean taken
  local function adopt(t, ask, fresh)
    if not t.loads:take(ask) then
      return false
    end
    local old, path = t.review, pane_path(t)
    t.description = panel.description(fresh)
    local same = fresh.kind == old.target.kind
      and vim.deep_equal(target_core.side_commits(fresh), target_core.side_commits(old.target))
    if same and t.loaded.kind ~= "unreadable" then
      t.review = vim.tbl_extend("force", old, { target = fresh })
      t.handle.target = fresh
      if t.loaded.kind == "read" and t.shown and path then
        local opening = t.loads:file()
        show_path(t, path, opening and opening.line)
      end
      render_panel(t)
      return true
    end
    t.loaded = review_loaded.READING
    t.review = vim.tbl_extend("force", review_core.new(fresh, {}), {
      layout = old.layout,
      folds = old.folds,
      expanded = old.expanded,
      generated_expanded = old.generated_expanded,
    })
    load_target(t, path and { path = path } or nil)
    return true
  end

  -- Effects (AD-25) -------------------------------------------------------------------------------------------

  ---The tab as a key leaves it by review_links: what is pressed on, and what it is a line of.
  ---@param t lookout.review.Tab
  ---@return lookout.review_links.At
  local function pressed_in(t)
    return { target = t.review.target, files = t.review.files, loaded = t.loaded, shown = t.shown, threads = t.state:threads() }
  end

  ---The PR of the tab as GitHub has it now, in the checkout it is reviewed in; a failure is said once.
  ---@param t lookout.review.Tab
  ---@return lookout.ReviewTarget?
  local function resolve_again(t)
    local again = resolve({ kind = "pr", number = t.review.target.pr.number })
    if again.ok then
      local resolved = again.value ---@type lookout.ResolvedTarget
      resolved.release() -- the tab holds its own
      again = checkout.again(resolved.target, function()
        return t.review.target
      end)
    end
    if again.ok then
      return again.value
    end
    report(again.error)
    return nil
  end

  ---R: the session refreshed, the PR re-read (unless GitHub is rate limited), the state reloaded. Files that
  ---could not be read are read again even when there is no PR to re-read, or it could not be.
  ---@param t lookout.review.Tab
  local function refresh(t)
    local ask = t.loads:ask()
    t.placements:forget_unreadable()
    local refreshed = async.await(function(cb)
      session:refresh("manual", cb)
    end)
    local limited = not refreshed.ok and refreshed.error.kind == "rate_limited"
    local fresh = t.review.target.pr and not limited and resolve_again(t) or nil
    if fresh then
      adopt(t, ask, fresh)
    elseif t.loaded.kind == "unreadable" then
      adopt(t, ask, t.review.target)
    end
    reload(t)
  end

  ---Each ReviewEffect, run in order by dispatch with the pane show its key claimed (if it opens a file) and the
  ---key press; `false` when it did not happen, which ends the run. A tab closed while a viewed mark is saved ends it
  ---too, but the mark is shown before it is stored, so what the save answers still counts: a failure is said, and a
  ---file marked viewed is review work done.
  ---`close` is always a decision's only effect (review_core.decide), so none runs on the tab it closed.
  ---@type table<string, fun(t: lookout.review.Tab, e: lookout.ReviewEffect, claim: lookout.review_loads.Latest?, ctx: lookout.ReviewKeyCtx): boolean?>
  local EFFECTS = {
    apply = function(t, e, claim)
      local saved = settle(function(cb)
        t.state:apply(e.changes, cb)
      end, function(late)
        if not late.ok then
          report(late.error)
        elseif e.changes[1].kind == "put_viewed" then
          t.recorder.note()
        end
      end)
      if not saved and claim and claim() then
        -- the state's redraw took the panel cursor on to the next file, which will not open
        t.follow = e.changes[1].viewed.path
        render_panel(t)
      end
      return saved
    end,
    record_reviewed = function(t)
      t.recorder.record()
    end,
    render = function(t, e)
      if e.what == "panel" then
        render_panel(t)
      elseif t.shown then
        present(t, t.shown.file, t.shown.span)
      end
    end,
    open_file = function(t, e, claim)
      show_path(t, e.path, e.line, claim)
    end,
    load_files = function(t, e)
      return enter_view(t, e.view, function()
        if e.view.kind == "full" then
          return WHOLE
        end
        return reads.commit(t.loaded.whole, e.view.sha, t.review.target.pr)
      end)
    end,
    interdiff = function(t, e)
      return enter_view(t, e.view, function()
        return reads.since(t.review.target.pr, e.view.baseline.reviewed, e.paths)
      end)
    end,
    follow_view = follow_view,
    goto_worktree = function(t, e, _, ctx)
      links.worktree(pressed_in(t), e.path, e.line, ctx.buf_kind)
    end,
    open_url = function(_, e)
      links.open_url(e.url)
    end,
    panel_item = function(t, e)
      for _, s in ipairs(vim.list_slice(t.items)) do
        s.fn(e.action)
      end
    end,
    refresh = refresh,
    close = function(t)
      self:close(t.page)
    end,
  }

  -- A branch review's edits (FR-064) --------------------------------------------------------------------------

  ---A branch review's file edited (debounced by the caller): the entry's counts, blob and content taken, the
  ---relocations applied, the notes placed on the new content, the panel and the pane redrawn. A read that
  ---fails is one message and changes nothing: an entry never keeps the blob of content it no longer shows,
  ---and the next edit reads both again. The
  ---edit belongs to the whole branch's files: a narrowed view keeps its commit's own diff and counts
  ---until widened, and the shown file stays the real one it is, whatever view is current.
  ---@param t lookout.review.Tab
  ---@param snap lookout.BufferSnapshot
  local function branch_changed(t, snap)
    if not t.loaded.whole then
      return -- the branch's files never loaded: no file of it is shown
    end
    local got = reads.edit(t.review.target, t.loaded.whole, snap, doc_of(t))
    if not got.ok then
      return report(got.error)
    end
    local edited = got.value ---@type lookout.review_reads.Edited
    t.loaded = review_loaded.edited(t.loaded, edited.edit)
    local files = t.loaded.whole.files
    -- a commit's files are marked viewed at what I have now
    take_files(t, t.review.view.kind == "full" and files or review_core.at_head(t.review.files, files))
    apply_relocations(t, edited.changes)
    place(t)
    render_panel(t)
    local shown = t.shown
    if shown and shown.file.kind == "worktree" and shown.file.path == snap.path then
      present(t, pane_file.rerendered(shown.file, edited.edit.content), shown.span)
    end
  end

  -- Opening ---------------------------------------------------------------------------------------------------

  ---Has the Session read the open PRs when it holds no good index: the default target is my branch's. A
  ---refresh that fails is no reason to open nothing, but the review may then not be the one meant, so that
  ---is said here, once; a Session with no GitHub index at all (a quiet failure) has no PR to miss.
  local function read_open_prs()
    if index_machine.good_index(session:index_state()) then
      return
    end
    local answer = async.await(function(cb)
      session:refresh("manual", cb)
    end)
    if not answer.ok and result.split(answer.error).kind == "loud" then
      notify(prs_unread(answer.error), WARN)
    end
  end

  ---The tab's record, its handle and its state subscription.
  ---@param page integer
  ---@param key table
  ---@param live lookout.Token
  ---@param state lookout.ReviewState
  ---@param target lookout.ReviewTarget
  ---@param release lookout.Lease
  ---@return lookout.review.Tab
  local function new_tab(page, key, live, state, target, release)
    local t = {
      page = page,
      key = key,
      live = live,
      release = release,
      state = state,
      review = review_core.new(target, {}),
      loaded = review_loaded.READING,
      loads = review_loads.new(),
      description = panel.description(target),
      lines = {},
      attached = {},
      placed = { drafts = {}, notes = {} },
      items = {},
    }
    t.edited = review_edits.new(live, function(snap)
      branch_changed(t, snap)
    end, log)
    t.recorder = review_record.new(deps.reviewed, {
      live = live,
      open = function()
        return tabs[page] == t
      end,
      review = function()
        return t.review
      end,
      take = function(review)
        t.review = review
      end,
      redraw = function()
        render_panel(t)
      end,
      report = report,
      log = log,
    })
    t.placements = deps.placements({
      objects = objects,
      state = state,
      token = live,
      notify = notify,
      log = log,
      content_of = content_of(t),
    })
    t.handle = {
      tab = page,
      target = target,
      state = state,
      current = live,
      placements = {
        placed = function(_, cb)
          t.placements:placed(cb)
        end,
      },
      note_review_work = t.recorder.note,
      on_panel_item = function(fn)
        local entry = { fn = fn }
        t.items[#t.items + 1] = entry
        return function()
          t.items = vim.tbl_filter(function(s)
            return s ~= entry
          end, t.items)
        end
      end,
    }
    -- every document change redraws: viewed marks, drafts, notes, thread counts (AD-24)
    t.unsubscribe = state:subscribe(function(_, why)
      if why == "threads" then
        take_files(t, t.review.files)
      end
      async.view(live, function()
        -- the header alone lists no item, and with no span loaded none would be placed
        if t.loaded.kind ~= "unreadable" then
          place(t)
        end
        render_panel(t)
      end, { log = log })
    end)
    return t
  end

  ---Opens `request` in a new tab. Until the tab exists this flow owns the target's pin and its state: a
  ---failure releases them where it is said, and on_stale when the flow ends at an await.
  ---@param key table           the tab's Generations key
  ---@param live lookout.Token  its token, which this flow runs on
  ---@param request lookout.TargetRequest
  ---@param at { path: lookout.RepoPath, line: integer }?
  local function open(key, live, request, at)
    if request.kind == "default" then
      read_open_prs()
    end
    local answer = resolve(request)
    if not answer.ok then
      return report(answer.error)
    end
    local resolved = answer.value ---@type lookout.ResolvedTarget
    local release = resolved.release
    local pin_owned = async.on_stale(release)
    local moded = checkout.of(resolved.target, nil)
    if not moded.ok then
      release()
      return report(moded.error)
    end
    local target = moded.value
    local state = deps.states(repo.review_key(target), live)
    local state_owned = async.on_stale(function()
      state:close()
    end)
    ---@param e lookout.Error
    local function abandon(e)
      state:close()
      release()
      report(e)
    end
    local loaded = async.await(function(cb)
      state:load(cb)
    end)
    if not loaded.ok then
      return abandon(loaded.error)
    end
    local opened, page = pcall(view.open_tab)
    if not opened then
      return abandon(local_failed("review.open_tab", tostring(page)))
    end
    local t = new_tab(page, key, live, state, target, release)
    tabs[page] = t
    pin_owned() -- from here self:close releases both
    state_owned()
    for _, s in ipairs(vim.list_slice(subscribers)) do
      s.fn(t.handle)
    end
    if tabs[page] == t then -- a subscriber may have closed it
      load_target(t, at)
    end
  end

  -- Public ----------------------------------------------------------------------------------------------------

  function self:open(request, at)
    local key = {}
    local live = gens:bump(key)
    async.view(live, function()
      open(key, live, request, at)
    end, { log = log })
  end

  function self:close(tab)
    local t = tabs[tab]
    if not t then
      return
    end
    tabs[tab] = nil
    gens:drop(t.key)
    for bufnr in pairs(t.attached) do
      keys.detach(tab, bufnr)
    end
    t.unsubscribe()
    t.state:close()
    t.release()
    local pr = t.review.target.pr
    if pr then
      -- its failures are passed to `background` by Checkouts
      checkouts:release(pr.number, function() end)
    end
    view.close_tab(tab)
  end

  local pick = review_pick.new({
    session = session,
    picker = ports.picker,
    now = ports.now,
    notify = notify,
    report = report,
    open = function(pr)
      self:open({ kind = "pr", number = pr })
    end,
  })

  function self:pick()
    pick()
  end

  function self:worktree(tab)
    local t = tabs[tab]
    local target = t and t.review.target
    if not (target and target.kind == "open_pr") then
      notify("lookout: :Review worktree reopens an open PR's review in a private checkout", WARN)
      return
    end
    local ask = t.loads:ask()
    async.view(t.live, function()
      local pr = target.pr
      local made = async.await(function(cb)
        objects:read_objects(need.pr(pr.number), function(done)
          checkouts:create(pr.number, pr.head_oid, done)
        end, cb)
      end)
      if not made.ok then
        return report(made.error)
      end
      local taken = false
      while not taken do
        if t.review.target.kind ~= "open_pr" then
          checkouts:release(pr.number, function() end)
          return notify(("lookout: PR #%d is no longer open, so it stays out of a private checkout"):format(pr.number), WARN)
        end
        local moded = checkout.of(t.review.target, made.value.root)
        if not moded.ok then
          return report(moded.error)
        end
        taken = adopt(t, ask, moded.value)
        ask = t.loads:taken() -- an R asked later was taken meanwhile: the checkout is for what it brought
      end
    end, { log = log })
  end

  function self:status(tab)
    local t = tabs[tab]
    return t and review_core.summary(t.review, doc_of(t)) or ""
  end

  function self:handle(tab)
    local t = tabs[tab]
    return t and t.handle
  end

  function self:tabs()
    return vim.tbl_keys(tabs)
  end

  function self:dispatch(tab, action, ctx)
    local t = tabs[tab]
    if not t then
      return
    end
    local in_pane = ctx.buf_kind == "object" or ctx.buf_kind == "worktree"
    local base_line ---@type integer?  where it was pressed in the split's base window: from here on, the head's line
    if in_pane and t.shown then
      local file, at = t.shown.file, ctx.line
      if t.shown.base and ctx.bufnr == t.shown.base then
        base_line = ctx.line
        ctx = vim.tbl_extend("force", ctx, { line = inline.line_in(file.base_lines, file.lines, base_line) })
        at = links.buffer_line(t.shown, ctx.line)
      end
      t.shown = vim.tbl_extend("force", t.shown, { line = at })
    end
    local pressed = ctx.buf_kind == "panel" and ctx.action or nil
    if action == "browse" or (action == "open" and pressed and pressed.kind == "target") then
      return async.view(t.live, function()
        links.page(pressed_in(t), ctx, base_line)
      end, { log = log })
    end
    local d = review_core.decide(t.review, doc_of(t), action, {
      line = ctx.line,
      panel = ctx.action,
      path = ctx.buf_kind ~= "panel" and t.shown and t.shown.file.path or nil,
      loading = t.loads:loading(),
      now = ports.now(),
    })
    t.review = d.review
    if #d.effects == 0 then
      return
    end
    local current = t.loaded.view
    local shown_again = action == "open" and pressed and pressed.kind == "file" and t.shown and t.shown.file.path == pressed.path
      and current and t.shown.span == current.span -- else its stops are lines of the view it was opened in
    local effects = shown_again and review_core.opening_at(d.effects, next_change(t.shown)) or d.effects
    local opens, redraws = review_core.opening(effects)
    local claim ---@type lookout.review_loads.Latest?
    if opens then
      -- the pane and the panel cursor go where this key says, over an earlier key's file still on its way
      claim = t.loads:pane()
      t.follow = redraws and opens or nil
    end
    async.view(t.live, function()
      for _, e in ipairs(effects) do
        if EFFECTS[e.kind](t, e, claim, ctx) == false then
          return
        end
      end
    end, { log = log })
  end

  function self:note_review_work(tab)
    local t = tabs[tab]
    if t then
      t.recorder.note()
    end
  end

  function self:on_open(fn)
    local entry = { fn = fn }
    subscribers[#subscribers + 1] = entry
    return function()
      subscribers = vim.tbl_filter(function(s)
        return s ~= entry
      end, subscribers)
    end
  end

  function self:buf_changed(bufnr)
    for _, t in pairs(tabs) do
      local target = t.review.target
      local a = t.attached[bufnr]
      if target.kind == "branch" and a and a.buf_kind == "worktree" then
        local snap = view.snapshot(target.root, bufnr)
        if snap and snap.path then
          t.edited(snap)
        end
      end
    end
  end

  function self:reload_state(tab)
    local t = tabs[tab]
    if not t then
      return
    end
    t.placements:forget_unreadable()
    async.view(t.live, function()
      reload(t)
    end, { log = log })
  end

  ---The tab's target kind, nil for a tab that reviews nothing (ReviewKeysDeps.target_kind).
  ---@param tab integer
  ---@return lookout.ReviewTargetKind?
  function self:target_kind(tab)
    local t = tabs[tab]
    return t and t.review.target.kind
  end

  ---The action of the tab's panel line `line` (ReviewKeysDeps.panel_action).
  ---@param tab integer
  ---@param line integer
  ---@return lookout.PanelAction?
  function self:panel_action(tab, line)
    local t = tabs[tab]
    local l = t and t.lines[line]
    return l and l.action
  end

  for _, id in ipairs(ACTIONS) do
    keys.register(id, function(ctx)
      self:dispatch(ctx.tab, id, ctx)
    end)
  end

  return self
end

return M
