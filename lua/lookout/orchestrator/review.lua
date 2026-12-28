-- orchestrator/review: the review tab (AD-1, AD-20, AD-24, AD-25; FR-030 to FR-040, FR-063, FR-064).
-- Types: lookout.ReviewOrchestrator, lookout.ReviewDeps, lookout.ReviewPorts, lookout.ReviewHandle
-- (types/review.lua, CT-5). One per Session. Every public method returns at once; the work runs in view
-- flows (async.view) on the tab's lookout.Token, so work for a closed tab ends at the await it is at, before
-- it draws or says anything (NFR-006, FR-031, tests/matrix/stale_work_spec.lua). No code here checks it.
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
--                        A branch review covers merge base..what I have now (AS-069): a file loaded in
--                        a buffer is its lines, unsaved edits included, else the file on disk, and a
--                        tracked file changed only in a buffer is listed too; a binary file's blob is its
--                        bytes on disk hashed; its notes whose code
--                        moved since they were stored are put at their new lines before the panel
--                        draws (FR-107). The loaded buffers are listed here (nvim_list_bufs): the view
--                        port snapshots one buffer and lists none.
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
--   pick()               core/target's pick list over the Session's index, `:Review` of the choice.
--                        Without a good index it refreshes manually first: a failed read is the
--                        Session's one line (a quiet one is named here), never "no open PRs".
--   note_review_work     records the loaded head once per head (review_core.should_record): a record that
--                        failed is made again by the next review work, and a reviewed head that could not be
--                        read is read again first.
--   buf_changed(bufnr)   a branch review's edited file: BranchReview's diff and relocations, applied
--                        through the state, the notes placed on the new content, the panel and pane
--                        redrawn (FR-064): a note BranchReview moved is listed moved (↷), one whose code
--                        the edit rewrote outdated. One file's edits are taken one after another, each from the
--                        content the one before left; of those made meanwhile only the last.
--   reload_state(tab)    state:reload (FocusGained, AD-4); the state's subscriber redraws. It and R
--                        have the Placements forget the unreadable item drifts once, as they start, so the
--                        next placement reads each again: in an R that rebuilds the review, the
--                        one on the span it loads; in any other R, and here, the one the state's
--                        "reloaded" draws. R does not forget them again at its "reloaded": the span it
--                        loaded may just have read them, and each would be read a second time.
--
-- The lease (AD-22): Targets pins a PR it resolves; the tab holds that one pin until close, and every
-- open that ends before its tab exists releases it: where it fails, or by the await's dispose and
-- async.on_stale when it goes stale. `R` resolves the PR again (one more pin) and releases one, by dispose
-- when the tab closed meanwhile, so the tab keeps one. Only PR targets are pinned.
--
-- Spans: every object read runs through objects:reads(span.need): need.pr(n) for a PR (from the merge
-- base of its base and head), need.oids for a commit (from its parent), a catch-up (from `from`) and a
-- branch (from its merge base, to the working tree); a narrowed view reads its commit's own diff, the
-- interdiff the reviewed head's. A failure is one line through `notify` at ERROR, at every key or command it
-- ends; an object_missing too, which the ObjectStore only logs (FR-074).
--
-- Files are read whole or not at all: a path of a branch review counts as absent at the merge base only when
-- git says so, never because reading it failed.
--
-- Placements: the stored drafts and notes stand on the whole target's span, whatever view is current.
-- Review tells the tab's Placements that span each time it loads the target, before it reads the span's
-- files, and draws the panel from what it answers. So when those files cannot be read, Placements is on the
-- new span while t.full is nil. A span that cannot itself be read
-- is not told: placements stay on the one before it. The ReviewHandle offers `placed` alone, so nothing else
-- sets the span; item drifts, their reads and their one warning are Placements' (orchestrator/placements).

local async = require("lookout.async")
local branch_review = require("lookout.orchestrator.branch_review")
local content = require("lookout.core.content")

local generated = require("lookout.core.generated")
local index_machine = require("lookout.core.index_machine")
local inline = require("lookout.core.inline")
local need = require("lookout.core.object_need")
local panel = require("lookout.core.panel")
local placement = require("lookout.core.placement")
local placement_span = require("lookout.core.placement_span")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_core = require("lookout.core.review")
local target_core = require("lookout.core.target")
local text = require("lookout.core.text")
local time = require("lookout.core.time")
local urls = require("lookout.core.urls")

local M = {}

local ERROR, WARN, INFO = vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO

---The empty tree's object id per hash length: a root commit's diff base.
local EMPTY_TREE = {
  [40] = "4b825dc642cb6eb9a060e54bf8d69288fbee4904",
  [64] = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321",
}

---The actions Review handles (every other key is the file pane's, Comments', History's or the help
---view's); `interdiff` only with an Interdiff collaborator.
local ACTIONS = {
  "toggle_viewed", "open", "widen", "toggle_layout", "expand_diff", "next_file", "prev_file",
  "next_unviewed", "goto_worktree", "browse", "refresh", "close",
}

---A buffer the tab attached to its keys: the kind it is shown as and the target kind it was attached
---under (a rebuilt review of another kind attaches it again, so the keys follow the target).
---@class lookout.review.Attached
---@field buf_kind lookout.ReviewBufKind
---@field target lookout.ReviewTargetKind

---What the current view's diffs run between: the need every read names, the old side, the new side
---(nil: the working tree at `root`).
---@class lookout.review.Span
---@field need lookout.ObjectNeed
---@field base lookout.Sha
---@field head lookout.Sha?
---@field root string?   set iff head is nil

---A span's files as the panel lists them, the diff of each and the commits between its ends; for a
---working tree's span, each present file's content as I have it now (none for a span with a head).
---@class lookout.review.Files
---@field files lookout.FileEntry[]
---@field diffs table<lookout.RepoPath, lookout.FileDiff>
---@field contents table<lookout.RepoPath, string[]>
---@field commits lookout.LogCommit[]   oldest first

---What the pane shows: the file, the span its lines were read over (another view's until the file of the view
---just entered is read, or when it cannot be), and where the pane's cursor and changes are, in the
---pane's own lines.
---@class lookout.review.Shown
---@field file lookout.PaneFile
---@field span lookout.review.Span
---@field stops lookout.PaneStop[]
---@field line integer   the pane's cursor line as the pane last put it there or Review saw it in a pane key
---@field head integer   the buffer holding its head
---@field base integer?  the split's base buffer

---Where the tab's target files stand, and so what its panel shows: nothing while they are read (the panel
---appears with its files, never claiming a count it has not read), the header alone when they could not
---be read, the whole panel once they are read and placed.
---@alias lookout.review.Listing "reading" | "unreadable" | "read"

---One review tab.
---@class lookout.review.Tab
---@field page integer
---@field key table                                       its Generations key
---@field live lookout.Token
---@field state lookout.ReviewState
---@field handle lookout.ReviewHandle
---@field placements lookout.Placements                     the whole of it; the handle offers `placed` alone
---@field review lookout.Review
---@field full lookout.review.Span?                       the whole target's span, once read
---@field full_files lookout.review.Files?
---@field listing lookout.review.Listing
---@field follow lookout.RepoPath?                        the file a dispatch that redraws the panel opens:
---                                                       the panel cursor goes to its line at the next draw
---@field span lookout.review.Span?                       the current view's
---@field diffs table<lookout.RepoPath, lookout.FileDiff>  the current view's
---@field loading lookout.ReviewView?                     the view asked for, while its files are read
---@field commits lookout.LogCommit[]
---@field description string[]
---@field lines lookout.PanelLine[]
---@field attached table<integer, lookout.review.Attached>
---@field shown lookout.review.Shown?
---@field opening { path: lookout.RepoPath, line: integer? }?   the file being read for the pane, over the one `shown`
---@field was_shown lookout.RepoPath?                      the file the pane had before it was emptied
---@field editing table<lookout.RepoPath, { next: lookout.BufferSnapshot? }>  a branch review's files whose edit is
---                                                       being taken, each with the latest made since
---@field recording lookout.Sha?                          the head whose record is out
---@field placed lookout.PlacedItems                      as the Placements last answered: what the panel lists
---@field items { fn: fun(action: lookout.PanelAction) }[]
---@field seq lookout.review.Claims
---@field unsubscribe fun()

