-- core/review: one tab's review and what each review key does to it (AD-19, AD-20, AD-24, AD-25, AD-27).
-- Pure, and no function mutates its arguments: the transitions (`new`, `with_target`, `rebuilt`, `with_ref`,
-- `recorded`, `with_files`, `with_view`) return a new Review, `decide` returns a Decision, and every other function
-- only reads.
--
-- Invariants every Review holds, kept by `new` (the only constructor) and the transitions below:
--   * `reviewed` is `tracked` iff the target is an open PR (lookout.OpenPrReview); `with_ref`, `recorded` and
--     `cas_old` refuse an untracked review, and `with_target` a target of another kind (a caller defect, raised);
--   * an `interdiff` view exists only while the ref is `behind`, carrying that ref's Baseline: `decide`
--     asks for it only on a behind ref, `with_view` refuses it to an untracked review, and `with_ref` moves it
--     to the new ref's baseline or back to full;
--   * `files` are in path order, and are the files of `view`: `decide` changes neither for a narrow, a
--     widen or an interdiff. Its effect carries the view asked for, and `with_view` takes that view
--     together with the files read for it, so a read that fails leaves the review as it was;
--   * a file's `blob` is the one at the reviewed head in every view (`at_head`), so a mark means the same
--     content in each.
-- Viewed marks are not here: the ReviewDoc is their only copy (AD-24), read through `status_of`.
--
-- A working tree's span (AS-069, FR-008) is decided here too: `worktree_candidates` (which paths are
-- read), `worktree_file` (each one's content and diff, or skipped) and `worktree_merge` (the span's files
-- with them). The orchestrator supplies what they decide from: the loaded buffers' lines and, when asked,
-- their diffs from the merge base (`buffer.diff`, computed by hunks.buffer_diff); the merge base's lines,
-- none for a path it lacks; each kept file's blob, a binary one's from its bytes on disk.
--
-- `decide` is total over every ReviewActionId: an action another module handles (hunk motions in the
-- file pane; thread, comment and submit keys in Comments; `D` in History; `g?` in the help view) or one
-- that does not apply to the review's target, view or cursor answers the review unchanged and no
-- effects. `browse` (gx) is among them: its URLs need the session's GitHubRepo and the threads' URLs,
-- neither of which reaches decide (DecideCtx), so the orchestrator builds them through core/urls.lua.

local content = require("lookout.core.content")
local target_kind = require("lookout.core.target_kind")
local text = require("lookout.core.text")

local M = {}

---Sections collapsed when the review opens (FR-031); every other section starts expanded.
---@type table<lookout.PanelSectionId, boolean>
local COLLAPSED_BY_DEFAULT = { description = true, commits = true }

---@param t table
---@param fields table
---@return table
local function with(t, fields)
  return vim.tbl_extend("force", {}, t, fields)
end

-- Target kinds ---------------------------------------------------------------------------------------------

---@param t lookout.OpenPrTarget|lookout.MergedPrTarget|lookout.ClosedPrTarget
local function pr_head(t)
  return t.pr.head_oid
end

---@param t lookout.OpenPrTarget|lookout.MergedPrTarget|lookout.ClosedPrTarget
local function pr_label(t)
  return "#" .. t.pr.number
end

---@param t lookout.OpenPrTarget|lookout.MergedPrTarget|lookout.ClosedPrTarget
local function pr_identity(t)
  return ("#%d %s"):format(t.pr.number, t.pr.title)
end

---What every PR byline shows, plus the kind's own fields.
---@param t lookout.OpenPrTarget|lookout.MergedPrTarget|lookout.ClosedPrTarget
---@param own table
---@return lookout.Byline
local function pr_byline(t, own)
  return with({ kind = t.kind, author = t.pr.author, base = t.pr.base_ref, checks = t.pr.checks }, own)
end

---@param mode lookout.PrMode
---@return lookout.Checkout
local function checkout_of(mode)
  if mode.kind == "checked_out" then
    return { kind = "checked_out", private = mode.owner == "private", local_only = mode.local_only, pr_only = mode.pr_only }
  end
  return { kind = "snapshot" }
end

