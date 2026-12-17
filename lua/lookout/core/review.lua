-- core/review: one tab's review and what each review key does to it (AD-19, AD-20, AD-24, AD-25, AD-27).
-- Pure, and no function mutates its arguments: the transitions (`new`, `with_ref`, `recorded`,
-- `with_files`) return a new Review, `decide` returns a Decision, and every other function only reads.
--
-- Invariants every Review holds, kept by `new` (the only constructor) and the transitions below:
--   * `reviewed` is `tracked` iff the target is an open PR; `with_ref`, `recorded` and `cas_old` refuse
--     an untracked review (a caller defect, raised);
--   * an `interdiff` view exists only while the ref is `behind`, carrying that ref's Baseline: `decide`
--     enters it only from a behind ref, and `with_ref` moves it to the new ref's baseline or back to full;
--   * `files` are in path order.
-- Viewed marks are not here: the ReviewDoc is their only copy (AD-24), read through `status_of`.
--
-- `decide` is total over every ReviewActionId: an action another module handles (hunk motions in the
-- file pane; thread, comment and submit keys in Comments; `D` in History; `g?` in the help view) or one
-- that does not apply to the review's target, view or cursor answers the review unchanged and no
-- effects. `browse` (gx) is among them: its URLs need the session's GitHubRepo and the threads' URLs,
-- neither of which reaches decide (DecideCtx), so the orchestrator builds them through core/urls.lua.

local M = {}

local SHORT = 7

---Sections collapsed when the review opens (FR-031); every other section starts expanded.
---@type table<lookout.PanelSectionId, boolean>
local COLLAPSED_BY_DEFAULT = { description = true, commits = true }

---@param t table
---@param fields table
---@return table
local function with(t, fields)
  return vim.tbl_extend("force", {}, t, fields)
end

---@param sha lookout.Sha
---@return string
local function short(sha)
  return sha:sub(1, SHORT)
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
  return t.head.kind == "branch" and t.head.name or "detached at " .. short(t.head.oid)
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

---@type table<lookout.ReviewTargetKind, lookout.review.Kind>
local KINDS = {
  open_pr = {
    tracks = true,
    head = pr_head,
    label = pr_label,
    identity = pr_identity,
    byline = function(r)
      local ref = r.reviewed.ref
      return pr_byline(r.target, {
        checkout = checkout_of(r.target.mode),
        reviewed = ref.kind == "behind" and ref.baseline or nil,
      })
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
      return short(t.sha)
    end,
    identity = function(t)
      return ("%s %s"):format(short(t.sha), t.subject)
    end,
    byline = function(r)
      local t = r.target
      return { kind = "commit", short_sha = short(t.sha), subject = t.subject, author = t.author }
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
      return { kind = "branch", branch = branch_name(r.target), merge_base_short = short(r.target.merge_base) }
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
      return { kind = "since_last_look", branch = t.branch, from_short = short(t.from), to_short = short(t.to) }
    end,
  },
}

---@param target lookout.ReviewTarget
---@return lookout.review.Kind
local function kind_of(target)
  local kind = KINDS[target.kind]
  if not kind then
    error("review target kind outside ReviewTarget: " .. tostring(target.kind), 3)
  end
  return kind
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
---tracked iff the target is an open PR. A tracked head starts at `none` until reviewed:read answers
---(with_ref).
---@param target lookout.ReviewTarget
---@param files lookout.FileEntry[]
---@return lookout.Review
function M.new(target, files)
  local reviewed = kind_of(target).tracks and { kind = "tracked", ref = { kind = "none" }, recorded = false }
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

---`r`'s tracked head, or a caller defect naming what asked for it.
---@param r lookout.Review
---@param what string
---@return { kind: "tracked", ref: lookout.ReviewedRef, recorded: boolean }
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

---The tab recorded at its loaded head: decide's <Space> and Review:note_review_work both take this step
---when should_record holds, so the head is recorded once.
---@param r lookout.Review
---@return lookout.Review
function M.recorded(r)
  return with(r, { reviewed = with(tracked(r, "recorded"), { recorded = true }) })
end

---Whether review work now records the head: tracked, not yet recorded at this head, the ref not at it.
---@param r lookout.Review
---@return boolean
function M.should_record(r)
  local reviewed = r.reviewed
  return reviewed.kind == "tracked" and not reviewed.recorded and reviewed.ref.kind ~= "at_head"
