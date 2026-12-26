-- orchestrator/review: the review tab (AD-1, AD-20, AD-24, AD-25; FR-030 to FR-040, FR-063, FR-064).
-- Types: lookout.ReviewOrchestrator, lookout.ReviewDeps, lookout.ReviewPorts, lookout.ReviewHandle
-- (types/review.lua, CT-5). One per Session. Every public method returns at once; the work runs in view
-- flows (async.view) on the tab's lookout.Token, so work for a closed tab ends at the await it is at, before
-- it draws or says anything (NFR-006, FR-031, tests/matrix/stale_work_spec.lua). No code here checks it.
--
--   open(request, at?)   targets:resolve; for an open PR, whether the user's checkout holds its branch
--                        (checked out, with the divergence) or not (snapshot); the tab's ReviewState
--                        (deps.states) loaded; only then a new tab (an unresolvable request or an
--                        unloadable state opens none and says why once), with the tab's one Placements
--                        (deps.placements, FR-020); on_open subscribers get the ReviewHandle, whose
--                        `placements` offers that one's `placed` alone; the reviewed head (open PRs,
--                        AD-20); the span the files run between and the files, with generated flags;
--                        then the first file (or `at`),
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
--   dispatch(tab, ...)   review_core.decide, then its effects in order, in one view flow. A key whose effects open a file claims the pane when it is pressed,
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
--                        have the Placements forget the unreadable item drifts once, as they start, so the
--                        next placement reads each again: in an R that finds another head or state, the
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
-- Placements: the stored drafts and notes stand on the whole target's span, whatever view is current.
-- Review tells the tab's Placements that span each time it loads the target, before it reads the span's
-- files, and draws the panel from what it answers. So when those files cannot be read, Placements is on the
-- new span while t.full is still the one before it (nil on a first open). A span that cannot itself be read
-- is not told: placements stay on the one before it. The ReviewHandle offers `placed` alone, so nothing else
-- sets the span; item drifts, their reads and their one warning are Placements' (orchestrator/placements).

