-- orchestrator/review: the review tab (AD-1, AD-20, AD-24, AD-25; FR-030 to FR-040, FR-063, FR-064).
-- Types: lookout.ReviewOrchestrator, lookout.ReviewDeps, lookout.ReviewPorts, lookout.ReviewHandle
-- (types/review.lua, CT-5). One per Session. Every public method returns at once; the work runs in a
-- coroutine (async.run) and calls the tab's lookout.Token after every await, so work for a closed tab
-- is dropped before it draws (NFR-006, tests/matrix/stale_work_spec.lua).
--
--   open(request, at?)   targets:resolve; for an open PR, whether the user's checkout holds its branch
--                        (checked out, with the divergence) or not (snapshot); the tab's ReviewState
--                        (deps.states) loaded; only then a new tab (an unresolvable request or an
--                        unloadable state opens none and says why once); on_open subscribers get the
--                        ReviewHandle; the reviewed head (open PRs, AD-20); the span the files run
--                        between and the files, with generated flags; then the first file (or `at`),
--                        its base and head read in parallel; only then the panel (it never claims a
--                        count it has not read: files that cannot be read leave its header alone), so
--                        it appears beside the file, never beside an empty pane (a review R rebuilds
--                        at a pushed head draws its panel first: its pane already shows a file).
--                        A branch review covers merge base..what I have now (AS-069): a file loaded in
--                        a buffer is its lines, unsaved edits included, else the file on disk, and a
--                        tracked file changed only in a buffer is listed too; its notes whose code
--                        moved since they were stored are put at their new lines before the panel
--                        draws (FR-107). The loaded buffers are listed here (nvim_list_bufs): the view
--                        port snapshots one buffer and lists none.
--   dispatch(tab, ...)   review_core.decide, then its effects in order, the tab's token called after
--                        each await. A key whose effects open a file claims the pane when it is pressed,
--                        so a later key's file wins over one still on its way; when they also redraw
--                        the panel (<Space>), the panel cursor is on that file at the first redraw. gx
--                        (browse) builds its URL here: DecideCtx has no repository; <CR> on the
--                        target's identity or byline line is gx too, opening the target (AS-024).
--                        <CR> on the panel line of the file the pane already shows moves the pane to
--                        that file's next change after the pane's line, wrapping to the first, so
--                        repeated <CR> walks its changes (AS-024). The pane's line is the one Review
--                        last put it at, or saw in a key pressed in the pane: the view port's cursor
--                        is the panel's while <CR> is pressed there, and ]c / [c never reach Review.
--   close(tab)           keys detached from every buffer the tab attached, the state closed, the PR's
--                        pin released and its private checkout offered for removal (checkouts:release),
--                        the tab closed.
--   worktree(tab)        Checkouts:create as the read inside objects:read_objects(need.pr(n)), then the
--                        same tab reopened `checked out · private`; a failure is one message and the
--                        snapshot review stays.
--   pick()               core/target's pick list over the Session's index, `:Review` of the choice.
--                        Without a good index it refreshes manually first: a failed read is the
--                        Session's one line (a quiet one is named here), never "no open PRs".
--   note_review_work     records the loaded head once per head (review_core.should_record).
--   buf_changed(bufnr)   a branch review's edited file: BranchReview's diff and relocations, applied
--                        through the state, the notes placed on the new content, the panel and pane
--                        redrawn (FR-064): a note BranchReview moved is listed moved (↷), one whose code
--                        the edit rewrote outdated.
--   reload_state(tab)    state:reload (FocusGained, AD-4); the state's subscriber redraws. It and R
--                        forget the unreadable drifts first, so each is read again once.
--
-- The lease (AD-22): Targets pins a PR it resolves; the tab holds that one pin until close, and every
-- open that ends before its tab exists releases it. `R` resolves the PR again (one more pin) and
-- releases one, so the tab keeps one. Only PR targets are pinned.
--
-- Spans: every object read runs through objects:reads(span.need): need.pr(n) for a PR (from the merge
-- base of its base and head), need.oids for a commit (from its parent), a catch-up (from `from`) and a
-- branch (from its merge base, to the working tree); a narrowed view reads its commit's own diff, the
-- interdiff the reviewed head's. Failures are shown once: an object_missing was already shown by the
-- ObjectStore (FR-074), any other through `notify` at ERROR. A note written at another commit whose drift
-- cannot be read is placed outdated and said once per drift key at WARN, naming its path, commit and why;
-- the next reload (R, FocusGained) reads it again. A draft's is Comments' to say.

local async = require("lookout.async")
local branch_review = require("lookout.orchestrator.branch_review")
local drafts = require("lookout.core.drafts")
local drift = require("lookout.core.drift")
local generated = require("lookout.core.generated")
local index_machine = require("lookout.core.index_machine")
local inline = require("lookout.core.inline")
local need = require("lookout.core.object_need")
local notes = require("lookout.core.notes")
local panel = require("lookout.core.panel")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_core = require("lookout.core.review")
local target_core = require("lookout.core.target")
local text = require("lookout.core.text")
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

---Where the drafts and notes stand against the loaded content (lookout.DraftDrift, CT-6): written on it
---(head), or the drift read for one written at another commit, or that drift could not be read
---(unreadable: drafts.place and notes.place put the item outdated).
---@type lookout.DraftDrift, lookout.DraftDrift
local AT_HEAD, UNREADABLE = { kind = "head" }, { kind = "unreadable" }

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