---A branch review's branch, or the commit a detached HEAD is at.
---@param t lookout.BranchTarget
---@return string
local function branch_name(t)
  return t.head.kind == "branch" and t.head.name or "detached at " .. text.short_sha(t.head.oid)
end

---Per ReviewTargetKind: whether it tracks a reviewed head (AD-20), its reviewed head commit, its label in
---the summary, its identity line and its Byline (AD-19). `byline` takes the review for the open PR's
---reviewed line.
---@class lookout.review.Kind
---@field tracks boolean
---@field head fun(t: lookout.ReviewTarget): lookout.Sha
---@field label fun(t: lookout.ReviewTarget): string
---@field identity fun(t: lookout.ReviewTarget): string
---@field byline fun(r: lookout.Review): lookout.Byline

---@type fun(kind: lookout.ReviewTargetKind): lookout.review.Kind
local of_kind = target_kind.total({
  open_pr = {
    tracks = true,
    head = pr_head,
    label = pr_label,
    identity = pr_identity,
    byline = function(r)
      return pr_byline(r.target, { checkout = checkout_of(r.target.mode), reviewed = r.reviewed.ref })
    end,
  },
  merged_pr = {
    tracks = false,
    head = pr_head,
    label = pr_label,
    identity = pr_identity,
    byline = function(r)
      return pr_byline(r.target, { merged_by = r.target.merged_by, merged_at = r.target.merged_at })
    end,
  },
  closed_pr = {
    tracks = false,
    head = pr_head,
    label = pr_label,
    identity = pr_identity,
    byline = function(r)
      return pr_byline(r.target, { closed_by = r.target.closed_by, closed_at = r.target.closed_at })
    end,
  },
  commit = {
    tracks = false,
    head = function(t)
      return t.sha
    end,
    label = function(t)
      return text.short_sha(t.sha)
    end,
    identity = function(t)
      return ("%s %s"):format(text.short_sha(t.sha), t.subject)
    end,
    byline = function(r)
      local t = r.target
      return { kind = "commit", short_sha = text.short_sha(t.sha), subject = t.subject, author = t.author }
    end,
  },
  branch = {
    tracks = false,
    head = function(t)
      return t.head.oid
    end,
    label = branch_name,
    identity = branch_name,
    byline = function(r)
      return { kind = "branch", branch = branch_name(r.target), merge_base_short = text.short_sha(r.target.merge_base) }
    end,
  },
  since_last_look = {
    tracks = false,
    head = function(t)
      return t.to
    end,
    label = function(t)
      return t.branch
    end,
    identity = function(t)
      return t.branch .. " since your last look"
    end,
    byline = function(r)
      local t = r.target
      return { kind = "since_last_look", branch = t.branch, from_short = text.short_sha(t.from), to_short = text.short_sha(t.to) }
    end,
  },
})

---@param target lookout.ReviewTarget
---@return lookout.review.Kind
local function kind_of(target)
  return of_kind(target.kind)
end

-- Construction and the reviewed head (AD-20) ---------------------------------------------------------------

---@param files lookout.FileEntry[]
---@return lookout.FileEntry[]
local function in_path_order(files)
  local out = vim.list_slice(files)
  table.sort(out, function(a, b)
    return a.path < b.path
  end)
  return out
end

---The only constructor: the full view, inline, every section at its default, and the reviewed head
---tracked iff the target is an open PR. A tracked head is `unread` until reviewed:read answers
---(with_ref).
---@param target lookout.ReviewTarget
---@param files lookout.FileEntry[]
---@return lookout.Review
function M.new(target, files)
  local reviewed = kind_of(target).tracks and { kind = "tracked", ref = { kind = "unread" }, recorded = false }
    or { kind = "untracked" }
  return {
    target = target,
    files = in_path_order(files),
    view = { kind = "full" },
    layout = "inline",
    folds = {},
    expanded = {},
    generated_expanded = false,
    reviewed = reviewed,
  }
end

---The review with its target read again at the head, base and state it is loaded at: everything read of it stands.
---@param r lookout.Review
---@param target lookout.ReviewTarget
---@return lookout.Review
function M.with_target(r, target)
  if target.kind ~= r.target.kind then
    error(("with_target: a %s review takes no %s target: rebuilt makes its review"):format(r.target.kind, target.kind), 2)
  end
  return with(r, { target = target })