---The latest claim of each kind of work a later one overtakes: a load of the target, of a view, of a file
---for the pane. `asked` numbers the R and `:Review worktree` runs; `adopted` is the latest whose target was
---taken.
---@class lookout.review.Claims
---@field target integer
---@field view integer
---@field show integer
---@field asked integer
---@field adopted integer

-- Pure ----------------------------------------------------------------------------------------------------

---@param op string
---@param detail string
---@return lookout.Error
local function local_failed(op, detail)
  return { kind = "local_failed", op = op, detail = detail }
end

---The first failed Result of `results`, nil when every one succeeded.
---@param results lookout.Result[]
---@return lookout.Result?
local function first_failure(results)
  for _, r in ipairs(results) do
    if not r.ok then
      return r
    end
  end
  return nil
end

---A multi-line text as sanitized lines; none for an empty text.
---@param s string
---@return string[]
local function lines_of(s)
  if s == "" then
    return {}
  end
  return vim.tbl_map(text.sanitize, vim.split((s:gsub("\r\n", "\n")), "\n", { plain = true }))
end

---@param target lookout.ReviewTarget
---@return string[]
local function description_of(target)
  if target.pr then
    return lines_of(target.pr.body)
  elseif target.kind == "commit" then
    return lines_of(target.message)
  end
  return {}
end

---@param diff lookout.FileDiff?
---@return integer additions
---@return integer deletions
local function counted(diff)
  local additions, deletions = 0, 0
  for _, h in ipairs(diff and diff.hunks or {}) do
    additions, deletions = additions + h.new_count, deletions + h.old_count
  end
  return additions, deletions
end

---@param diffs lookout.FileDiff[]
---@return table<lookout.RepoPath, lookout.FileDiff>
local function by_path(diffs)
  local out = {}
  for _, d in ipairs(diffs) do
    out[d.path] = d
  end
  return out
end

---The files an interdiff lists: each of the target's `files` it changed, with what the interdiff did to it
---(status, the path it came from, counts). The target says how the file differs from the merge base, which is
---not where the interdiff starts: a file the PR adds may have been there at the reviewed head.
---@param files lookout.FileEntry[]
---@param diffs table<lookout.RepoPath, lookout.FileDiff>
---@return lookout.FileEntry[]
local function changed_since(files, diffs)
  local out = {}
  for _, f in ipairs(files) do
    local diff = diffs[f.path]
    if diff then
      local additions, deletions = counted(diff)
      out[#out + 1] = {
        path = f.path,
        status = diff.status,
        old_path = diff.old_path,
        blob = f.blob,
        additions = additions,
        deletions = deletions,
        generated = f.generated,
        threads = f.threads,
      }
    end
  end
  return out
end

---The FileEntry of each change: its counts from the diff, generated from check-attr's marks (else the
---lockfile names), its blob from the change (else, for a working-tree file, from `blobs`).
---@param changes lookout.FileChange[]
---@param diffs table<lookout.RepoPath, lookout.FileDiff>
---@param attrs table<lookout.RepoPath, boolean>
---@param lockfiles string[]
---@param blobs table<lookout.RepoPath, lookout.Sha>
---@return lookout.FileEntry[]
local function entries_of(changes, diffs, attrs, lockfiles, blobs)
  local marks = {}
  for p, is in pairs(attrs) do
    marks[p] = is and "generated" or "not_generated"
  end
  return vim.tbl_map(function(c)
    local additions, deletions = counted(diffs[c.path])
    return {
      path = c.path,
      status = c.status,
      old_path = (c.status == "R" or c.status == "C") and c.previous_path or nil,
      blob = c.status ~= "D" and (c.blob or blobs[c.path]) or nil,
      additions = additions,
      deletions = deletions,
      generated = generated.is_generated(c.path, marks, lockfiles),
      threads = 0,
    }
  end, changes)
end

---Each file's GitHub thread count.
---@param files lookout.FileEntry[]
---@param threads lookout.Thread[]
---@return lookout.FileEntry[]
local function with_threads(files, threads)
  local count = {}
  for _, t in ipairs(threads) do
    count[t.path] = (count[t.path] or 0) + 1
  end
  return vim.tbl_map(function(f)
    return vim.tbl_extend("force", f, { threads = count[f.path] or 0 })
  end, files)
end

---@param files lookout.FileEntry[]
---@param path lookout.RepoPath?
---@return lookout.FileEntry?
local function find(files, path)
  for _, f in ipairs(files) do
    if f.path == path then
      return f
    end
  end
  return nil
end

---The file a decision's effects open, and whether they also redraw the panel (<Space> moving on to the
---next unviewed file: the panel cursor follows it there).
---@param effects lookout.ReviewEffect[]
---@return lookout.RepoPath? opens
---@return boolean redraws
local function opening(effects)
  local opens, redraws = nil, false
  for _, e in ipairs(effects) do
    if e.kind == "render" and e.what == "panel" then
      redraws = true
    elseif e.kind == "open_file" then
      opens = e.path
    end
  end
  return opens, redraws
end

---The first of `stops` after the pane's line `line`, wrapping to the first; nil for none.
---@param stops lookout.PaneStop[]
---@param line integer
---@return lookout.PaneStop?
local function next_stop(stops, line)
  for _, s in ipairs(stops) do
    if s.line > line then
      return s
    end
  end
  return stops[1]
end

---<CR> on the panel line of the file `shown` holds: the effects with its open_file at the file's next
---change after the pane's line (AS-024), as the line of the version reviewed an open_file names.
---@param effects lookout.ReviewEffect[]
---@param shown lookout.review.Shown
---@return lookout.ReviewEffect[]
local function to_next_change(effects, shown)
  local stop = next_stop(shown.stops, shown.line)
  return vim.tbl_map(function(e)
    return e.kind == "open_file" and vim.tbl_extend("force", e, { line = stop and stop.version }) or e
  end, effects)
end

---The row of `path`'s file line, nil when the panel lists none (a collapsed section or generated group).
---@param lines lookout.PanelLine[]
---@param path lookout.RepoPath
---@return integer?
local function file_row(lines, path)
  for row, l in ipairs(lines) do
    if l.action.kind == "file" and l.action.path == path then
      return row
    end
  end
  return nil
end

---The open PR's private checkout root, when the target is reviewed there.
---@param target lookout.ReviewTarget
---@return string?
local function private_root(target)
  local mode = target.kind == "open_pr" and target.mode
  return mode and mode.kind == "checked_out" and mode.owner == "private" and mode.root or nil
end

---@param actor lookout.Actor
---@return string
local function who(actor)
  return actor.kind == "user" and actor.login or "unknown"
end

---The viewer's login as the index tells it: the author of a PR the viewer authored ("" when none is).
---@param prs lookout.PrSummary[]
---@return string
local function viewer_of(prs)
  for _, p in ipairs(prs) do
    if p.viewer_is_author and p.author.kind == "user" then
      return p.author.login
    end
  end
  return ""
end