---What the pane shows: the file, its head lines and the span they were read over (a narrowed or
---widened view keeps showing the file it had until another is opened).
---@class lookout.review.Shown
---@field file lookout.PaneFile
---@field head_lines string[]
---@field span lookout.review.Span
---@field line integer   the pane's cursor line as Review last put it there or saw it in a pane key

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
---@field review lookout.Review
---@field full lookout.review.Span?                       the whole target's span, once read
---@field full_files lookout.review.Files?
---@field listing lookout.review.Listing
---@field follow lookout.RepoPath?                        the file a dispatch that redraws the panel opens:
---                                                       the panel cursor goes to its line at the next draw
---@field span lookout.review.Span?                       the current view's
---@field diffs table<lookout.RepoPath, lookout.FileDiff>  the current view's
---@field commits lookout.LogCommit[]
---@field description string[]
---@field lines lookout.PanelLine[]
---@field attached table<integer, lookout.review.Attached>
---@field shown lookout.review.Shown?
---@field first_ranges table<string, lookout.LineRange>  by note id: the range each working-tree lines note
---                                                       had when the tab first saw it (FR-064's ↷)
---@field drifts table<string, lookout.DraftDrift>          by drift_key: a read drift for the span's life; an
---                                                       unreadable one until the next reload reads it again
---@field reading table<string, lookout.review.Reading>    by drift_key: the reads out for the span, each
---                                                       joined by every placement that needs it meanwhile
---@field placed { drafts: lookout.PlacedDraft[], notes: lookout.PlacedNote[] }
---@field items { fn: fun(action: lookout.PanelAction) }[]
---@field seq { view: integer, show: integer }
---@field unsubscribe fun()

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

---The new side of a zero-context diff laid over its old side (no diff: `base` unchanged).
---@param base string[]
---@param diff lookout.FileDiff?
---@return string[]
local function apply_diff(base, diff)
  local out, at = {}, 1
  for _, h in ipairs(diff and diff.hunks or {}) do
    local before = h.old_count == 0 and h.old_start or h.old_start - 1
    vim.list_extend(out, base, at, before)
    vim.list_extend(out, h.new_lines)
    at = before + h.old_count + 1
  end
  return vim.list_extend(out, base, at, #base)
end

---Lines as file content, the way git hashes a blob.
---@param lines string[]
---@return string
local function content(lines)
  return #lines == 0 and "" or table.concat(lines, "\n") .. "\n"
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

---The first of `hunks` (ascending change lines) after `line`, wrapping to the first; nil for none.
---@param hunks integer[]
---@param line integer
---@return integer?
local function next_change(hunks, line)
  for _, h in ipairs(hunks) do
    if h > line then
      return h
    end
  end
  return hunks[1]
end

---<CR> on the panel line of the file `shown` holds: the effects with its open_file at the file's next
---change after the pane's line (AS-024).
---@param effects lookout.ReviewEffect[]
---@param shown lookout.review.Shown
---@return lookout.ReviewEffect[]
local function to_next_change(effects, shown)
  local line = next_change(shown.file.render.hunks, shown.line)
  return vim.tbl_map(function(e)
    return e.kind == "open_file" and vim.tbl_extend("force", e, { line = line }) or e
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

---A section's live items' values, by id.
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

---@param side lookout.Side
---@param commit lookout.Sha
---@param path lookout.RepoPath
---@return string
local function drift_key(side, commit, path)
  return ("%s|%s|%s"):format(side, commit, path)
end

---The open PR's private checkout root, when the target is reviewed there.
---@param target lookout.ReviewTarget
---@return string?
local function private_root(target)
  local mode = target.kind == "open_pr" and target.mode
  return mode and mode.kind == "checked_out" and mode.owner == "private" and mode.root or nil
end

---The review's commit `sha` names the head of.
---@param target lookout.ReviewTarget
---@return lookout.Sha?   nil: the working tree
local function head_of(target)
  if target.pr then
    return target.pr.head_oid
  elseif target.kind == "commit" then
    return target.sha
  elseif target.kind == "since_last_look" then
    return target.to
  end
  return nil
end

---@param actor lookout.Actor
---@return string
local function who(actor)
  return actor.kind == "user" and actor.login or "unknown"
end

---@param now integer
---@param at integer
---@return string
local function ago(now, at)
  local s = now - at
  if s < 3600 then
    return ("%dm ago"):format(math.max(0, math.floor(s / 60)))
  elseif s < 86400 then
    return ("%dh ago"):format(math.floor(s / 3600))
  end
  return ("%dd ago"):format(math.floor(s / 86400))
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
    text = ("#%d %s · %s · %s · +%d −%d"):format(p.number, p.title, who(p.author), ago(now, p.updated_at), additions, deletions),
    preview = preview,
  }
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
---@param base string[]
---@param head string[]
---@return lookout.PaneFile
local function pane_file(path, root, sha, base, head)
  local render = inline.render(base, head)
  if root then
    return { kind = "worktree", path = path, abs = root .. "/" .. path, base_lines = base, render = render }
  end
  return { kind = "object", path = path, sha = sha, lines = head, base_lines = base, render = render }
end

---A shown working-tree file with its head now `head`: the same real file (its own path under its own
---root, whatever view is current), diffed again over the base it was shown against.
---@param file lookout.PaneFile   a worktree PaneFile
---@param head string[]
---@return lookout.PaneFile
local function rerendered(file, head)
  return vim.tbl_extend("force", file, { render = inline.render(file.base_lines, head) })
end

-- Shell ---------------------------------------------------------------------------------------------------

---A raise in a flow is a defect: re-raised on the main loop, so it surfaces without unwinding through the
---port callback that resumed the flow.
---@param msg string
local function surface(msg)
  vim.schedule(function()
    error(msg, 0)
  end)
end

---@param fn fun()
local function run(fn)
  async.run(fn, surface)
end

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

  ---Shows a failure once: the ObjectStore already showed an object_missing (FR-074).
  ---@param e lookout.Error
  local function report(e)
    if e.kind ~= "object_missing" then
      notify(result.describe(e), ERROR)
    end
  end

  ---Awaits `start` for the tab and shows its failure once. False when the tab went stale.
  ---@param t lookout.review.Tab
  ---@param start fun(cb: lookout.Callback<any>)
  ---@return boolean
  local function settle(t, start)
    local got = async.await(start)
    if not t.live() then
      return false
    end
    if not got.ok then
      report(got.error)
    end
    return true
  end

  ---Reloads the tab's state (AD-4); the state's subscriber redraws. False when the tab went stale.
  ---@param t lookout.review.Tab
  ---@return boolean
  local function reload(t)
    return settle(t, function(cb)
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

  ---An open PR's target in the checkout that holds its head: lookout's private one at `private_root`,
  ---else the user's when HEAD is on the PR's branch, else the snapshot `target` is. Nil when stale.
  ---@param target lookout.ReviewTarget
  ---@param private_root string?
  ---@param live lookout.Token
  ---@return lookout.Result?  Result<lookout.ReviewTarget>
  local function with_checkout(target, private_root, live)
    if target.kind ~= "open_pr" then
      return result.ok(target)
    end
    local root, owner, at
    if private_root then
      local list = async.await(ports.git.worktree_list)
      if not live() then
        return nil
      end
      if not list.ok then
        return list
      end
      for _, w in ipairs(list.value) do
        if w.dir == private_root then
          at = w.head
        end
      end
      root, owner, at = private_root, "private", at or target.pr.head_oid
    else
      local facts = async.await(ports.git.facts)
      if not live() then
        return nil
      end
      if not facts.ok then
        return facts
      end
      local head = facts.value.head
      if not (head.kind == "branch" and head.name == target.pr.head_ref) then
        return result.ok(target_core.of_detail({ core = target.pr, state = { kind = "open" } }))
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
      if not live() then
        return nil
      end
      local failed = first_failure(counts)
      if failed then
        return failed
      end
      local_only, pr_only = counts[1].value, counts[2].value
    end
    local mode = { kind = "checked_out", owner = owner, root = root, local_only = local_only, pr_only = pr_only }
    return result.ok(target_core.of_detail({ core = target.pr, state = { kind = "open" } }, mode))
  end

  -- Spans and files -----------------------------------------------------------------------------------------

  ---The whole target's span; a PR's base is the merge base of its base and head. Nil when stale.
  ---@param target lookout.ReviewTarget
  ---@param live lookout.Token
  ---@return lookout.Result?  Result<lookout.review.Span>
  local function full_span(target, live)
    if target.pr then
      local wanted = need.pr(target.pr.number)
      local base = async.await(function(cb)
        objects:reads(wanted).merge_base(target.pr.base_oid, target.pr.head_oid, cb)
      end)
      if not live() then
        return nil
      end
      return base.ok and result.ok({ need = wanted, base = base.value, head = target.pr.head_oid }) or base
    end
    local base, head, root
    if target.kind == "commit" then
      base, head = target.parent or EMPTY_TREE[#target.sha], target.sha
    elseif target.kind == "since_last_look" then
      base, head = target.from, target.to
    else
      base, root = target.merge_base, target.root
    end
    local wanted = need.oids(vim.tbl_filter(function(s)
      return s ~= EMPTY_TREE[#s]
    end, { head or base, base }))
    return wanted.ok and result.ok({ need = wanted.value, base = base, head = head, root = root }) or wanted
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

  ---Each present working-tree file as I have it now (AS-069), with its blob (that content hashed) and its
  ---diff: a file loaded in a buffer is the buffer's lines, diffed again from the merge base when they are
  ---not the file on disk; any other is the file on disk, the base with git's diff laid over it. A loaded
  ---file git reports no change for is added to the changes ("M") when its buffer differs from the merge
  ---base: a tracked file changed only in unsaved edits. One the merge base lacks (its `show` fails
  ---local_failed) is no file git tracks, or git would have reported it, and is left out.
  ---@param span lookout.review.Span   a working tree's
  ---@param changes lookout.FileChange[]   git's, from the files on disk
  ---@param diffs table<lookout.RepoPath, lookout.FileDiff>   git's, from the files on disk
  ---@param live lookout.Token
  ---@return lookout.Result?  Result<{ changes: lookout.FileChange[], blobs: table<lookout.RepoPath, lookout.Sha>, contents: table<lookout.RepoPath, string[]>, diffs: table<lookout.RepoPath, lookout.FileDiff> }>
  local function worktree_files(span, changes, diffs, live)
    local reads, loaded = objects:reads(span.need), loaded_lines(assert(span.root, "a working tree's span has a root"))
    local reported, unreported = {}, {}
    for _, c in ipairs(changes) do
      reported[c.path], reported[c.previous_path or c.path] = true, true
    end
    local candidates = vim.tbl_filter(function(c)
      return c.status ~= "D"
    end, changes)
    local paths = vim.tbl_keys(loaded)
    table.sort(paths)
    for _, p in ipairs(paths) do
      if not reported[p] then
        unreported[p] = true
        candidates[#candidates + 1] = { path = p, status = "M" }
      end
    end
    local got = async.all(vim.tbl_map(function(c)
      return function(cb)
        local function take(base) -- nil: the merge base lacks the file
          local disk, lines = apply_diff(base or {}, diffs[c.path]), loaded[c.path]
          local edited = lines ~= nil and not vim.deep_equal(lines, disk)
          local now, diff = edited and lines or disk, edited and branch_review.diff(c.path, base, lines) or diffs[c.path]
          if unreported[c.path] and #(diff and diff.hunks or {}) == 0 then
            return cb(result.ok(nil)) -- the buffer holds the merge base's lines: nothing changed
          end
          ports.git.hash_object(content(now), function(blob)
            if not blob.ok then
              return cb(blob)
            end
            cb(result.ok({ blob = blob.value, content = now, diff = diff }))
          end)
        end
        if c.status == "A" then
          return take(nil)
        end
        reads.show(span.base, c.previous_path or c.path, function(base)
          if base.ok then
            return take(base.value)
          end
          cb(unreported[c.path] and base.error.kind == "local_failed" and result.ok(nil) or base)
        end)
      end
    end, candidates))
    if not live() then
      return nil
    end
    local out = { changes = vim.list_slice(changes), blobs = {}, contents = {}, diffs = vim.tbl_extend("force", {}, diffs) }
    for i, c in ipairs(candidates) do
      local file = got[i]
      if not file.ok then
        return file
      elseif file.value then
        if unreported[c.path] then
          out.changes[#out.changes + 1] = c
        end
        out.blobs[c.path], out.contents[c.path], out.diffs[c.path] = file.value.blob, file.value.content, file.value.diff
      end
    end
    return result.ok(out)
  end

  ---The span's files, their diffs and generated flags, and (with `log_head`) the commits up to it. A
  ---working tree's files are read as I have them now before check-attr, which marks every one listed.
  ---Nil when stale.
  ---@param span lookout.review.Span
  ---@param log_head lookout.Sha?
  ---@param live lookout.Token
  ---@return lookout.Result?  Result<lookout.review.Files>
  local function read_files(span, log_head, live)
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
    if not live() then
      return nil
    end
    local failed = first_failure(got)
    if failed then
      return failed
    end
    local changes, diffs = got[1].value, by_path(got[2].value)
    local blobs, contents = {}, {}
    if span.head == nil then
      local now = worktree_files(span, changes, diffs, live)
      if now == nil or not now.ok then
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
      if not live() then
        return nil
      end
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

  ---A drift read the tab still needs: the item's side, commit and path, whether a note wants it, and the
  ---start answering the Drift from the content the items were written on to the loaded one.
  ---@class lookout.review.DriftRead
  ---@field key string
  ---@field commit lookout.Sha
  ---@field path lookout.RepoPath
  ---@field of_note boolean
  ---@field start fun(cb: lookout.Callback<lookout.Drift>)

  ---A drift read out: whether a note waits on it (its failure is said then), and the placements waiting.
  ---@class lookout.review.Reading
  ---@field of_note boolean
  ---@field waiting fun()[]

  ---The drift reads the document's drafts and notes written at another commit still need, one per key.
  ---A need that cannot be built is a read that fails at once, so it is said like any other failure.
  ---@param t lookout.review.Tab
  ---@return lookout.review.DriftRead[]
  local function missing_drifts(t)
    local span, doc, pr = t.full, doc_of(t), t.review.target.pr
    if not (span and span.head) then
      return {}
    end
    local out, by_key = {}, {} ---@type lookout.review.DriftRead[], table<string, lookout.review.DriftRead>
    local function want(side, commit, path, of_note)
      local k = drift_key(side, commit, path)
      if commit == span.head or t.drifts[k] then
        return
      elseif by_key[k] then
        by_key[k].of_note = by_key[k].of_note or of_note
        return
      end
      local read = { key = k, commit = commit, path = path, of_note = of_note } ---@type lookout.review.DriftRead
      by_key[k], out[#out + 1] = read, read
      local wanted = pr and need.pr_oids(pr.number, { commit }) or need.oids({ commit, span.head })
      if not wanted.ok then
        read.start = function(cb)
          cb(wanted)
        end
        return
      end
      local reads = objects:reads(wanted.value)
      local function between(from, to, cb)
        reads.show(from, path, function(a)
          if not a.ok then
            return cb(a)
          end
          reads.show(to, path, function(b)
            if not b.ok then
              return cb(b)
            end
            cb(result.ok(drift.compute(a.value, b.value)))
          end)
        end)
      end
      read.start = function(cb)
        if side == "RIGHT" then
          return between(commit, span.head, cb)
        end
        -- LEFT: the base GitHub diffed `commit` against, to the base the tab loaded; only a PR has one
        if not pr then
          return cb(result.err(local_failed("review.drift", ("a LEFT-side line at %s has no PR base"):format(commit))))
        end
        reads.merge_base(pr.base_oid, commit, function(base)
          if not base.ok then
            return cb(base)
          end
          between(base.value, span.base, cb)
        end)
      end
    end
    for _, d in ipairs(live_values(doc.drafts)) do
      if d.kind ~= "file" then
        want(d.side, d.commit, d.path, false)
      end
    end
    for _, n in ipairs(live_values(doc.notes)) do
      if n.kind ~= "file" and n.rev.kind == "commit" then
        want("RIGHT", n.rev.sha, n.path, true)
      end
    end
    return out
  end

  ---Forgets the tab's unreadable drifts, so the next placement reads them again: at the start of an R or
  ---a FocusGained reload, never at the state's "reloaded" that ends one, as R's own reload of the PR
  ---(a new span) has read them afresh by then, and forgetting there would read each a second time.
  ---@param t lookout.review.Tab
  local function forget_unreadable(t)
    for k, at in pairs(t.drifts) do
      if at.kind == "unreadable" then
        t.drifts[k] = nil
      end
    end
  end

  ---Says once per drift key that the notes on `read`'s path written at its commit are outdated because
  ---how that file changed since could not be read, and why, as Comments says it for drafts (Comments
  ---reads a draft's drift for the file pane's signs and warns there, so a draft's failure is not said
  ---twice). The key stays unreadable until the next reload (R, FocusGained) forgets it.
  ---@param read lookout.review.DriftRead
  ---@param e lookout.Error
  local function say_unreadable(read, e)
    local why = result.describe(e):gsub("^lookout: ", "")
    local where = text.single_line(text.sanitize(read.path))
    notify(("lookout: notes on %s written at %s are outdated, as how that file changed since could not be read (%s); R reads it again"):format(where, read.commit:sub(1, 7), why), WARN)
  end

  ---Keeps the range each working-tree lines note has the first time the tab sees it, before any
  ---relocation of the tab moves it: a note placed elsewhere since is listed moved (↷).
  ---@param t lookout.review.Tab
  local function remember_ranges(t)
    for _, n in ipairs(live_values(doc_of(t).notes)) do
      if n.kind == "lines" and n.rev.kind == "worktree" and not t.first_ranges[n.id] then
        t.first_ranges[n.id] = n.range
      end
    end
  end

  ---The document's drafts and notes placed on the loaded files: drafts through drafts.place_all, notes
  ---written at a commit through notes.place, working-tree notes on the content the tab has for their file
  ---through branch_review.place. One whose drift is still unread is left out until it is.
  ---@param t lookout.review.Tab
  ---@return { drafts: lookout.PlacedDraft[], notes: lookout.PlacedNote[] }
  local function placements(t)
    remember_ranges(t)
    local doc, head = doc_of(t), t.full and t.full.head
    ---Where a line item on `side` written at `commit` stands: on the loaded head, or as its drift was
    ---read; nil while that drift is unread.
    ---@return lookout.DraftDrift?
    local function at(side, commit, path)
      return commit == head and AT_HEAD or t.drifts[drift_key(side, commit, path)]
    end
    local ready = vim.tbl_filter(function(d)
      return d.kind == "file" or at(d.side, d.commit, d.path) ~= nil
    end, live_values(doc.drafts))
    local out = { drafts = drafts.place_all(ready, at), notes = {} }
    local contents = t.full_files and t.full_files.contents or {}
    for _, n in ipairs(live_values(doc.notes)) do
      if n.rev.kind == "worktree" then
        out.notes[#out.notes + 1] = branch_review.place(n, contents[n.path], t.first_ranges[n.id])
      else
        -- A file note stands on its file.
        local placed = n.kind == "file" and AT_HEAD or at("RIGHT", n.rev.sha, n.path)
        if placed then
          out.notes[#out.notes + 1] = notes.place(n, placed)
        end
      end
    end
    return out
  end

  ---Applies BranchReview's relocations, the ranges they move from remembered first. False when stale.
  ---@param t lookout.review.Tab
  ---@param changes lookout.DocChange[]
  ---@return boolean
  local function relocate(t, changes)
    if #changes == 0 then
      return true
    end
    remember_ranges(t)
    return settle(t, function(cb)
      t.state:apply(changes, cb)
    end)
  end

  ---A branch review's notes whose code moved in the working tree since they were stored (a commit, an
  ---edit while no review was open) put at their new lines, so `y` copies them there (FR-107). A review
  ---with no working tree has no content to follow. False when stale.
  ---@param t lookout.review.Tab
  ---@return boolean
  local function follow_notes(t)
    local contents, doc, changes = t.full_files.contents, doc_of(t), {}
    local paths = vim.tbl_keys(contents)
    table.sort(paths)
    for _, path in ipairs(paths) do
      vim.list_extend(changes, branch_review.relocations(doc, path, contents[path]))
    end
    return relocate(t, changes)
  end

  ---Reads `read`'s drift into the tab's drifts, then calls `done`; while that key's read is out, a later
  ---placement needing it joins it instead of reading again, so one R (or a document change during it)
  ---reads each drift once. The read answers into the drifts and reads of the span it started in (a new
  ---span starts both afresh), and its failure is said once, when a note waits on it and the tab is live.
  ---@param t lookout.review.Tab
  ---@param read lookout.review.DriftRead
  ---@param done fun()
  local function read_drift(t, read, done)
    local drifts, reading = t.drifts, t.reading
    local out = reading[read.key]
    if out then
      out.of_note = out.of_note or read.of_note
      out.waiting[#out.waiting + 1] = done
      return
    end
    out = { of_note = read.of_note, waiting = { done } }
    reading[read.key] = out
    read.start(function(r)
      reading[read.key] = nil
      if r.ok then
        drifts[read.key] = { kind = "drift", drift = r.value }
      else
        drifts[read.key] = UNREADABLE
        if out.of_note and t.live() then
          say_unreadable(read, r.error)
        end
      end
      for _, waiter in ipairs(out.waiting) do
        waiter()
      end
    end)
  end

  ---Places the document's drafts and notes, reading first the drifts still missing. False when stale.
  ---@param t lookout.review.Tab
  ---@return boolean
  local function place(t)
    local pending = missing_drifts(t)
    if #pending > 0 then
      async.all(vim.tbl_map(function(p)
        return function(cb)
          read_drift(t, p, function()
            cb(true)
          end)
        end
      end, pending))
      if not t.live() then
        return false
      end
    end
    t.placed = placements(t)
    return true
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
  ---@param shown { file: lookout.PaneFile, head_lines: string[], span: lookout.review.Span }
  ---@param line integer?
  local function present(t, shown, line)
    local drawn, bufs = pcall(view.show_file, t.page, shown.file, t.review.layout, line)
    if not drawn then
      return report(local_failed("review.show_file", tostring(bufs)))
    end
    local kept = t.shown and t.shown.file.path == shown.file.path and t.shown.line
    t.shown = vim.tbl_extend("force", shown, { line = line or kept or 1 })
    if bufs then
      attach(t, bufs.head, shown.file.kind)
      attach(t, bufs.base, "object")
    end
  end

  ---The file's base and head lines in the current view, read in parallel, with the span they were read
  ---over. Nil when stale.
  ---@param t lookout.review.Tab
  ---@param entry lookout.FileEntry
  ---@param live lookout.Token
  ---@return lookout.Result?  Result<{ base: string[], head: string[], span: lookout.review.Span }>
  local function read_lines(t, entry, live)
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
    if not live() then
      return nil
    end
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

  ---Shows `path` of the current view in the pane, at `line`. `claim` is the show a dispatch claimed when
  ---its key was pressed; without one the pane is claimed now. A later claim wins: an earlier one stands
  ---down. False when stale.
  ---@param t lookout.review.Tab
  ---@param path lookout.RepoPath
  ---@param line integer?
  ---@param claim integer?
  ---@return boolean
  local function show_path(t, path, line, claim)
    local entry = find(t.review.files, path)
    if not entry then
      return true
    end
    if not claim then
      t.seq.show = t.seq.show + 1
      claim = t.seq.show
    end
    if claim ~= t.seq.show then
      return true -- a later file was asked for
    end
    local got = read_lines(t, entry, t.live)
    if got == nil then
      return false
    elseif claim ~= t.seq.show then
      return true -- a later file was asked for
    elseif not got.ok then
      report(got.error)
      return true
    end
    local root, read = entry.status ~= "D" and worktree_root(t) or nil, got.value
    local file = pane_file(path, root, read.span.head or read.span.base, read.base, read.head)
    present(t, { file = file, head_lines = read.head, span = read.span }, line)
    return true
  end

  ---The current view's files, re-read when narrowed (the whole target's are kept).
  ---@param t lookout.review.Tab
  ---@return boolean   false when stale
  local function load_view(t)
    t.seq.view = t.seq.view + 1
    local v = t.review.view
    if not t.full_files then
      return true -- the target's files never loaded: nothing to narrow or widen
    elseif v.kind ~= "narrowed" then
      t.span, t.diffs = t.full, t.full_files.diffs
      take_files(t, t.full_files.files)
      return true
    end
    local span = narrowed_span(t, v.sha)
    if not span.ok then
      report(span.error)
      return true
    end
    local seq = t.seq.view
    local got = read_files(span.value, nil, t.live)
    if got == nil then
      return false
    elseif seq ~= t.seq.view then
      return true
    elseif not got.ok then
      report(got.error)
      return true
    end
    t.span, t.diffs = span.value, got.value.diffs
    take_files(t, got.value.files)
    return true
  end

  ---Reads what the tab's target shows and draws it: the reviewed head (open PRs), the span, the files and
  ---commits, the placements, the first file in panel order (or `at`), then the panel: an empty pane gets
  ---its file before the panel appears, so the panel never shows beside an empty pane. A pane already
  ---showing a file (a rebuilt review) keeps it while the panel draws, then gets the file. False when stale.
  ---@param t lookout.review.Tab
  ---@param at { path: lookout.RepoPath, line: integer }?
  ---@return boolean
  local function load_target(t, at)
    local target = t.review.target
    if target.kind == "open_pr" then
      local ref = async.await(function(cb)
        reviewed:read(target.pr.number, target.pr.head_oid, cb)
      end)
      if not t.live() then
        return false
      end
      if ref.ok then
        t.review = review_core.with_ref(t.review, ref.value)
      else
        report(ref.error)
      end
    end
    ---The files cannot be read: said once, and the panel is its header alone.
    local function unreadable(e)
      report(e)
      t.listing = "unreadable"
      render_panel(t)
      return true
    end
    local span = full_span(target, t.live)
    if span == nil then
      return false
    elseif not span.ok then
      return unreadable(span.error)
    end
    local got = read_files(span.value, target.kind ~= "commit" and (head_of(target) or target.head.oid) or nil, t.live)
    if got == nil then
      return false
    elseif not got.ok then
      return unreadable(got.error)
    end
    t.seq.view = t.seq.view + 1
    t.full, t.span, t.full_files, t.diffs, t.commits = span.value, span.value, got.value, got.value.diffs, got.value.commits
    take_files(t, got.value.files)
    t.drifts, t.reading = {}, {} -- a read still out for the earlier span answers into its own tables
    if not (follow_notes(t) and place(t)) then
      return false
    end
    t.listing = "read"
    local first, line = review_core.adjacent_file(t.review, nil, 1), nil
    if at and find(t.review.files, at.path) then
      first, line = at.path, at.line
    end
    local function show_first()
      return first == nil or show_path(t, first, line)
    end
    if t.shown then -- a rebuilt review (R on a pushed head): the pane holds a file, the panel waits for none
      render_panel(t)
      return show_first()
    end
    if not show_first() then
      return false
    end
    render_panel(t)
    return true
  end

  ---Takes a freshly resolved target (R, :Review worktree): the same PR at the same head and state keeps
  ---the review and redraws it, the shown file first (it is then read from the checkout the panel is about
  ---to name); a new head or a new state (open to merged or closed, or back) is a new Review (its reviewed
  ---head read again, AD-20; the panel it had stays until the new one's files are read), the user's layout
  ---and folds kept. False when stale.
  ---@param t lookout.review.Tab
  ---@param fresh lookout.ReviewTarget
  ---@return boolean
  local function adopt(t, fresh)
    local old = t.review
    t.handle.target = fresh
    if fresh.kind == old.target.kind and head_of(fresh) == head_of(old.target) then
      t.review = vim.tbl_extend("force", old, { target = fresh })
      if t.shown and not show_path(t, t.shown.file.path) then
        return false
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
    return load_target(t, t.shown and { path = t.shown.file.path } or nil)
  end

  -- Effects (AD-25) -------------------------------------------------------------------------------------------

  ---Writes the reviewed ref at the loaded head (AD-20). reviewed:record passes its failures to
  ---`background` itself.
  ---@param t lookout.review.Tab
  ---@return boolean
  local function record(t)
    local pr, old = t.review.target.pr, review_core.cas_old(t.review)
    async.await(function(cb)
      reviewed:record(pr.number, pr.head_oid, old, cb)
    end)
    return t.live()
  end

  ---gF: the cursor's line in the user's working tree, translated through drift from the head the file's
  ---lines were read at: the shown file's own span (a narrowed view keeps the file it had), else the view's.
  ---@param t lookout.review.Tab
  ---@param path lookout.RepoPath
  ---@param line integer
  ---@return boolean
  local function goto_worktree(t, path, line)
    local target = t.review.target
    local root = target.kind == "branch" and target.root or session:facts().toplevel
    local abs = root .. "/" .. path
    local shown = t.shown and t.shown.file.path == path and t.shown or nil
    local span = shown and shown.span or t.span
    if not span.head then
      view.goto_worktree(abs, line)
      return true
    end
    local lines = shown and shown.head_lines
    if not lines then
      local read = read_lines(t, find(t.review.files, path), t.live)
      if read == nil then
        return false
      elseif not read.ok then
        report(read.error)
        return true
      end
      lines = read.value.head
    end
    local diff = async.await(function(cb)
      objects:reads(span.need).diff(span.head, nil, { path }, 0, cb)
    end)
    if not t.live() then
      return false
    elseif not diff.ok then
      report(diff.error)
      return true
    end
    local changed = diff.value[1]
    if changed and changed.status == "D" then
      notify(("lookout: %s is not in the working tree"):format(text.single_line(text.sanitize(path))), WARN)
      return true
    end
    local now = changed and apply_diff(lines, changed) or lines
    local to = #lines == 0 and 1 or drift.translate_line(drift.compute(lines, now), math.min(math.max(line, 1), #lines)).line
    view.goto_worktree(abs, math.max(1, to))
    return true
  end

  ---i: the interdiff's files and diffs from Interdiff, over the whole target's entries.
  ---@param t lookout.review.Tab
  ---@param paths lookout.RepoPath[]
  ---@return boolean
  local function interdiff(t, paths)
    local v, pr = t.review.view, t.review.target.pr
    if v.kind ~= "interdiff" or not deps.interdiff then
      return true
    end
    local wanted = need.pr_oids(pr.number, { v.baseline.reviewed })
    if not wanted.ok then
      report(wanted.error)
      return true
    end
    t.seq.view = t.seq.view + 1
    local seq = t.seq.view
    local got = async.await(function(cb)
      deps.interdiff:compute(pr.number, v.baseline, pr.head_oid, paths, cb)
    end)
    if not t.live() then
      return false
    elseif seq ~= t.seq.view then
      return true
    elseif not got.ok then
      report(got.error)
      return true
    end
    local diffs = by_path(got.value.diffs)
    local files = {}
    for _, f in ipairs(t.full_files.files) do
      if diffs[f.path] then
        local additions, deletions = counted(diffs[f.path])
        files[#files + 1] = vim.tbl_extend("force", f, { additions = additions, deletions = deletions })
      end
    end
    t.span = { need = wanted.value, base = v.baseline.reviewed, head = pr.head_oid }
    t.diffs = diffs
    take_files(t, files)
    return true
  end

  ---R: the session refreshed, the PR re-read (unless GitHub is rate limited), the state reloaded.
  ---@param t lookout.review.Tab
  ---@return boolean
  local function refresh(t)
    forget_unreadable(t)
    local refreshed = async.await(function(cb)
      session:refresh("manual", cb)
    end)
    if not t.live() then
      return false
    end
    local pr = t.review.target.pr
    if pr and (refreshed.ok or refreshed.error.kind ~= "rate_limited") then
      local again = async.await(function(cb)
        targets:resolve({ kind = "pr", number = pr.number }, cb)
      end)
      local current = t.live()
      if again.ok then
        release(again.value) -- the tab keeps the one pin it holds
      end
      if not current then
        return false
      end
      if not again.ok then
        report(again.error)
      else
        local moded = with_checkout(again.value, private_root(t.review.target), t.live)
        if moded == nil then
          return false
        elseif not moded.ok then
          report(moded.error)
        elseif not adopt(t, moded.value) then
          return false
        end
      end
    end
    return reload(t)
  end

  ---Each ReviewEffect, run in order by dispatch with the pane show its key claimed (if it opens a file);
  ---false stops the rest (the tab went stale or closed).
  ---@type table<string, fun(t: lookout.review.Tab, e: lookout.ReviewEffect, claim: integer?): boolean>
  local EFFECTS = {
    apply = function(t, e)
      return settle(t, function(cb)
        t.state:apply(e.changes, cb)
      end)
    end,
    record_reviewed = record,
    render = function(t, e)
      if e.what == "panel" then
        render_panel(t)
      elseif t.shown then
        present(t, t.shown)
      end
      return true
    end,
    open_file = function(t, e, claim)
      return show_path(t, e.path, e.line, claim)
    end,
    load_files = load_view,
    interdiff = function(t, e)
      return interdiff(t, e.paths)
    end,
    goto_worktree = function(t, e)
      return goto_worktree(t, e.path, e.line)
    end,
    open_url = function(_, e)
      ports.open_url(e.url)
      return true
    end,
    panel_item = function(t, e)
      for _, s in ipairs(vim.list_slice(t.items)) do
        s.fn(e.action)
      end
      return true
    end,
    refresh = refresh,
    close = function(t)
      self:close(t.page)
      return false
    end,
  }

  ---gx: the URL of the panel line, or of the file line under the cursor.
  ---@param t lookout.review.Tab
  ---@param ctx lookout.ReviewKeyCtx
  local function browse(t, ctx)
    local r, target = session:facts().github.repo, t.review.target
    local at = t.span and t.span.head or head_of(target) or target.head.oid
    local url
    if ctx.buf_kind ~= "panel" then
      url = t.shown and urls.blob(r, at, t.shown.file.path, ctx.line)
    else
      local a = ctx.action
      if a == nil then
        url = nil
      elseif a.kind == "commit" then
        url = urls.commit(r, a.sha)
      elseif a.kind == "file" then
        url = urls.blob(r, at, a.path)
      elseif a.kind == "hunk" then
        url = urls.blob(r, at, a.path, a.line)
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
      ports.open_url(url)
    end
  end

  -- Opening ---------------------------------------------------------------------------------------------------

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
      first_ranges = {},
      drifts = {},
      reading = {},
      placed = { drafts = {}, notes = {} },
      listing = "reading",
      items = {},
      seq = { view = 0, show = 0 },
    }
    t.handle = {
      tab = page,
      target = target,
      state = state,
      current = live,
      note_review_work = function()
        self:note_review_work(page)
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
      run(function()
        if place(t) then
          render_panel(t)
        end
      end)
    end)
    return t
  end

  ---@param request lookout.TargetRequest
  ---@param at { path: lookout.RepoPath, line: integer }?
  local function open(request, at)
    local key = {}
    local live = gens:bump(key)
    local resolved = async.await(function(cb)
      targets:resolve(request, cb)
    end)
    local current = live()
    if not resolved.ok then
      return report(resolved.error)
    elseif not current then
      return release(resolved.value)
    end
    local moded = with_checkout(resolved.value, nil, live)
    if moded == nil or not moded.ok then
      release(resolved.value)
      if moded then
        report(moded.error)
      end
      return
    end
    local target = moded.value
    local state = deps.states(repo.review_key(target), live)
    local loaded = async.await(function(cb)
      state:load(cb)
    end)
    current = live()
    if not (current and loaded.ok) then
      state:close()
      release(target)
      if not loaded.ok then
        report(loaded.error)
      end
      return
    end
    local opened, page = pcall(view.open_tab)
    if not opened then
      state:close()
      release(target)
      return report(local_failed("review.open_tab", tostring(page)))
    end
    local t = new_tab(page, key, live, state, target)
    tabs[page] = t
    for _, s in ipairs(vim.list_slice(subscribers)) do
      s.fn(t.handle)
    end
    if tabs[page] == t then
      load_target(t, at)
    end
  end

  -- Public ----------------------------------------------------------------------------------------------------

  function self:open(request, at)
    run(function()
      open(request, at)
    end)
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
    run(function()
      local pr = target.pr
      local made = async.await(function(cb)
        objects:read_objects(need.pr(pr.number), function(done)
          checkouts:create(pr.number, pr.head_oid, done)
        end, cb)
      end)
      if not t.live() then
        return
      elseif not made.ok then
        return report(made.error)
      end
      local moded = with_checkout(t.review.target, made.value.root, t.live)
      if moded == nil then
        return
      elseif not moded.ok then
        return report(moded.error)
      end
      adopt(t, moded.value)
    end)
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
    if in_pane and t.shown then
      t.shown = vim.tbl_extend("force", t.shown, { line = ctx.line })
    end
    local panel = ctx.buf_kind == "panel" and ctx.action or nil
    if action == "browse" or (action == "open" and panel and panel.kind == "target") then
      return browse(t, ctx)
    end
    local d = review_core.decide(t.review, doc_of(t), action, {
      line = ctx.line,
      panel = ctx.action,
      path = ctx.buf_kind ~= "panel" and t.shown and t.shown.file.path or nil,
      now = ports.now(),
    })
    t.review = d.review
    if #d.effects == 0 then
      return
    end
    local shown_again = action == "open" and panel and panel.kind == "file" and t.shown and t.shown.file.path == panel.path
    local effects = shown_again and to_next_change(d.effects, t.shown) or d.effects
    local opens, redraws = opening(effects)
    local claim ---@type integer?
    if opens then
      -- the pane and the panel cursor go where this key says, over an earlier key's file still on its way
      t.seq.show = t.seq.show + 1
      claim = t.seq.show
      t.follow = redraws and opens or nil
    end
    run(function()
      for _, e in ipairs(effects) do
        if not EFFECTS[e.kind](t, e, claim) then
          return
        end
      end
    end)
  end

  function self:note_review_work(tab)
    local t = tabs[tab]
    if not (t and review_core.should_record(t.review)) then
      return
    end
    t.review = review_core.recorded(t.review)
    run(function()
      record(t)
    end)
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
  ---relocations applied, the notes placed on the new content, the panel and the pane redrawn (FR-064).
  ---Either read failing is one message and changes nothing: an
  ---entry never keeps the blob of content it no longer shows, and the next edit reads both again. The
  ---edit belongs to the whole branch's files: a narrowed view keeps its commit's own diff and counts
  ---until widened, and the shown file stays the real one it is, whatever view is current.
  ---@param t lookout.review.Tab
  ---@param snap lookout.BufferSnapshot
  local function branch_changed(t, snap)
    local got = async.all({
      function(cb)
        deps.branch:on_change(t.review.target, snap, doc_of(t), cb)
      end,
      function(cb)
        ports.git.hash_object(content(snap.lines), cb)
      end,
    })
    if not t.live() then
      return
    end
    local failed = first_failure(got)
    if failed then
      return report(failed.error)
    end
    local changed, blob, full = got[1].value, got[2].value, t.full_files
    if not full then
      return -- the branch's files never loaded: no file of it is shown
    end
    local additions, deletions = counted(changed.diff)
    t.full_files = {
      files = vim.tbl_map(function(f)
        if f.path ~= snap.path then
          return f
        end
        return vim.tbl_extend("force", f, { additions = additions, deletions = deletions, blob = blob })
      end, full.files),
      diffs = vim.tbl_extend("force", full.diffs, { [snap.path] = changed.diff }),
      contents = vim.tbl_extend("force", full.contents, { [snap.path] = snap.lines }),
      commits = full.commits,
    }
    if t.review.view.kind == "full" then
      t.diffs = t.full_files.diffs
      t.review = review_core.with_files(t.review, t.full_files.files)
    end
    if not (relocate(t, changed.changes) and place(t)) then
      return
    end
    render_panel(t)
    local shown = t.shown
    if shown and shown.file.kind == "worktree" and shown.file.path == snap.path then
      present(t, { file = rerendered(shown.file, snap.lines), head_lines = snap.lines, span = shown.span })
    end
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
          run(function()
            branch_changed(t, snap)
          end)
        end
      end
    end
  end

  function self:reload_state(tab)
    local t = tabs[tab]
    if not t then
      return
    end
    forget_unreadable(t)
    run(function()
      reload(t)
    end)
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