local async = require("lookout.async")
local branch_review = require("lookout.orchestrator.branch_review")
local drift = require("lookout.core.drift")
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
---@field placements lookout.Placements                     the whole of it; the handle offers `placed` alone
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
---@field placed lookout.PlacedItems                      as the Placements last answered: what the panel lists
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
  local function settle(start)
    local got = async.await(start)
    if not got.ok then
      report(got.error)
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

  ---An open PR's target in the checkout that holds its head: lookout's private one at `private_root`,
  ---else the user's when HEAD is on the PR's branch, else the snapshot `target` is.
  ---@param target lookout.ReviewTarget
  ---@param private_root string?
  ---@return lookout.Result  Result<lookout.ReviewTarget>
  local function with_checkout(target, private_root)
    if target.kind ~= "open_pr" then
      return result.ok(target)
    end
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
      root, owner, at = private_root, "private", at or target.pr.head_oid
    else
      local facts = async.await(ports.git.facts)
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
    local head = sides.head
    local base = sides.base or EMPTY_TREE[#head] -- only a root commit has no base
    local root = not head and target.root or nil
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
  ---diff. The rule is core/review's (worktree_candidates, worktree_file, worktree_merge); here are only
  ---its reads: the loaded buffers, each candidate's merge-base lines (a read of an unreported path that
  ---fails local_failed means the merge base lacks it), a loaded buffer's diff from them
  ---(branch_review.diff, computed only when the rule asks for it), and each kept content's blob.
  ---@param span lookout.review.Span   a working tree's
  ---@param changes lookout.FileChange[]   git's, from the files on disk
  ---@param diffs table<lookout.RepoPath, lookout.FileDiff>   git's, from the files on disk
  ---@return lookout.Result  Result<{ changes: lookout.FileChange[], blobs: table<lookout.RepoPath, lookout.Sha>, contents: table<lookout.RepoPath, string[]>, diffs: table<lookout.RepoPath, lookout.FileDiff> }>
  local function worktree_files(span, changes, diffs)
    local reads, loaded = objects:reads(span.need), loaded_lines(assert(span.root, "a working tree's span has a root"))
    local got = async.all(vim.tbl_map(function(candidate)
      local c = candidate.change
      return function(cb)
        local function take(base) -- nil: the merge base lacks the file
          local lines = loaded[c.path]
          local file = review_core.worktree_file({
            candidate = candidate,
            base = base,
            disk_diff = diffs[c.path],
            buffer = lines and {
              lines = lines,
              diff = function()
                return branch_review.diff(c.path, base, lines)
              end,
            },
          })
          if file.kind == "skip" then
            return cb(result.ok(file))
          end
          ports.git.hash_object(content(file.content), function(blob)
            if not blob.ok then
              return cb(blob)
            end
            cb(result.ok(vim.tbl_extend("force", file, { blob = blob.value })))
          end)
        end
        if c.status == "A" then
          return take(nil)
        end
        reads.show(span.base, c.previous_path or c.path, function(base)
          if base.ok then
            return take(base.value)
          elseif candidate.kind == "unreported" and base.error.kind == "local_failed" then
            return take(nil)
          end
          cb(base)
        end)
      end
    end, review_core.worktree_candidates(changes, vim.tbl_keys(loaded))))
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
    t.seq.show = t.seq.show + 1
    return t.seq.show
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
    local got = read_lines(t, entry)
    if claim ~= t.seq.show then
      return -- a later file was asked for
    elseif not got.ok then
      return report(got.error)
    end
    local root, read = entry.status ~= "D" and worktree_root(t) or nil, got.value
    local file = pane_file(path, root, read.span.head or read.span.base, read.base, read.head)
    present(t, { file = file, head_lines = read.head, span = read.span }, line)
  end

  ---The current view's files, re-read when narrowed (the whole target's are kept).
  ---@param t lookout.review.Tab
  local function load_view(t)
    t.seq.view = t.seq.view + 1
    local v = t.review.view
    if not t.full_files then
      return -- the target's files never loaded: nothing to narrow or widen
    elseif v.kind ~= "narrowed" then
      t.span, t.diffs = t.full, t.full_files.diffs
      return take_files(t, t.full_files.files)
    end
    local span = narrowed_span(t, v.sha)
    if not span.ok then
      return report(span.error)
    end
    local seq = t.seq.view
    local got = read_files(span.value, nil)
    if seq ~= t.seq.view then
      return -- a later view was asked for
    elseif not got.ok then
      return report(got.error)
    end
    t.span, t.diffs = span.value, got.value.diffs
    take_files(t, got.value.files)
  end

  ---Reads what the tab's target shows and draws it: the reviewed head (open PRs), the span, the files and
  ---commits, the placements, the first file in panel order (or `at`), then the panel: an empty pane gets
  ---its file before the panel appears, so the panel never shows beside an empty pane. A pane already
  ---showing a file (a rebuilt review) keeps it while the panel draws, then gets the file.
  ---@param t lookout.review.Tab
  ---@param at { path: lookout.RepoPath, line: integer }?
  local function load_target(t, at)
    local target = t.review.target
    if target.kind == "open_pr" then
      local ref = async.await(function(cb)
        reviewed:read(target.pr.number, target.pr.head_oid, cb)
      end)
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
    end
    local span = full_span(target)
    if not span.ok then
      return unreadable(span.error)
    end
    local placed_on = placement_span.of(span.value, target.pr)
    if not placed_on.ok then
      return unreadable(placed_on.error)
    end
    t.placements:loaded(placed_on.value)
    local got = read_files(span.value, target.kind ~= "commit" and tip_of(target) or nil)
    if not got.ok then
      return unreadable(got.error)
    end
    t.seq.view = t.seq.view + 1
    t.full, t.span, t.full_files, t.diffs, t.commits = span.value, span.value, got.value, got.value.diffs, got.value.commits
    take_files(t, got.value.files)
    follow_notes(t)
    place(t)
    t.listing = "read"
    local first, line = review_core.adjacent_file(t.review, nil, 1), nil
    if at and find(t.review.files, at.path) then
      first, line = at.path, at.line
    end
    local rebuilt = t.shown ~= nil -- R on a pushed head: the pane holds a file, the panel waits for none
    if rebuilt then
      render_panel(t)
    end
    if first then
      show_path(t, first, line)
    end
    if not rebuilt then
      render_panel(t)
    end
  end

  ---Takes a freshly resolved target (R, :Review worktree): the same PR at the same head and state keeps
  ---the review and redraws it, the shown file first (it is then read from the checkout the panel is about
  ---to name); a new head or a new state (open to merged or closed, or back) is a new Review (its reviewed
  ---head read again, AD-20; the panel it had stays until the new one's files are read), the user's layout
  ---and folds kept.
  ---@param t lookout.review.Tab
  ---@param fresh lookout.ReviewTarget
  local function adopt(t, fresh)
    local old = t.review
    t.handle.target = fresh
    if fresh.kind == old.target.kind and target_core.side_commits(fresh).head == target_core.side_commits(old.target).head then
      t.review = vim.tbl_extend("force", old, { target = fresh })
      if t.shown then
        show_path(t, t.shown.file.path)
      end
      return render_panel(t)
    end
    t.listing = "reading"
    t.review = vim.tbl_extend("force", review_core.new(fresh, {}), {
      layout = old.layout,
      folds = old.folds,
      expanded = old.expanded,
      generated_expanded = old.generated_expanded,
    })
    load_target(t, t.shown and { path = t.shown.file.path } or nil)
  end

  -- Effects (AD-25) -------------------------------------------------------------------------------------------

  ---Writes the reviewed ref at the loaded head (AD-20). reviewed:record passes its failures to
  ---`background` itself.
  ---@param t lookout.review.Tab
  local function record(t)
    local pr, old = t.review.target.pr, review_core.cas_old(t.review)
    async.await(function(cb)
      reviewed:record(pr.number, pr.head_oid, old, cb)
    end)
  end

  ---gF: the cursor's line in the user's working tree, translated through drift from the head the file's
  ---lines were read at: the shown file's own span (a narrowed view keeps the file it had), else the view's.
  ---@param t lookout.review.Tab
  ---@param path lookout.RepoPath
  ---@param line integer
  local function goto_worktree(t, path, line)
    local target = t.review.target
    local root = target.kind == "branch" and target.root or session:facts().toplevel
    local abs = root .. "/" .. path
    local shown = t.shown and t.shown.file.path == path and t.shown or nil
    local span = shown and shown.span or t.span
    if not span.head then
      return view.goto_worktree(abs, line)
    end
    local lines = shown and shown.head_lines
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
      return notify(("lookout: %s is not in the working tree"):format(text.single_line(text.sanitize(path))), WARN)
    end
    local now = review_core.apply_diff(lines, changed)
    local to = #lines == 0 and 1 or drift.translate_line(drift.compute(lines, now), math.min(math.max(line, 1), #lines)).line
    view.goto_worktree(abs, math.max(1, to))
  end

  ---i: the interdiff's files and diffs from Interdiff, over the whole target's entries.
  ---@param t lookout.review.Tab
  ---@param paths lookout.RepoPath[]
  local function interdiff(t, paths)
    local v, pr = t.review.view, t.review.target.pr
    if v.kind ~= "interdiff" or not deps.interdiff then
      return
    end
    local wanted = need.pr_oids(pr.number, { v.baseline.reviewed })
    if not wanted.ok then
      return report(wanted.error)
    end
    t.seq.view = t.seq.view + 1
    local seq = t.seq.view
    local got = async.await(function(cb)
      deps.interdiff:compute(pr.number, v.baseline, pr.head_oid, paths, cb)
    end)
    if seq ~= t.seq.view then
      return -- a later view was asked for
    elseif not got.ok then
      return report(got.error)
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
  end

  ---R: the session refreshed, the PR re-read (unless GitHub is rate limited), the state reloaded.
  ---@param t lookout.review.Tab
  local function refresh(t)
    t.placements:forget_unreadable()
    local refreshed = async.await(function(cb)
      session:refresh("manual", cb)
    end)
    local pr = t.review.target.pr
    if pr and (refreshed.ok or refreshed.error.kind ~= "rate_limited") then
      local again = resolve({ kind = "pr", number = pr.number })
      if again.ok then
        release(again.value) -- the tab keeps the one pin it holds
        again = with_checkout(again.value, private_root(t.review.target))
      end
      if again.ok then
        adopt(t, again.value)
      else
        report(again.error)
      end
    end
    reload(t)
  end

  ---Each ReviewEffect, run in order by dispatch with the pane show its key claimed (if it opens a file).
  ---`close` is always a decision's only effect (review_core.decide), so none runs on the tab it closed.
  ---@type table<string, fun(t: lookout.review.Tab, e: lookout.ReviewEffect, claim: integer?)>
  local EFFECTS = {
    apply = function(t, e)
      settle(function(cb)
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
    end,
    open_file = function(t, e, claim)
      show_path(t, e.path, e.line, claim)
    end,
    load_files = load_view,
    interdiff = function(t, e)
      interdiff(t, e.paths)
    end,
    goto_worktree = function(t, e)
      goto_worktree(t, e.path, e.line)
    end,
    open_url = function(_, e)
      ports.open_url(e.url)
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

  ---gx: the URL of the panel line, or of the file line under the cursor.
  ---@param t lookout.review.Tab
  ---@param ctx lookout.ReviewKeyCtx
  local function browse(t, ctx)
    local r, target = session:facts().github.repo, t.review.target
    local at = t.span and t.span.head or tip_of(target)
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
      placed = { drafts = {}, notes = {} },
      listing = "reading",
      items = {},
      seq = { view = 0, show = 0 },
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
      local moded = with_checkout(t.review.target, made.value.root)
      if not moded.ok then
        return report(moded.error)
      end
      adopt(t, moded.value)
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
      claim = claim_pane(t)
      t.follow = redraws and opens or nil
    end
    async.view(t.live, function()
      for _, e in ipairs(effects) do
        EFFECTS[e.kind](t, e, claim)
      end
    end, async.surface)
  end

  function self:note_review_work(tab)
    local t = tabs[tab]
    if not (t and review_core.should_record(t.review)) then
      return
    end
    t.review = review_core.recorded(t.review)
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
    apply_relocations(t, changed.changes)
    place(t)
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
          async.view(t.live, function()
            branch_changed(t, snap)
          end, async.surface)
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