---@param p lookout.PrSummary
---@param now integer
---@return lookout.PickerEntry
local function pick_entry(p, now)
  local additions, deletions, preview = 0, 0, {}
  for _, f in ipairs(p.files) do
    additions, deletions = additions + f.additions, deletions + f.deletions
    preview[#preview + 1] = ("+%d −%d %s"):format(f.additions, f.deletions, f.path)
  end
  return {
    pr = p,
    text = ("#%d %s · %s · %s · +%d −%d"):format(p.number, p.title, who(p.author), time.ago(now, p.updated_at), additions, deletions),
    preview = preview,
  }
end

---The commit a target ends at; a branch review's, whose head side is the working tree, is its HEAD.
---@param target lookout.ReviewTarget
---@return lookout.Sha
local function tip_of(target)
  return target_core.side_commits(target).head or target.head.oid
end

---The URL of the review's target itself.
---@param r lookout.GitHubRepo
---@param target lookout.ReviewTarget
---@return string
local function target_url(r, target)
  if target.pr then
    return urls.pr(r, target.pr.number)
  elseif target.kind == "commit" then
    return urls.commit(r, target.sha)
  elseif target.kind == "since_last_look" then
    return urls.compare(r, target.from, target.to)
  elseif target.head.kind == "branch" then
    return urls.compare(r, target.base_branch, target.head.name)
  end
  return urls.commit(r, target.head.oid)
end

---A PaneFile: the real file under `root` when there is one, else the object at `sha`.
---@param path lookout.RepoPath
---@param root string?
---@param sha lookout.Sha
---@param from { sha: lookout.Sha, path: lookout.RepoPath }   the commit `base` was read at, and the file's path there
---@param base string[]
---@param head string[]
---@param deleted boolean        the head lacks the file: `head` is empty
---@return lookout.PaneFile
local function pane_file(path, root, sha, from, base, head, deleted)
  local both = { path = path, base = from.sha, base_path = from.path, lines = head, base_lines = base, render = inline.render(base, head) }
  if root then
    return vim.tbl_extend("error", both, { kind = "worktree", abs = root .. "/" .. path })
  end
  return vim.tbl_extend("error", both, { kind = "object", sha = sha, deleted = deleted })
end

---A shown working-tree file with its head now `head`: the same real file (its own path under its own
---root, whatever view is current), diffed again over the base it was shown against.
---@param file lookout.PaneFile   a worktree PaneFile
---@param head string[]
---@return lookout.PaneFile
local function rerendered(file, head)
  return vim.tbl_extend("force", file, { lines = head, render = inline.render(file.base_lines, head) })
end

---@param path lookout.RepoPath
---@return string
local function not_in_worktree(path)
  return ("lookout: %s is not in the working tree"):format(text.single_line(text.sanitize(path)))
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
  t.review = review_core.with_files(t.review, with_threads(files, t.state:threads()))
end

---@param deps lookout.ReviewDeps
---@param ports lookout.ReviewPorts
---@return lookout.ReviewOrchestrator
function M.new(deps, ports)
  local view, keys, notify = ports.view, ports.keys, ports.notify
  local objects, targets, reviewed, session, checkouts = deps.objects, deps.targets, deps.reviewed, deps.session, deps.checkouts
  local lockfiles = ports.config.generated.lockfiles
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

  ---Opens `url`; when the system has nothing to open it with, says so with the URL, so it can be copied.
  ---@param url string
  local function open_url(url)
    local _, why = ports.open_url(url)
    if why then
      notify(("lookout: could not open %s: %s"):format(url, text.single_line(text.sanitize(why))), ERROR)
    end
  end

  ---Reloads the tab's state (AD-4); the state's subscriber redraws.
  ---@param t lookout.review.Tab
  local function reload(t)
    settle(function(cb)
      t.state:reload(cb)
    end)
  end

  ---The pin Targets took for a PR target (AD-22).
  ---@param target lookout.ReviewTarget
  local function release(target)
    if target.pr then
      objects:unpin(need.pr(target.pr.number))
    end
  end

  ---Awaits the target `request` names; the pin it took is released when the flow ends stale here.
  ---@param request lookout.TargetRequest
  ---@return lookout.Result<lookout.ReviewTarget>
  local function resolve(request)
    return async.await(function(cb)
      targets:resolve(request, cb)
    end, function(answer)
      if answer.ok then
        release(answer.value)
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

  -- Checkout mode (FR-039, FR-040) ----------------------------------------------------------------------

  ---An open PR's target in the checkout that holds its head: lookout's private one at `private_root` (which
  ---git must list with a HEAD: what it does not know of has no files to review), else the user's when HEAD
  ---is on the PR's branch, else the snapshot `target` is. For a PR from another repository the user's
  ---branch may only have the same name, so it must hold every commit of the PR.
  ---@param target lookout.ReviewTarget
  ---@param private_root string?
  ---@return lookout.Result  Result<lookout.ReviewTarget>
  local function with_checkout(target, private_root)
    if target.kind ~= "open_pr" then
      return result.ok(target)
    end
    local snapshot = target_core.of_detail({ core = target.pr, state = { kind = "open" } })
    local root, owner, at
    if private_root then
      local list = async.await(ports.git.worktree_list)
      if not list.ok then
        return list
      end
      for _, w in ipairs(list.value) do
        if w.dir == private_root then
          at = w.head
        end
      end
      if not at then
        local detail = ("git lists no commit checked out at %s; :Review worktree makes the checkout again"):format(private_root)
        return result.err({ kind = "worktree_failed", detail = detail })
      end
      root, owner = private_root, "private"
    else
      local facts = async.await(ports.git.facts)
      if not facts.ok then
        return facts
      end
      local head = facts.value.head
      if not (head.kind == "branch" and head.name == target.pr.head_ref) then
        return result.ok(snapshot)
      end
      root, owner, at = facts.value.toplevel, "user", head.oid
    end
    local pr_head, local_only, pr_only = target.pr.head_oid, 0, 0
    if at ~= pr_head then
      local wanted = need.pr_oids(target.pr.number, { at })
      if not wanted.ok then
        return wanted
      end
      local reads = objects:reads(wanted.value)
      local counts = async.all({
        function(cb)
          reads.rev_list_count(pr_head, at, cb)
        end,
        function(cb)
          reads.rev_list_count(at, pr_head, cb)
        end,
      })
      local failed = first_failure(counts)
      if failed then
        return failed
      end
      local_only, pr_only = counts[1].value, counts[2].value
    end
    if owner == "user" and target.pr.cross_repository and pr_only > 0 then
      return result.ok(snapshot)
    end
    local mode = { kind = "checked_out", owner = owner, root = root, local_only = local_only, pr_only = pr_only }
    return result.ok(target_core.of_detail({ core = target.pr, state = { kind = "open" } }, mode))
  end

  -- Spans and files -----------------------------------------------------------------------------------------

  ---The whole target's span; a PR's base is the merge base of its base and head.
  ---@param target lookout.ReviewTarget
  ---@return lookout.Result  Result<lookout.review.Span>
  local function full_span(target)
    if target.pr then
      local wanted = need.pr(target.pr.number)
      local base = async.await(function(cb)
        objects:reads(wanted).merge_base(target.pr.base_oid, target.pr.head_oid, cb)
      end)
      return base.ok and result.ok({ need = wanted, base = base.value, head = target.pr.head_oid }) or base
    end
    local sides = target_core.side_commits(target)
    local wanted = need.oids(sides.kind == "both" and { sides.head, sides.base } or { sides.head or sides.base })
    if not wanted.ok then
      return wanted
    elseif sides.kind == "worktree" then
      return result.ok({ need = wanted.value, base = sides.base, root = target.root })
    end
    return result.ok({ need = wanted.value, base = sides.base or EMPTY_TREE[#sides.head], head = sides.head })
  end

  ---A narrowed view's span: the commit's own diff from its first parent.
  ---@param t lookout.review.Tab
  ---@param sha lookout.Sha
  ---@return lookout.Result  Result<lookout.review.Span>
  local function narrowed_span(t, sha)
    local parent
    for _, c in ipairs(t.commits) do
      if c.sha == sha then
        parent = c.parents[1]
      end
    end
    local shas = parent and { sha, parent } or { sha }
    local pr = t.review.target.pr
    local wanted = pr and need.pr_oids(pr.number, shas) or need.oids(shas)
    return wanted.ok and result.ok({ need = wanted.value, base = parent or EMPTY_TREE[#sha], head = sha }) or wanted
  end

  ---The lines of every buffer loaded from a file under `root`, unsaved edits included, by path.
  ---@param root string
  ---@return table<lookout.RepoPath, string[]>
  local function loaded_lines(root)
    local out = {}
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      local snap = view.snapshot(root, bufnr)
      if snap and snap.path then
        out[snap.path] = snap.lines
      end
    end
    return out
  end

  ---The candidates' lines at the merge base, by path; none for a path it lacks. A loaded buffer git does not
  ---report is often a file it does not track, which the merge base lacks; but git fails a read of a path
  ---that is absent as it fails any other. So git is then asked which of the failed paths are there, and a
  ---failure is an absence only for one that is not. When that cannot be read either, its failure is the
  ---answer: the first ones may be no more than absences. An added file is not read.
  ---@param span lookout.review.Span   a working tree's
  ---@param candidates lookout.review.WorktreeCandidate[]
  ---@return lookout.Result  Result<table<lookout.RepoPath, string[]>>
  local function base_lines(span, candidates)
    local reads = objects:reads(span.need)
    local shown = async.all(vim.tbl_map(function(candidate)
      local c = candidate.change
      return function(cb)
        if c.status == "A" then
          return cb(result.ok(nil))
        end
        reads.show(span.base, c.previous_path or c.path, cb)
      end
    end, candidates))
    local lines, failed = {}, {}
    for i, candidate in ipairs(candidates) do
      local got, path = shown[i], candidate.change.path
      if got.ok then
        lines[path] = got.value
      elseif candidate.kind == "unreported" and got.error.kind == "local_failed" then
        failed[path] = got
      else
        return got
      end
    end
    if next(failed) then
      local there = async.await(function(cb)
        reads.diff(EMPTY_TREE[#span.base], span.base, vim.tbl_keys(failed), 0, cb)
      end)
      if not there.ok then
        return there
      end
      for _, d in ipairs(there.value) do
        if failed[d.path] then
          return failed[d.path]
        end
      end
    end
    return result.ok(lines)
  end

  ---The blob of a working-tree file as I have it now: its content hashed, or a binary file's bytes on disk.
  ---@param root string
  ---@param path lookout.RepoPath
  ---@param file { kind: "file" | "binary", content: string[] }
  ---@param cb lookout.Callback<lookout.Sha>
  local function hash_now(root, path, file, cb)
    if file.kind == "file" then
      return ports.git.hash_object(content.text(file.content), cb)
    end
    ports.read_file(root .. "/" .. path, function(bytes)
      if not bytes.ok then
        return cb(bytes)
      end
      ports.git.hash_object(bytes.value, cb)
    end)
  end

  ---Each present working-tree file as I have it now (AS-069), with its blob and its diff. The rule is
  ---core/review's (worktree_candidates, worktree_file, worktree_merge); here are only its reads: the loaded
  ---buffers, each candidate's merge-base lines, a loaded buffer's diff from them (branch_review.diff,
  ---computed only when the rule asks for it), and each kept file's blob.
  ---@param span lookout.review.Span   a working tree's
  ---@param changes lookout.FileChange[]   git's, from the files on disk
  ---@param diffs table<lookout.RepoPath, lookout.FileDiff>   git's, from the files on disk
  ---@return lookout.Result  Result<{ changes: lookout.FileChange[], blobs: table<lookout.RepoPath, lookout.Sha>, contents: table<lookout.RepoPath, string[]>, diffs: table<lookout.RepoPath, lookout.FileDiff> }>
  local function worktree_files(span, changes, diffs)
    local root = assert(span.root, "a working tree's span has a root")
    local loaded = loaded_lines(root)
    local candidates = review_core.worktree_candidates(changes, vim.tbl_keys(loaded))
    local bases = base_lines(span, candidates)
    if not bases.ok then
      return bases
    end
    local got = async.all(vim.tbl_map(function(candidate)
      local path = candidate.change.path
      local base, lines = bases.value[path], loaded[path]
      local file = review_core.worktree_file({
        candidate = candidate,
        base = base,
        disk_diff = diffs[path],
        buffer = lines and {
          lines = lines,
          diff = function()
            return branch_review.diff(path, base, lines)
          end,
        },
      })
      return function(cb)
        if file.kind == "skip" then
          return cb(result.ok(file))
        end
        hash_now(root, path, file, function(blob)
          cb(blob.ok and result.ok(vim.tbl_extend("force", file, { blob = blob.value })) or blob)
        end)
      end
    end, candidates))
    local failed = first_failure(got)
    if failed then
      return failed
    end
    local files = vim.tbl_map(function(file)
      return file.value
    end, got)
    return result.ok(review_core.worktree_merge(changes, diffs, files))
  end

  ---The span's files, their diffs and generated flags, and (with `log_head`) the commits up to it. A
  ---working tree's files are read as I have them now before check-attr, which marks every one listed.
  ---@param span lookout.review.Span
  ---@param log_head lookout.Sha?
  ---@return lookout.Result  Result<lookout.review.Files>
  local function read_files(span, log_head)
    local reads = objects:reads(span.need)
    local got = async.all({
      function(cb)
        reads.diff_files(span.base, span.head, cb)
      end,
      function(cb)
        reads.diff(span.base, span.head, {}, 0, cb)
      end,
      function(cb)
        if not log_head then
          return cb(result.ok({}))
        end
        reads.log(span.base .. ".." .. log_head, {}, cb)
      end,
    })
    local failed = first_failure(got)
    if failed then
      return failed
    end
    local changes, diffs = got[1].value, by_path(got[2].value)
    local blobs, contents = {}, {}
    if span.head == nil then
      local now = worktree_files(span, changes, diffs)
      if not now.ok then
        return now
      end
      changes, blobs, contents, diffs = now.value.changes, now.value.blobs, now.value.contents, now.value.diffs
    end
    local paths = vim.tbl_map(function(c)
      return c.path
    end, changes)
    local attrs = {}
    if #paths > 0 then
      local marked = async.await(function(cb)
        reads.check_attr(span.head or span.base, paths, cb)
      end)
      if not marked.ok then
        return marked
      end
      attrs = marked.value
    end
    return result.ok({
      files = entries_of(changes, diffs, attrs, lockfiles, blobs),
      diffs = diffs,
      contents = contents,
      commits = vim.fn.reverse(got[3].value),
    })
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
    local contents, doc, changes = t.full_files.contents, doc_of(t), {}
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

  ---Draws the panel as the tab's listing allows: nothing while its files are read; the header alone (the
  ---lines without a fold: every section's carry one) when they could not be. The cursor goes to the file a
  ---dispatch followed (t.follow), at the first draw after it.
  ---@param t lookout.review.Tab
  local function render_panel(t)
    if t.listing == "reading" then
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
      end, t.commits),
      expanded_diffs = t.diffs,
      now = now,
    })
    t.lines = t.listing == "read" and lines or vim.tbl_filter(function(l)
      return l.fold == nil
    end, lines)
    local cursor = t.follow and file_row(t.lines, t.follow)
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
  ---@param span lookout.review.Span   the one its lines were read over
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

  ---The file's base and head lines in the current view, read in parallel, with the span they were read
  ---over.
  ---@param t lookout.review.Tab
  ---@param entry lookout.FileEntry
  ---@return lookout.Result  Result<{ base: string[], head: string[], span: lookout.review.Span }>
  local function read_lines(t, entry)
    local span = t.span
    local reads = objects:reads(span.need)
    local function none(cb)
      cb(result.ok({}))
    end
    local function show(rev, path)
      return function(cb)
        reads.show(rev, path, cb)
      end
    end
    local base = entry.status == "A" and none or show(span.base, entry.old_path or entry.path)
    local head = (entry.status == "D" or not span.head) and none or show(span.head, entry.path)
    local got = async.all({ base, head })
    local failed = first_failure(got)
    if failed then
      return failed
    end
    local head_lines = got[2].value
    if not span.head and entry.status ~= "D" then
      head_lines = t.full_files.contents[entry.path] -- a working tree's span is the full view's
    end
    return result.ok({ base = got[1].value, head = head_lines, span = span })
  end

  ---Claims the pane for the next file shown: every earlier claim stands down.
  ---@param t lookout.review.Tab
  ---@return integer claim
  local function claim_pane(t)
    t.seq.show, t.opening = t.seq.show + 1, nil
    return t.seq.show
  end

  ---The file the pane is on: the one being read for it, else the one it shows, else the one it had.
  ---@param t lookout.review.Tab
  ---@return lookout.RepoPath?
  local function pane_path(t)
    return t.opening and t.opening.path or t.shown and t.shown.file.path or t.was_shown
  end

  ---Leaves the pane without a file, also of one still being read for it; `pane_path` remembers which it was on.
  ---@param t lookout.review.Tab
  local function empty_pane(t)
    t.was_shown = pane_path(t)
    claim_pane(t)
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
  ---@param claim integer?
  local function show_path(t, path, line, claim)
    local entry = find(t.review.files, path)
    if not entry then
      return
    end
    claim = claim or claim_pane(t)
    if claim ~= t.seq.show then
      return -- a later file was asked for
    end
    local root = entry.status ~= "D" and worktree_root(t) or nil -- of the view its lines are read in
    t.opening = { path = path, line = line }
    local got = read_lines(t, entry)
    if claim ~= t.seq.show then
      return -- a later file was asked for
    end
    t.opening = nil
    if not got.ok then
      return report(got.error)
    end
    local read = got.value
    local from = { sha = read.span.base, path = entry.old_path or path }
    present(t, pane_file(path, root, read.span.head or read.span.base, from, read.base, read.head, entry.status == "D"), read.span, line)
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

  ---What a view shows: the span its diffs run between, its files and the diff of each.
  ---@class lookout.review.ViewFiles
  ---@field span lookout.review.Span
  ---@field files lookout.FileEntry[]
  ---@field diffs table<lookout.RepoPath, lookout.FileDiff>

  ---Puts the review in `view` with the files `read` answers for it, all at once. A read that fails is said
  ---once and leaves the review as it was, so the same key tries again; one that a later view or a reload of
  ---the target overtook says and changes nothing. Until the target's files are read there is no other view
  ---of them to be in.
  ---@param t lookout.review.Tab
  ---@param view_asked lookout.ReviewView
  ---@param read fun(): lookout.Result   Result<lookout.review.ViewFiles>
  ---@return boolean entered
  local function enter_view(t, view_asked, read)
    if t.listing ~= "read" then
      return false
    end
    t.seq.view = t.seq.view + 1
    local claim = t.seq.view
    t.loading = view_asked
    local got = read()
    if claim ~= t.seq.view then
      return false
    end
    t.loading = nil
    if not got.ok then
      report(got.error)
      return false
    end
    t.span, t.diffs = got.value.span, got.value.diffs
    t.review = review_core.with_view(t.review, view_asked, with_threads(got.value.files, t.state:threads()))
    return true
  end

  ---What the whole target, or one commit of it, shows: the whole target's files are kept, a commit's read.
  ---@param t lookout.review.Tab
  ---@param view_asked lookout.ReviewView   full or narrowed
  ---@return lookout.Result   Result<lookout.review.ViewFiles>
  local function read_view(t, view_asked)
    if view_asked.kind == "full" then
      return result.ok({ span = t.full, files = t.full_files.files, diffs = t.full_files.diffs })
    end
    local span = narrowed_span(t, view_asked.sha)
    if not span.ok then
      return span
    end
    local got = read_files(span.value, nil)
    if not got.ok then
      return got
    end
    return result.ok({
      span = span.value,
      files = review_core.at_head(got.value.files, t.full_files.files),
      diffs = got.value.diffs,
    })
  end

  ---The reviewed head of the tab's open PR read against its loaded head; a failure is said, and leaves it unread.
  ---Nothing is taken when `gone` says the answer came too late.
  ---@param t lookout.review.Tab
  ---@param gone fun(): boolean
  local function read_reviewed(t, gone)
    local pr = t.review.target.pr
    local ref = async.await(function(cb)
      reviewed:read(pr.number, pr.head_oid, cb)
    end)
    if gone() then
      return
    elseif ref.ok then
      t.review = review_core.with_ref(t.review, ref.value)
    else
      report(ref.error)
    end
  end

  ---Reads what the tab's target shows and draws it: the reviewed head (open PRs), the span, the files and
  ---commits, the placements, the first file in panel order (or `at`), then the panel: an empty pane gets
  ---its file before the panel appears, so the panel never shows beside an empty pane. A pane already
  ---showing a file (a rebuilt review) keeps it while the panel draws, then gets the file. A load that a
  ---later one of the same tab overtook ends at the await it is at, having changed nothing since.
  ---@param t lookout.review.Tab
  ---@param at { path: lookout.RepoPath, line: integer }?
  local function load_target(t, at)
    t.seq.target = t.seq.target + 1
    t.seq.view, t.loading = t.seq.view + 1, nil -- a view still being read is the target's before this one
    local claim = t.seq.target
    local function overtaken()
      return claim ~= t.seq.target
    end
    local target = t.review.target
    if target.kind == "open_pr" then
      read_reviewed(t, overtaken)
      if overtaken() then
        return
      end
    end
    ---The files cannot be read: said once, and the panel is its header alone. What the target before this one
    ---showed goes with it, the pane's file too: a comment made there would be put on this target.
    local function unreadable(e)
      report(e)
      t.listing = "unreadable"
      t.handle.target = target
      t.full, t.span, t.full_files, t.diffs, t.commits = nil, nil, nil, {}, {}
      empty_pane(t)
      render_panel(t)
    end
    local span = full_span(target)
    if overtaken() then
      return
    elseif not span.ok then
      return unreadable(span.error)
    end
    local placed_on = placement_span.of(span.value, target.pr)
    if not placed_on.ok then
      return unreadable(placed_on.error)
    end
    t.placements:loaded(placed_on.value)
    t.handle.target = target -- with the placements: until now the pane, its signs and its comments were the last one's
    local got = read_files(span.value, target.kind ~= "commit" and tip_of(target) or nil)
    if overtaken() then
      return
    elseif not got.ok then
      return unreadable(got.error)
    end
    t.full, t.span, t.full_files, t.diffs, t.commits = span.value, span.value, got.value, got.value.diffs, got.value.commits
    take_files(t, got.value.files)
    follow_notes(t)
    place(t)
    if overtaken() then
      return
    end
    t.listing = "read"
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

  ---Numbers an R or `:Review worktree` as it starts, so of two the one asked later wins (adopt).
  ---@param t lookout.review.Tab
  ---@return integer ask
  local function ask_target(t)
    t.seq.asked = t.seq.asked + 1
    return t.seq.asked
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
    if ask < t.seq.adopted then
      return false
    end
    t.seq.adopted = ask
    local old, path = t.review, pane_path(t)
    t.description = description_of(fresh)
    local same = fresh.kind == old.target.kind
      and vim.deep_equal(target_core.side_commits(fresh), target_core.side_commits(old.target))
    if same and t.listing ~= "unreadable" then
      t.review = vim.tbl_extend("force", old, { target = fresh })
      t.handle.target = fresh
      if t.listing == "read" and t.shown and path then
        show_path(t, path, t.opening and t.opening.line)
      end
      render_panel(t)
      return true
    end
    t.listing = "reading"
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

  ---Writes the reviewed ref at the loaded head (AD-20). reviewed:record passes its failures to
  ---`background` itself.
  ---Once per loaded head: nothing when it is recorded already, its record is out, or the target tracks none. A
  ---record that failed counts as none, so the next review work makes it again. A ref still unread is read first:
  ---without what it holds there is nothing to compare and swap, and the ↻ line can appear after all.
  ---@param t lookout.review.Tab
  local function record(t)
    local pr = t.review.target.pr
    if not review_core.should_record(t.review) or t.recording == pr.head_oid then
      return
    end
    t.recording = pr.head_oid
    local function gone()
      local target = t.review.target
      return target.kind ~= "open_pr" or target.pr.head_oid ~= pr.head_oid
    end
    if t.review.reviewed.ref.kind == "unread" then
      read_reviewed(t, gone)
      render_panel(t)
    end
    if not gone() and t.review.reviewed.ref.kind ~= "unread" and review_core.should_record(t.review) then
      local old = review_core.cas_old(t.review)
      local written = async.await(function(cb)
        reviewed:record(pr.number, pr.head_oid, old, cb)
      end)
      if written.ok and not gone() then
        t.review = review_core.recorded(t.review)
      end
    end
    if t.recording == pr.head_oid then
      t.recording = nil
    end
  end

  ---`record` for review work that was stored only after its tab closed: Reviewed runs it to its end, and nothing is
  ---left to draw. A ref still unread stays so: reading it first was the tab's.
  ---@param t lookout.review.Tab  closed
  local function record_late(t)
    local pr = t.review.target.pr
    if review_core.should_record(t.review) and t.recording ~= pr.head_oid and t.review.reviewed.ref.kind ~= "unread" then
      reviewed:record(pr.number, pr.head_oid, review_core.cas_old(t.review), function() end)
    end
  end

  ---What the head buffer of the pane holds now: a real file may have moved on from the version it shows.
  ---@param shown lookout.review.Shown
  ---@return string[]
  local function lines_now(shown)
    local snap, version = view.snapshot(session:facts().toplevel, shown.head), shown.file.lines
    return snap and content.of_buffer(snap.lines, version) or version
  end

  ---The line of the version the pane shows that `line` of its real file is.
  ---@param shown lookout.review.Shown
  ---@param line integer
  ---@return integer
  local function version_line(shown, line)
    return inline.line_in(lines_now(shown), shown.file.lines, line)
  end

  ---The line of the pane's head buffer that `line` of the version it shows is.
  ---@param shown lookout.review.Shown
  ---@param line integer
  ---@return integer
  local function buffer_line(shown, line)
    return shown.file.kind == "worktree" and inline.line_in(shown.file.lines, lines_now(shown), line) or line
  end

  ---gF: the cursor's line in the user's working tree, translated through drift from the head the file's
  ---lines were read at: the shown file's own span (the view just entered may still be reading its own), else the
  ---view's.
  ---Pressed in a real file, `line` is that file's own, which may have moved on from the head: it is the answer
  ---when gF opens that very file, and is taken back to the head's line first when it opens another checkout's.
  ---@param t lookout.review.Tab
  ---@param path lookout.RepoPath
  ---@param line integer
  ---@param kind lookout.ReviewBufKind   of the buffer gF was pressed in
  local function goto_worktree(t, path, line, kind)
    local target = t.review.target
    local root = target.kind == "branch" and target.root or session:facts().toplevel
    local abs = root .. "/" .. path
    local shown = t.shown and t.shown.file.path == path and t.shown or nil
    local span = shown and shown.span or t.span
    ---@param at integer
    local function go(at)
      if not view.goto_worktree(abs, at) then
        notify(not_in_worktree(path), WARN)
      end
    end
    if not span.head then
      return go(line)
    end
    local lines = shown and shown.file.lines
    local own ---@type integer?  the line, when gF opens the file it was pressed in
    if shown and kind == "worktree" then
      if shown.file.abs == abs then
        own = line
      else
        line = version_line(shown, line)
      end
    end
    if not lines then
      local read = read_lines(t, find(t.review.files, path))
      if not read.ok then
        return report(read.error)
      end
      lines = read.value.head
    end
    local diff = async.await(function(cb)
      objects:reads(span.need).diff(span.head, nil, { path }, 0, cb)
    end)
    if not diff.ok then
      return report(diff.error)
    end
    local changed = diff.value[1]
    if changed and changed.status == "D" then
      return notify(not_in_worktree(path), WARN)
    end
    go(own or inline.line_in(lines, review_core.apply_diff(lines, changed), line))
  end

  ---What an interdiff view shows: Interdiff's diffs, and the target's files they change (changed_since).
  ---@param t lookout.review.Tab
  ---@param baseline lookout.Baseline
  ---@param paths lookout.RepoPath[]
  ---@return lookout.Result   Result<lookout.review.ViewFiles>
  local function read_interdiff(t, baseline, paths)
    local pr = t.review.target.pr
    local wanted = need.pr_oids(pr.number, { baseline.reviewed })
    if not wanted.ok then
      return wanted
    end
    local got = async.await(function(cb)
      deps.interdiff:compute(pr.number, baseline, pr.head_oid, paths, cb)
    end)
    if not got.ok then
      return got
    end
    local diffs = by_path(got.value.diffs)
    local span = { need = wanted.value, base = baseline.reviewed, head = pr.head_oid }
    return result.ok({ span = span, files = changed_since(t.full_files.files, diffs), diffs = diffs })
  end

  ---`target` in the checkout the tab is reviewed in, which `:Review worktree` may change while git is read.
  ---@param t lookout.review.Tab
  ---@param target lookout.ReviewTarget
  ---@return lookout.Result  Result<lookout.ReviewTarget>
  local function in_checkout_of(t, target)
    local root = private_root(t.review.target)
    local moded = with_checkout(target, root)
    if root == private_root(t.review.target) then
      return moded
    end
    return in_checkout_of(t, target)
  end

  ---The PR of the tab as GitHub has it now, in the checkout it is reviewed in; a failure is said once.
  ---@param t lookout.review.Tab
  ---@return lookout.ReviewTarget?
  local function resolve_again(t)
    local again = resolve({ kind = "pr", number = t.review.target.pr.number })
    if again.ok then
      release(again.value) -- the tab keeps the one pin it holds
      again = in_checkout_of(t, again.value)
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
    local ask = ask_target(t)
    t.placements:forget_unreadable()
    local refreshed = async.await(function(cb)
      session:refresh("manual", cb)
    end)
    local limited = not refreshed.ok and refreshed.error.kind == "rate_limited"
    local fresh = t.review.target.pr and not limited and resolve_again(t) or nil
    if fresh then
      adopt(t, ask, fresh)
    elseif t.listing == "unreadable" then
      adopt(t, ask, t.review.target)
    end
    reload(t)
  end

  ---Each ReviewEffect, run in order by dispatch with the pane show its key claimed (if it opens a file) and the
  ---key press; `false` when it did not happen, which ends the run. A tab closed while a viewed mark is saved ends it
  ---too, but the mark is shown before it is stored, so what the save answers still counts: a failure is said, and a
  ---file marked viewed is review work done.
  ---`close` is always a decision's only effect (review_core.decide), so none runs on the tab it closed.
  ---@type table<string, fun(t: lookout.review.Tab, e: lookout.ReviewEffect, claim: integer?, ctx: lookout.ReviewKeyCtx): boolean?>
  local EFFECTS = {
    apply = function(t, e, claim)
      local saved = settle(function(cb)
        t.state:apply(e.changes, cb)
      end, function(late)
        if not late.ok then
          report(late.error)
        elseif e.changes[1].kind == "put_viewed" then
          record_late(t)
        end
      end)
      if not saved and claim and claim == t.seq.show then
        -- the state's redraw took the panel cursor on to the next file, which will not open
        t.follow = e.changes[1].viewed.path
        render_panel(t)
      end
      return saved
    end,
    record_reviewed = record,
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
        return read_view(t, e.view)
      end)
    end,
    interdiff = function(t, e)
      return deps.interdiff ~= nil and enter_view(t, e.view, function()
        return read_interdiff(t, e.view.baseline, e.paths)
      end)
    end,
    follow_view = follow_view,
    goto_worktree = function(t, e, _, ctx)
      goto_worktree(t, e.path, e.line, ctx.buf_kind)
    end,
    open_url = function(_, e)
      open_url(e.url)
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

  ---The page of a working-tree file of a branch review: the file at the branch's last commit, at the line there that
  ---`line` of `now` is, wherever uncommitted edits moved it. Nil when it cannot be told, which is said: a read that
  ---failed, or a file that commit does not have.
  ---@param t lookout.review.Tab
  ---@param path lookout.RepoPath
  ---@param now string[]   the file's lines as I have them
  ---@param line integer
  ---@return string?
  local function committed_url(t, path, now, line)
    local r, tip = session:facts().github.repo, tip_of(t.review.target)
    local entry = find(t.full_files and t.full_files.files or {}, path)
    local wanted = need.oids({ tip })
    if not wanted.ok then
      return report(wanted.error)
    end
    local reads = objects:reads(wanted.value)
    local diff = async.await(function(cb)
      reads.diff(tip, nil, { path, entry and entry.old_path }, 0, cb) -- both paths, or git shows a rename as added
    end)
    if not diff.ok then
      return report(diff.error)
    end
    local changed = by_path(diff.value)[path]
    if changed and changed.status == "A" then
      return notify(("lookout: %s is in no commit yet, so GitHub has no page for it"):format(text.single_line(text.sanitize(path))), WARN)
    end
    local at_tip = changed and changed.old_path or path
    if changed and changed.binary then
      return urls.blob(r, tip, at_tip)
    end
    local lines = async.await(function(cb)
      reads.show(tip, at_tip, cb)
    end)
    if not lines.ok then
      return report(lines.error)
    end
    return urls.blob(r, tip, at_tip, inline.line_in(content.of_buffer(now, lines.value), lines.value, line))
  end

  ---The page of the file line under the cursor in the pane: at the commit the pane's file was read at (the view just
  ---entered may still be reading its own), in a real file at the line of that commit the cursor's is, wherever local
  ---commits and unsaved edits moved it. In the split's base window, and for a file the head lacks, the base's page.
  ---@param t lookout.review.Tab
  ---@param shown lookout.review.Shown
  ---@param ctx lookout.ReviewKeyCtx
  ---@param base_line integer?   the base's line, when that is where gx was pressed
  ---@return string?
  local function pane_url(t, shown, ctx, base_line)
    local r, file, head = session:facts().github.repo, shown.file, shown.span.head
    if base_line or file.deleted then
      return urls.blob(r, file.base, file.base_path, base_line)
    elseif not head then
      local snap = view.snapshot(t.review.target.root, shown.head)
      return committed_url(t, file.path, snap and snap.lines or file.lines, ctx.line)
    end
    return urls.blob(r, head, file.path, ctx.buf_kind == "worktree" and version_line(shown, ctx.line) or ctx.line)
  end

  ---The page of a file or hunk line of the panel, at the view's head; the base's for a file the head lacks.
  ---@param t lookout.review.Tab
  ---@param path lookout.RepoPath
  ---@param line integer?
  ---@return string?
  local function listed_url(t, path, line)
    local r, entry, span = session:facts().github.repo, find(t.review.files, path), t.span
    if not (entry and span) then
      return nil -- a line of a panel whose files are gone
    elseif entry.status == "D" then
      return urls.blob(r, span.base, path)
    elseif not span.head then
      return committed_url(t, path, t.full_files and t.full_files.contents[path] or {}, line or 1)
    end
    return urls.blob(r, span.head, path, line)
  end

  ---gx: the page of the pane's or the panel's line.
  ---@param t lookout.review.Tab
  ---@param ctx lookout.ReviewKeyCtx
  ---@param base_line integer?   the line pressed on in the split's base window
  local function browse(t, ctx, base_line)
    local r, target = session:facts().github.repo, t.review.target
    local shown, url = t.shown, nil
    if ctx.buf_kind ~= "panel" then
      url = shown and pane_url(t, shown, ctx, base_line)
    else
      local a = ctx.action
      if a == nil then
        url = nil
      elseif a.kind == "commit" then
        url = urls.commit(r, a.sha)
      elseif a.kind == "file" then
        url = listed_url(t, a.path)
      elseif a.kind == "hunk" then
        url = listed_url(t, a.path, a.line)
      elseif a.kind == "thread" then
        for _, th in ipairs(t.state:threads()) do
          if th.id == a.id then
            url = urls.thread(r, th.comments[1].url)
          end
        end
      elseif a.kind ~= "draft" then
        url = target_url(r, target)
      end
    end
    if url then
      open_url(url)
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
  ---@return lookout.review.Tab
  local function new_tab(page, key, live, state, target)
    local t = {
      page = page,
      key = key,
      live = live,
      state = state,
      review = review_core.new(target, {}),
      diffs = {},
      commits = {},
      description = description_of(target),
      lines = {},
      attached = {},
      placed = { drafts = {}, notes = {} },
      listing = "reading",
      items = {},
      editing = {},
      seq = { target = 0, view = 0, show = 0, asked = 0, adopted = 0 },
    }
    t.placements = deps.placements({
      objects = objects,
      state = state,
      token = live,
      notify = notify,
      content_of = function(path)
        return t.full_files and t.full_files.contents[path]
      end,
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
      note_review_work = function()
        if tabs[page] then
          self:note_review_work(page)
        else
          record_late(t)
        end
      end,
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
        if t.listing ~= "unreadable" then
          place(t)
        end
        render_panel(t)
      end, async.surface)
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
    local resolved = resolve(request)
    if not resolved.ok then
      return report(resolved.error)
    end
    local pin_owned = async.on_stale(function()
      release(resolved.value)
    end)
    local moded = with_checkout(resolved.value, nil)
    if not moded.ok then
      release(resolved.value)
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
      release(target)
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
    local t = new_tab(page, key, live, state, target)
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
    end, async.surface)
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
    local pr = t.review.target.pr
    if pr then
      release(t.review.target)
      -- its failures are passed to `background` by Checkouts
      checkouts:release(pr.number, function() end)
    end
    view.close_tab(tab)
  end

  ---The picker over a good index's PRs, `:Review` of the choice; one line when it lists none.
  ---@param index lookout.PrIndex
  local function offer(index)
    local list = target_core.pick_list(index, viewer_of(index.prs))
    if list.kind == "none" then
      notify("lookout: no open PRs", INFO)
      return
    end
    local now = ports.now()
    local entries = vim.tbl_map(function(p)
      return pick_entry(p, now)
    end, list.prs)
    ports.picker.pick(entries, { header = target_core.hidden_line(list.count) }, function(entry)
      if entry then
        self:open({ kind = "pr", number = entry.pr.number })
      end
    end)
  end

  function self:pick()
    local index = index_machine.good_index(session:index_state())
    if index then
      return offer(index)
    end
    -- No good index (none read yet, or the last read failed): the user asked for the PRs, so a manual
    -- refresh reads them. Its loud failure is the Session's to show, at ERROR every time (AD-13), never
    -- "no open PRs"; a quiet one the Session keeps quiet, so it is named here.
    session:refresh("manual", function(answer)
      if answer.ok then
        return offer(assert(index_machine.good_index(answer.value), "review: a refresh that answered ok holds a good index"))
      elseif result.split(answer.error).kind == "quiet" then
        report(answer.error)
      end
    end)
  end

  function self:worktree(tab)
    local t = tabs[tab]
    local target = t and t.review.target
    if not (target and target.kind == "open_pr") then
      notify("lookout: :Review worktree reopens an open PR's review in a private checkout", WARN)
      return
    end
    local ask = ask_target(t)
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
        local moded = with_checkout(t.review.target, made.value.root)
        if not moded.ok then
          return report(moded.error)
        end
        taken = adopt(t, ask, moded.value)
        ask = t.seq.adopted -- an R asked later was taken meanwhile: the checkout is for what it brought
      end
    end, async.surface)
  end

  function self:status(tab)
    local t = tabs[tab]
    return t and review_core.summary(t.review, doc_of(t)) or ""
  end

  function self:handle(tab)
    local t = tabs[tab]
    return t and t.handle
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
        at = buffer_line(t.shown, ctx.line)
      end
      t.shown = vim.tbl_extend("force", t.shown, { line = at })
    end
    local panel = ctx.buf_kind == "panel" and ctx.action or nil
    if action == "browse" or (action == "open" and panel and panel.kind == "target") then
      return async.view(t.live, function()
        browse(t, ctx, base_line)
      end, async.surface)
    end
    local d = review_core.decide(t.review, doc_of(t), action, {
      line = ctx.line,
      panel = ctx.action,
      path = ctx.buf_kind ~= "panel" and t.shown and t.shown.file.path or nil,
      loading = t.loading,
      now = ports.now(),
    })
    t.review = d.review
    if #d.effects == 0 then
      return
    end
    local shown_again = action == "open" and panel and panel.kind == "file" and t.shown and t.shown.file.path == panel.path
      and t.shown.span == t.span -- else its stops are lines of the view it was opened in
    local effects = shown_again and to_next_change(d.effects, t.shown) or d.effects
    local opens, redraws = opening(effects)
    local claim ---@type integer?
    if opens then
      -- the pane and the panel cursor go where this key says, over an earlier key's file still on its way
      claim = claim_pane(t)
      t.follow = redraws and opens or nil
    end
    async.view(t.live, function()
      for _, e in ipairs(effects) do
        if EFFECTS[e.kind](t, e, claim, ctx) == false then
          return
        end
      end
    end, async.surface)
  end

  function self:note_review_work(tab)
    local t = tabs[tab]
    if not t then
      return
    end
    async.view(t.live, function()
      record(t)
    end, async.surface)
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

  ---A branch review's file edited (debounced by the caller): BranchReview's diff and relocations and the
  ---edited content's blob, read in parallel; then the entry's counts, blob and content taken, the
  ---relocations applied, the notes placed on the new content, the panel and the pane redrawn (FR-064). A
  ---binary file's buffer lines are not its content: its bytes on disk are hashed again, and nothing else
  ---changes. Either read failing is one message and changes nothing: an
  ---entry never keeps the blob of content it no longer shows, and the next edit reads both again. The
  ---edit belongs to the whole branch's files: a narrowed view keeps its commit's own diff and counts
  ---until widened, and the shown file stays the real one it is, whatever view is current.
  ---@param t lookout.review.Tab
  ---@param snap lookout.BufferSnapshot
  local function branch_changed(t, snap)
    local loaded = t.full_files
    if not loaded then
      return -- the branch's files never loaded: no file of it is shown
    end
    local was, known, entry = loaded.diffs[snap.path], loaded.contents[snap.path], find(loaded.files, snap.path)
    local file = was and was.binary and { kind = "binary", content = known }
      or { kind = "file", content = content.of_buffer(snap.lines, known) }
    local got = async.all({
      function(cb)
        if file.kind == "binary" then
          return cb(result.ok({ diff = was, changes = {} }))
        end
        local edit = { path = snap.path, base_path = entry and entry.old_path or snap.path, was = known, now = snap.lines }
        deps.branch:on_change(t.review.target, edit, doc_of(t), cb)
      end,
      function(cb)
        hash_now(t.review.target.root, snap.path, file, cb)
      end,
    })
    local failed = first_failure(got)
    if failed then
      return report(failed.error)
    end
    local changed, blob, full = got[1].value, got[2].value, t.full_files
    local additions, deletions = counted(changed.diff)
    t.full_files = {
      files = vim.tbl_map(function(f)
        if f.path ~= snap.path then
          return f
        end
        return vim.tbl_extend("force", f, { additions = additions, deletions = deletions, blob = blob })
      end, full.files),
      diffs = vim.tbl_extend("force", full.diffs, { [snap.path] = changed.diff }),
      contents = vim.tbl_extend("force", full.contents, { [snap.path] = file.content }),
      commits = full.commits,
    }
    if t.review.view.kind == "full" then
      t.diffs = t.full_files.diffs
      take_files(t, t.full_files.files)
    else
      take_files(t, review_core.at_head(t.review.files, t.full_files.files)) -- a mark is on what I have now
    end
    apply_relocations(t, changed.changes)
    place(t)
    render_panel(t)
    local shown = t.shown
    if shown and shown.file.kind == "worktree" and shown.file.path == snap.path then
      present(t, rerendered(shown.file, file.content), shown.span)
    end
  end

  ---Takes the edit `snap` holds once the earlier one of its file, still being read, is taken: that one's
  ---relocations are what this one's start from. A later edit takes the place of one still waiting.
  ---@param t lookout.review.Tab
  ---@param snap lookout.BufferSnapshot
  local function take_edit(t, snap)
    local path = assert(snap.path, "review: an edit is of a file of the working tree")
    local running = t.editing[path]
    if running then
      running.next = snap
      return
    end
    running = {}
    t.editing[path] = running
    async.view(t.live, function()
      local at = snap ---@type lookout.BufferSnapshot?
      while at do
        running.next = nil
        branch_changed(t, at)
        at = running.next
      end
      t.editing[path] = nil
    end, function(raised)
      t.editing[path] = nil
      async.surface(raised)
    end)
  end

  function self:buf_changed(bufnr)
    if not deps.branch then
      return
    end
    for _, t in pairs(tabs) do
      local target = t.review.target
      local a = t.attached[bufnr]
      if target.kind == "branch" and a and a.buf_kind == "worktree" then
        local snap = view.snapshot(target.root, bufnr)
        if snap and snap.path then
          take_edit(t, snap)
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
    end, async.surface)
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
  if deps.interdiff then
    keys.register("interdiff", function(ctx)
      self:dispatch(ctx.tab, "interdiff", ctx)
    end)
  end

  return self
end

return M