end

---A new review of `target`, its files not read yet, in place of `r`: only how the user has the panel is kept.
---@param r lookout.Review
---@param target lookout.ReviewTarget
---@return lookout.Review
function M.rebuilt(r, target)
  return with(M.new(target, {}), {
    layout = r.layout,
    folds = r.folds,
    expanded = r.expanded,
    generated_expanded = r.generated_expanded,
  })
end

---`r`'s tracked head, or a caller defect naming what asked for it.
---@param r lookout.Review
---@param what string
---@return lookout.TrackedHead
local function tracked(r, what)
  if r.reviewed.kind ~= "tracked" then
    error(("%s: a %s review is untracked: only an open PR has a reviewed head"):format(what, r.target.kind), 3)
  end
  return r.reviewed
end

---A newly loaded head's reviewed ref (reviewed:read's answer): nothing recorded at it yet. An interdiff
---view moves to the new ref's baseline while it is behind, else back to the full view.
---@param r lookout.Review
---@param ref lookout.ReviewedRef
---@return lookout.Review
function M.with_ref(r, ref)
  tracked(r, "with_ref")
  local view = r.view
  if view.kind == "interdiff" then
    view = ref.kind == "behind" and { kind = "interdiff", baseline = ref.baseline } or { kind = "full" }
  end
  return with(r, { reviewed = { kind = "tracked", ref = ref, recorded = false }, view = view })
end

---The tab recorded at its loaded head: <Space>'s record_reviewed effect, once its mark is saved, and
---Review:note_review_work both take this step once the record they made while should_record held was answered, so
---the head is recorded once and a record that failed is made again by the next review work.
---@param r lookout.Review
---@return lookout.Review
function M.recorded(r)
  return with(r, { reviewed = with(tracked(r, "recorded"), { recorded = true }) })
end

---Whether review work now records the head: tracked, not yet recorded at this head, the ref not known to be at it.
---@param r lookout.Review
---@return boolean
function M.should_record(r)
  local reviewed = r.reviewed
  return reviewed.kind == "tracked" and not reviewed.recorded and reviewed.ref.kind ~= "at_head"
end

---The compare-and-swap's old value for reviewed:record: nil (the zero OID) when there is no ref, the
---reviewed head when it is behind, the loaded head when it is there already. Refuses a ref that is unread: what
---it holds is not known.
---@param r lookout.Review
---@return lookout.Sha?
function M.cas_old(r)
  local ref = tracked(r, "cas_old").ref
  if ref.kind == "unread" then
    error("cas_old: the reviewed ref was not read", 2)
  elseif ref.kind == "behind" then
    return ref.baseline.reviewed
  elseif ref.kind == "at_head" then
    return kind_of(r.target).head(r.target)
  end
  return nil
end

---The current view's files, replaced (a reload, an edit, new thread counts), in path order.
---@param r lookout.Review
---@param files lookout.FileEntry[]
---@return lookout.Review
function M.with_files(r, files)
  return with(r, { files = in_path_order(files) })
end

---The review in `view`, the one a load_files or interdiff effect carried, with the files read for it: the
---only way into another view, so no view is ever shown over another's files. Refuses an interdiff of an untracked review.
---@param r lookout.Review
---@param view lookout.ReviewView
---@param files lookout.FileEntry[]
---@return lookout.Review
function M.with_view(r, view, files)
  if view.kind == "interdiff" then
    tracked(r, "with_view")
  end
  return with(r, { view = view, files = in_path_order(files) })
end

---A narrowed view's `files` with each file's blob at the reviewed head: `whole`'s entry of the path says it
---(none for a file deleted since the commit). A path `whole` does not list keeps the commit's blob: the
---whole target has no line for it, and that blob never marks content nobody saw.
---@param files lookout.FileEntry[]
---@param whole lookout.FileEntry[]   the whole target's
---@return lookout.FileEntry[]
function M.at_head(files, whole)
  local listed = {}
  for _, f in ipairs(whole) do
    listed[f.path] = f
  end
  return vim.tbl_map(function(f)
    local out, at_head = with(f, {}), listed[f.path]
    if at_head then
      out.blob = at_head.blob
    end
    return out
  end, files)