end

---The compare-and-swap's old value for reviewed:record: nil (the zero OID) when there is no ref, the
---reviewed head when it is behind, the loaded head when it is there already.
---@param r lookout.Review
---@return lookout.Sha?
function M.cas_old(r)
  local ref = tracked(r, "cas_old").ref
  if ref.kind == "behind" then
    return ref.baseline.reviewed
  elseif ref.kind == "at_head" then
    return kind_of(r.target).head(r.target)
  end
  return nil
end

---The view's files, replaced (narrowing, widening, the interdiff, a reload), in path order.
---@param r lookout.Review
---@param files lookout.FileEntry[]
---@return lookout.Review
function M.with_files(r, files)
  return with(r, { files = in_path_order(files) })
end

-- Viewed status and navigation (AD-24, FR-035) ----------------------------------------------------------------

---The blob a viewed mark of `entry` names: its blob at the reviewed head, or for a deleted file the zero
---object id of the head's length (a deleted file has no blob, and a Viewed mark needs a Sha).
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

---@param r lookout.Review
---@param path lookout.RepoPath?
---@return lookout.FileEntry?
local function entry_of(r, path)
  local i = index_of(r.files, path)
  return i and r.files[i]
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

---@param r lookout.Review
---@param view lookout.ReviewView
---@return lookout.Decision
local function load_view(r, view)
  return decision(with(r, { view = view }), { { kind = "load_files" }, RENDER_PANEL })
end

---`i` and the ↻ line: from the full view of an open PR whose ref is behind, only what changed since that
---Baseline, over the PR's files (FR-063).
---@param r lookout.Review
---@return lookout.Decision
local function enter_interdiff(r)
  local reviewed = r.reviewed
  if r.view.kind ~= "full" or reviewed.kind ~= "tracked" or reviewed.ref.kind ~= "behind" then
    return decision(r)
  end
  local paths = vim.tbl_map(function(f)
    return f.path
  end, r.files)
  return decision(
    with(r, { view = { kind = "interdiff", baseline = reviewed.ref.baseline } }),
    { { kind = "interdiff", paths = paths }, RENDER_PANEL }
  )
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
---@type table<string, fun(r: lookout.Review, p: lookout.PanelAction): lookout.Decision>
local OPEN = {
  file = function(r, p)
    return decision(r, entry_of(r, p.path) and { open_file(p.path) } or nil)
  end,
  hunk = function(r, p)
    return decision(r, entry_of(r, p.path) and { open_file(p.path, p.line) } or nil)
  end,
  thread = panel_item,
  draft = panel_item,
  commit = function(r, p)
    if r.view.kind == "narrowed" and r.view.sha == p.sha then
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
  interdiff = enter_interdiff,
}

---The Review actions; every other action id decides nothing here.
---@type table<lookout.ReviewActionId, fun(r: lookout.Review, doc: lookout.ReviewDoc, ctx: lookout.DecideCtx): lookout.Decision>
local ACTIONS = {
  -- <Space>: a viewed file back to unviewed; otherwise viewed at its blob, recorded when this is the
  -- head's first review work (AD-20), then on to the next unviewed file.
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
    local out = r
    if M.should_record(r) then
      out = M.recorded(r)
      effects[#effects + 1] = { kind = "record_reviewed" }
    end
    effects[#effects + 1] = RENDER_PANEL
    local next_path = M.next_unviewed(r, doc, f.path)
    if next_path then
      effects[#effects + 1] = open_file(next_path)
    end
    return decision(out, effects)
  end,

  open = function(r, _, ctx)
    local handle = ctx.panel and OPEN[ctx.panel.kind]
    return handle and handle(r, ctx.panel) or decision(r)
  end,

  widen = function(r)
    return r.view.kind == "full" and decision(r) or load_view(r, { kind = "full" })
  end,

  interdiff = enter_interdiff,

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

---What `action` does to the review: the new review and the effects Review:dispatch runs, in order.
---@param r lookout.Review
---@param doc lookout.ReviewDoc
---@param action lookout.ReviewActionId
---@param ctx lookout.DecideCtx
---@return lookout.Decision
function M.decide(r, doc, action, ctx)
  local handle = ACTIONS[action]
  return handle and handle(r, doc, ctx) or decision(r)
end

return M