end

-- A working tree's files as I have them now (AS-069, FR-008) -------------------------------------------------

---The new side of a zero-context diff laid over its old side (no diff: `base` unchanged). A new table.
---@param base string[]
---@param diff lookout.FileDiff?
---@return string[]
function M.apply_diff(base, diff)
  local out, at = {}, 1
  for _, h in ipairs(diff and diff.hunks or {}) do
    local before = h.old_count == 0 and h.old_start or h.old_start - 1
    vim.list_extend(out, base, at, before)
    vim.list_extend(out, h.new_lines)
    at = before + h.old_count + 1
  end
  return vim.list_extend(out, base, at, #base)
end

---A path a working tree's span reads, and whether git reported it: only an unreported one may be skipped.
---@alias lookout.review.WorktreeCandidate
---| { kind: "reported", change: lookout.FileChange }   a change git reports present
---| { kind: "unreported", change: lookout.FileChange }   a loaded buffer's file git does not report, as "M"

---Which working-tree files are read: every file git reports present (a deleted file has no content), and
---every loaded buffer's file git does not report, since its unsaved edits may change it (a tracked file
---changed only in a buffer). A path is unreported when no change names it (neither its path nor its
---previous path). New tables; nothing given is changed.
---@param changes lookout.FileChange[]   git's, from the files on disk
---@param loaded_paths lookout.RepoPath[]   the paths of the buffers loaded under the working tree
---@return lookout.review.WorktreeCandidate[]   the reported in git's order, then the unreported in path order
function M.worktree_candidates(changes, loaded_paths)
  local named, out = {}, {}
  for _, c in ipairs(changes) do
    named[c.path], named[c.previous_path or c.path] = true, true
    if c.status ~= "D" then
      out[#out + 1] = { kind = "reported", change = c }
    end
  end
  local paths = vim.list_slice(loaded_paths)
  table.sort(paths)
  for _, p in ipairs(paths) do
    if not named[p] then
      named[p] = true
      out[#out + 1] = { kind = "unreported", change = { path = p, status = "M" } }
    end
  end
  return out
end

---What one candidate's reads gave: the merge base's lines, git's diff of the file on disk, and the loaded
---buffer, if any.
---@class lookout.review.WorktreeRead
---@field candidate lookout.review.WorktreeCandidate
---@field base string[]?   the merge base's lines; nil: the merge base lacks the path
---@field disk_diff lookout.FileDiff?   git's diff of the file on disk; nil: git reports no change
---@field buffer lookout.review.WorktreeBuffer?   nil: none loaded

---A loaded buffer: its lines, and their diff from the merge base. The diff is asked for at most once, and
---only when the lines are not the file on disk: for lines that are, git's diff of that file (or its
---reporting no change) already answers, and diffing the whole buffer again would be wasted work. A binary
---file's buffer is never read.
---@class lookout.review.WorktreeBuffer
---@field lines string[]
---@field diff fun(): lookout.FileDiff   pure: the lines' diff from the merge base

---@alias lookout.review.WorktreeFile
---| { kind: "skip" }   an unreported path that is no change: no file git tracks, or the merge base's lines
---| { kind: "file", candidate: lookout.review.WorktreeCandidate, content: string[], diff: lookout.FileDiff? }
---| { kind: "binary", candidate: lookout.review.WorktreeCandidate, content: string[], diff: lookout.FileDiff }   no diff of lines: `content` is the merge base's, and only the bytes on disk say what the file is now

local SKIP = { kind = "skip" }

---A candidate as I have it now: a loaded buffer whose lines are not the file on disk is its lines and their
---diff (asked for then, and only then); anything else is the file on disk (the base with git's diff laid
---over it) and git's diff. A file git diffs as binary has no lines to read either way. An unreported path
---the merge base lacks is no file git tracks (git would have reported it), and one whose content has no
---change from the merge base adds nothing: both are skipped. A reported path never is: git listed it.
---@param input lookout.review.WorktreeRead
---@return lookout.review.WorktreeFile
function M.worktree_file(input)
  local unreported = input.candidate.kind == "unreported"
  if unreported and input.base == nil then
    return SKIP
  end
  local disk, buffer = M.apply_diff(input.base or {}, input.disk_diff), input.buffer
  if input.disk_diff and input.disk_diff.binary then
    return { kind = "binary", candidate = input.candidate, content = disk, diff = input.disk_diff }
  end
  local lines = buffer and content.of_buffer(buffer.lines, disk)
  if not buffer or vim.deep_equal(lines, disk) then
    return unreported and SKIP or { kind = "file", candidate = input.candidate, content = disk, diff = input.disk_diff }
  end
  local diff = buffer.diff()
  if unreported and #diff.hunks == 0 then
    return SKIP
  end
  return { kind = "file", candidate = input.candidate, content = lines, diff = diff }
end

---worktree_file's answer with a kept file's blob: its content hashed, a binary file's bytes on disk.
---@alias lookout.review.WorktreeBlob
---| { kind: "skip" }
---| { kind: "file" | "binary", candidate: lookout.review.WorktreeCandidate, content: string[], diff: lookout.FileDiff?, blob: lookout.Sha }

---The span's files with the working tree's laid over git's: each kept file's content, blob and diff under
---its own candidate's path (so the answers' order does not matter), and the kept unreported files appended
---as "M" after git's changes, which keep their order; only the appended ones are sorted by path. New
---tables; nothing given is changed.
---@param changes lookout.FileChange[]   git's
---@param diffs table<lookout.RepoPath, lookout.FileDiff>   git's, by path
---@param files lookout.review.WorktreeBlob[]   worktree_file's answers, each kept file with its blob
---@return { changes: lookout.FileChange[], blobs: table<lookout.RepoPath, lookout.Sha>, contents: table<lookout.RepoPath, string[]>, diffs: table<lookout.RepoPath, lookout.FileDiff> }
function M.worktree_merge(changes, diffs, files)
  local out = { changes = vim.list_slice(changes), blobs = {}, contents = {}, diffs = vim.tbl_extend("force", {}, diffs) }
  local added = {}
  for _, file in ipairs(files) do
    if file.kind ~= "skip" then
      local c = file.candidate.change
      if file.candidate.kind == "unreported" then
        added[#added + 1] = c
      end
      out.blobs[c.path], out.contents[c.path], out.diffs[c.path] = file.blob, file.content, file.diff
    end
  end
  table.sort(added, function(a, b)
    return a.path < b.path
  end)
  vim.list_extend(out.changes, added)
  return out
end

-- Viewed status and navigation (AD-24, FR-035) ----------------------------------------------------------------

---The blob a viewed mark of `entry` names: its blob at the reviewed head, or for a file the head does not
---have the zero object id of the head's length (it has no blob, and a Viewed mark needs a Sha).
---@param r lookout.Review
---@param entry lookout.FileEntry
---@return lookout.Sha
local function mark_blob(r, entry)
  return entry.blob or ("0"):rep(#kind_of(r.target).head(r.target))
end

---@param r lookout.Review
---@param doc lookout.ReviewDoc
---@param entry lookout.FileEntry
---@return lookout.ViewedStatus
function M.status_of(r, doc, entry)
  local item = doc.viewed[entry.path]
  if item == nil or item.deleted then
    return "unviewed"
  end
  return item.value.blob == mark_blob(r, entry) and "viewed" or "changed"
end

---Whether `section` is collapsed: its fold, else its default (description and commits collapsed).
---panel.render reads folds through this, so the defaults live here once.
---@param r lookout.Review
---@param section lookout.PanelSectionId
---@return boolean
function M.collapsed(r, section)
  local fold = r.folds[section]
  if fold == nil then
    return COLLAPSED_BY_DEFAULT[section] == true
  end
  return fold
end

---The files ]f, [f and ]u move through, in panel order: the files that are not generated, then the
---generated ones while their line is expanded (collapsed, they have no panel line to land on).
---@param r lookout.Review
---@return lookout.FileEntry[]
local function panel_order(r)
  local order, generated = {}, {}
  for _, f in ipairs(r.files) do
    if not f.generated then
      order[#order + 1] = f
    elseif r.generated_expanded then
      generated[#generated + 1] = f
    end
  end
  return vim.list_extend(order, generated)
end

---@param files lookout.FileEntry[]
---@param path lookout.RepoPath?
---@return integer?
local function index_of(files, path)
  for i, f in ipairs(files) do
    if f.path == path then
      return i
    end
  end
  return nil
end

---@param r lookout.Review
---@param path lookout.RepoPath?
---@return lookout.FileEntry?
local function entry_of(r, path)
  local i = index_of(r.files, path)
  return i and r.files[i]
end

---The first file after `from` in panel order that is not viewed (a file changed since viewed counts),
---wrapping around; never `from` itself. Without `from`, or from a file outside the order, the search
---starts at the first file.
---@param r lookout.Review
---@param doc lookout.ReviewDoc
---@param from lookout.RepoPath?
---@return lookout.RepoPath?
function M.next_unviewed(r, doc, from)
  local order = panel_order(r)
  local start = index_of(order, from) or 0
  for step = 1, #order do
    local f = order[(start + step - 1) % #order + 1]
    if f.path ~= from and M.status_of(r, doc, f) ~= "viewed" then
      return f.path
    end
  end
  return nil
end

---The file after (1) or before (-1) `from` in panel order, nil past either end. Without `from`, or from a
---file outside the order, the first (1) or last (-1) file.
---@param r lookout.Review
---@param from lookout.RepoPath?
---@param dir 1|-1
---@return lookout.RepoPath?
function M.adjacent_file(r, from, dir)
  local order = panel_order(r)
  local i = index_of(order, from)
  local f
  if i then
    f = order[i + dir]
  else
    f = order[dir == 1 and 1 or #order]
  end
  return f and f.path
end

---The file the pane shows in the current view when it had, or was asked for, `path`: that one while the view
---lists it, else the first in panel order; nil when there is none to open.
---@param r lookout.Review
---@param path lookout.RepoPath?
---@return lookout.RepoPath?
function M.file_in_view(r, path)
  return entry_of(r, path) and path or M.adjacent_file(r, nil, 1)
end

-- Summary and header (FR-038, AD-19) ---------------------------------------------------------------------

---`#142 · 3/7 · 1 draft`: viewed files of every file in the view, generated ones included, and the live
---drafts.
---@param r lookout.Review
---@param doc lookout.ReviewDoc
---@return string
function M.summary(r, doc)
  local viewed = #vim.tbl_filter(function(f)
    return M.status_of(r, doc, f) == "viewed"
  end, r.files)
  local drafts = 0
  for _, item in pairs(doc.drafts) do
    if not item.deleted then
      drafts = drafts + 1
    end
  end
  local label = kind_of(r.target).label(r.target)
  return ("%s · %d/%d · %d %s"):format(label, viewed, #r.files, drafts, drafts == 1 and "draft" or "drafts")
end

---The panel's header lines, one Byline variant per target kind; only an open PR carries its checkout and,
---while its ref is behind, the reviewed Baseline. Ages are the panel's (PanelModel.now), so the context's
---time is not read here.
---@param r lookout.Review
---@param _ctx { now: integer }
---@return lookout.PanelHeader
function M.header(r, _ctx)
  local kind = kind_of(r.target)
  return { identity = kind.identity(r.target), byline = kind.byline(r) }
end

-- decide (AD-25) --------------------------------------------------------------------------------------------

---@param review lookout.Review
---@param effects lookout.ReviewEffect[]?
---@return lookout.Decision
local function decision(review, effects)
  return { review = review, effects = effects or {} }
end

local RENDER_PANEL = { kind = "render", what = "panel" }

---@param r lookout.Review
---@param reading lookout.ReviewEffect   the one that reads another view's files
---@return lookout.Decision
local function enter(r, reading)
  return decision(r, { reading, RENDER_PANEL, { kind = "follow_view" } })
end

---@param path lookout.RepoPath
---@param line integer?
---@return lookout.ReviewEffect
local function open_file(path, line)
  return { kind = "open_file", path = path, line = line }
end

---The review unchanged, opening `path` when there is one.
---@param r lookout.Review
---@param path lookout.RepoPath?
---@return lookout.Decision
local function open_path(r, path)
  return decision(r, path and { open_file(path) } or nil)
end

---The file and line under the cursor: a hunk line's, a file line's (its top), else the pane's.
---@param ctx lookout.DecideCtx
---@return lookout.RepoPath? path
---@return integer line
local function cursor_at(ctx)
  local p = ctx.panel
  if p and p.kind == "hunk" then
    return p.path, p.line
  elseif p and p.kind == "file" then
    return p.path, 1
  end
  return ctx.path, ctx.line
end

---The review unchanged, asking for `view`'s files (with_view takes both once they are read).
---@param r lookout.Review
---@param view lookout.ReviewView
---@return lookout.Decision
local function load_view(r, view)
  return enter(r, { kind = "load_files", view = view })
end

---The view a key acts on: the one an earlier key asked for while its files are still read, else the
---review's. The same key again changes nothing then, and `<BS>` takes the first one back.
---@param r lookout.Review
---@param ctx lookout.DecideCtx
---@return lookout.ReviewView
local function asked_view(r, ctx)
  return ctx.loading or r.view
end

---`i` and the ↻ line: from the full view of an open PR whose ref is behind, only what changed since that
---Baseline, over the PR's files (FR-063).
---@param r lookout.Review
---@param ctx lookout.DecideCtx
---@return lookout.Decision
local function enter_interdiff(r, ctx)
  local reviewed = r.reviewed
  if asked_view(r, ctx).kind ~= "full" or reviewed.kind ~= "tracked" or reviewed.ref.kind ~= "behind" then
    return decision(r)
  end
  -- a renamed file's old path too: without it git shows a rename since the reviewed head as a new file
  local paths = {}
  for _, f in ipairs(r.files) do
    paths[#paths + 1] = f.path
    paths[#paths + 1] = f.old_path
  end
  local view = { kind = "interdiff", baseline = reviewed.ref.baseline }
  return enter(r, { kind = "interdiff", view = view, paths = paths })
end

---@param r lookout.Review
---@param section lookout.PanelSectionId
---@return lookout.Decision
local function toggle_fold(r, section)
  return decision(with(r, { folds = with(r.folds, { [section] = not M.collapsed(r, section) }) }), { RENDER_PANEL })
end

---A thread or draft line: Comments opens it.
---@param r lookout.Review
---@param p lookout.PanelAction
---@return lookout.Decision
local function panel_item(r, p)
  return decision(r, { { kind = "panel_item", action = p } })
end

---<CR> per panel line kind.
---@type table<string, fun(r: lookout.Review, p: lookout.PanelAction, ctx: lookout.DecideCtx): lookout.Decision>
local OPEN = {
  file = function(r, p)
    return decision(r, entry_of(r, p.path) and { open_file(p.path) } or nil)
  end,
  hunk = function(r, p)
    return decision(r, entry_of(r, p.path) and { open_file(p.path, p.line) } or nil)
  end,
  thread = panel_item,
  draft = panel_item,
  commit = function(r, p, ctx)
    local asked = asked_view(r, ctx)
    if asked.kind == "narrowed" and asked.sha == p.sha then
      return decision(r)
    end
    return load_view(r, { kind = "narrowed", sha = p.sha })
  end,
  toggle = function(r, p)
    return toggle_fold(r, p.section)
  end,
  description = function(r)
    return toggle_fold(r, "description")
  end,
  generated = function(r)
    return decision(with(r, { generated_expanded = not r.generated_expanded }), { RENDER_PANEL })
  end,
  interdiff = function(r, _, ctx)
    return enter_interdiff(r, ctx)
  end,
}

---The Review actions; every other action id decides nothing here.
---@type table<lookout.ReviewActionId, fun(r: lookout.Review, doc: lookout.ReviewDoc, ctx: lookout.DecideCtx): lookout.Decision>
local ACTIONS = {
  -- <Space>: a viewed file back to unviewed; otherwise viewed at its blob, recorded when this is the
  -- head's first review work (AD-20), then on to the next unviewed file. The effects stop at a failed
  -- save, so the head counts as recorded only when the record_reviewed effect runs, never here.
  toggle_viewed = function(r, doc, ctx)
    local f = entry_of(r, (cursor_at(ctx)))
    if not f then
      return decision(r)
    end
    if M.status_of(r, doc, f) == "viewed" then
      return decision(r, { { kind = "apply", changes = { { kind = "delete_viewed", path = f.path } } }, RENDER_PANEL })
    end
    local put = { kind = "put_viewed", viewed = { path = f.path, blob = mark_blob(r, f) } }
    local effects = { { kind = "apply", changes = { put } } }
    if M.should_record(r) then
      effects[#effects + 1] = { kind = "record_reviewed" }
    end
    effects[#effects + 1] = RENDER_PANEL
    local next_path = M.next_unviewed(r, doc, f.path)
    if next_path then
      effects[#effects + 1] = open_file(next_path)
    end
    return decision(r, effects)
  end,

  open = function(r, _, ctx)
    local handle = ctx.panel and OPEN[ctx.panel.kind]
    return handle and handle(r, ctx.panel, ctx) or decision(r)
  end,

  widen = function(r, _, ctx)
    return asked_view(r, ctx).kind == "full" and decision(r) or load_view(r, { kind = "full" })
  end,

  interdiff = function(r, _, ctx)
    return enter_interdiff(r, ctx)
  end,

  toggle_layout = function(r)
    return decision(with(r, { layout = r.layout == "inline" and "split" or "inline" }), { { kind = "render", what = "file" } })
  end,

  expand_diff = function(r, _, ctx)
    local f = entry_of(r, (cursor_at(ctx)))
    if not f then
      return decision(r)
    end
    local expanded = with(r.expanded, {})
    expanded[f.path] = not r.expanded[f.path] or nil
    return decision(with(r, { expanded = expanded }), { RENDER_PANEL })
  end,

  next_file = function(r, _, ctx)
    return open_path(r, M.adjacent_file(r, (cursor_at(ctx)), 1))
  end,

  prev_file = function(r, _, ctx)
    return open_path(r, M.adjacent_file(r, (cursor_at(ctx)), -1))
  end,

  next_unviewed = function(r, doc, ctx)
    return open_path(r, M.next_unviewed(r, doc, (cursor_at(ctx))))
  end,

  -- gF: the cursor's line in the working tree's copy of the file; a deleted file has none.
  goto_worktree = function(r, _, ctx)
    local path, line = cursor_at(ctx)
    local f = entry_of(r, path)
    if not f or f.status == "D" then
      return decision(r)
    end
    return decision(r, { { kind = "goto_worktree", path = f.path, line = line } })
  end,

  refresh = function(r)
    return decision(r, { { kind = "refresh" } })
  end,

  close = function(r)
    return decision(r, { { kind = "close" } })
  end,
}

---What `action` does to the review: the new review and the effects Review:dispatch runs, in order. A view
---key leaves the review as it is: its effect carries the view, and with_view takes it once its files are
---read.
---@param r lookout.Review
---@param doc lookout.ReviewDoc
---@param action lookout.ReviewActionId
---@param ctx lookout.DecideCtx
---@return lookout.Decision
function M.decide(r, doc, action, ctx)
  local handle = ACTIONS[action]
  return handle and handle(r, doc, ctx) or decision(r)
end

---The file a decision's effects open, and whether they also redraw the panel (<Space> moving on to the
---next unviewed file: the panel cursor follows it there).
---@param effects lookout.ReviewEffect[]
---@return lookout.RepoPath? opens
---@return boolean redraws
function M.opening(effects)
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

---`effects` with their open_file at `line` of the version reviewed: <CR> on the panel line of the file the pane
---already shows goes to a change in it (AS-024).
---@param effects lookout.ReviewEffect[]
---@param line integer?
---@return lookout.ReviewEffect[]
function M.opening_at(effects, line)
  return vim.tbl_map(function(e)
    return e.kind == "open_file" and with(e, { line = line }) or e
  end, effects)
end

return M
