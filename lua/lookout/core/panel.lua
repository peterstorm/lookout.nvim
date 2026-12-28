-- core/panel: a Review and its PanelModel -> the review panel's lines (AD-19, FR-031, FR-032). Pure: no
-- argument is changed and nothing is read but the arguments.
--
-- Layout, top to bottom (formats fixed by CT-5, tests/acceptance/review_panel_spec.lua, and CT-6,
-- types/comments.lua's "the panel's comment sections"):
--   identity   PanelHeader.identity ("#142 Refactor auth")
--   byline     one line per Byline variant: `<author> → <base> · <checks> · <checkout>` for an open PR,
--              `… · merged by <who> · <age>` / `… · closed without merging by <who> · <age>`, a commit's
--              `commit <short> · <author>`, a branch's `<branch> → <merge-base>`, a catch-up's
--              `<branch> · <from>..<to>`; the checks part is highlighted (LookoutChecks*)
--   optional   `⚠ local +N / PR +M (reviewing PR head)` while a checkout has diverged; `↻ N commits since
--              your last look [i]` while the reviewed ref is behind; `Interdiff  <from>..<to>` (naming a
--              rebase) in the interdiff view; `Narrowed to <short> <subject>` in a narrowed view
--   sections   Description, Files, Threads, Pending, Outdated, Commits, in that order (a catch-up's Files
--              list each MergedPrGroup's line, then that group's files, CT-9). A collapsed
--              section is its header alone prefixed "▸ " (review_core.collapsed owns the defaults); an
--              expanded one its header, then its entries
-- Every line carries a PanelAction (FR-031); a section's lines carry its id as `fold`.
--
-- Pending and Outdated partition every placed draft of PanelModel.drafts and .outdated (a draft in both
-- is listed once) and every placed note by relocation: outdated ones quote their snapshot. Drafts and
-- notes share the two sections (a PR review has drafts, any other review notes; the header counts
-- "drafts" or "notes" by target kind), and both entries act as `draft` with their id, since
-- PanelAction has no note variant.

local actor = require("lookout.core.actor")
local inline = require("lookout.core.inline")
local review_core = require("lookout.core.review")
local target_kind = require("lookout.core.target_kind")
local text = require("lookout.core.text")
local threads_core = require("lookout.core.threads")
local time = require("lookout.core.time")

local M = {}

local SHORT = 7
local GAP = "  "
local ENTRY = "  "
local DIFF_INDENT = "      "
local QUOTE = "    > "

---@param sha lookout.Sha
---@return string
local function short(sha)
  return sha:sub(1, SHORT)
end

---@param n integer
---@param word string
---@return string
local function count(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

---The first line of a markdown body (LF or CRLF).
---@param body string
---@return string
local function first_line(body)
  return body:match("^[^\r\n]*")
end

-- Lines --------------------------------------------------------------------------------------------------------

---A piece of a line: plain text, or text and its highlight group.
---@alias lookout.panel.Part string | { [1]: string, [2]: string }

---One line from its parts; each highlighted part becomes a span at its byte columns.
---@param parts lookout.panel.Part[]
---@param action lookout.PanelAction
---@param fold lookout.PanelSectionId?
---@return lookout.PanelLine
local function line(parts, action, fold)
  local text, spans, col = {}, {}, 0
  for _, p in ipairs(parts) do
    local s, hl = p, nil
    if type(p) == "table" then
      s, hl = p[1], p[2]
    end
    if hl and #s > 0 then
      spans[#spans + 1] = { col = col, end_col = col + #s, hl = hl }
    end
    text[#text + 1] = s
    col = col + #s
  end
  return { text = table.concat(text), spans = spans, action = action, fold = fold }
end

---An entry of a section before it is given its fold.
---@class lookout.panel.Entry
---@field parts lookout.panel.Part[]
---@field action lookout.PanelAction

---@param text string
---@param action lookout.PanelAction
---@return lookout.panel.Entry
local function entry(text, action)
  return { parts = { text }, action = action }
end

-- Header (AD-19) ---------------------------------------------------------------------------------------------

---@type table<lookout.ChecksState, lookout.panel.Part?>
local CHECKS = {
  passing = { "✓ checks", "LookoutChecksPass" },
  failing = { "✗ checks", "LookoutChecksFail" },
  pending = { "● checks", "LookoutChecksPending" },
}

---@param c lookout.Checkout
---@return string
local function checkout_text(c)
  if c.kind == "snapshot" then
    return "snapshot"
  end
  return c.private and "checked out · private" or "checked out"
end

---`<author> → <base>[ · <checks>] · <tail>`: every PR byline; `none` checks have no part.
---@param b lookout.PrBylineCommon
---@param tail string
---@return lookout.panel.Part[]
local function pr_parts(b, tail)
  local parts = { ("%s → %s"):format(actor.name(b.author), b.base) }
  local checks = CHECKS[b.checks]
  if checks then
    vim.list_extend(parts, { " · ", checks })
  end
  parts[#parts + 1] = " · " .. tail
  return parts
end

---Line 2's parts per Byline variant.
---@type fun(kind: lookout.ReviewTargetKind): fun(b: lookout.Byline, now: integer): lookout.panel.Part[]
local byline_of = target_kind.total({
  open_pr = function(b)
    return pr_parts(b, checkout_text(b.checkout))
  end,
  merged_pr = function(b, now)
    return pr_parts(b, ("merged by %s · %s"):format(actor.name(b.merged_by), time.ago(now, b.merged_at)))
  end,
  closed_pr = function(b, now)
    return pr_parts(b, ("closed without merging by %s · %s"):format(actor.name(b.closed_by), time.ago(now, b.closed_at)))
  end,
  commit = function(b)
    return { ("commit %s · %s"):format(b.short_sha, b.author) }
  end,
  branch = function(b)
    return { ("%s → %s"):format(b.branch, b.merge_base_short) }
  end,
  since_last_look = function(b)
    return { ("%s · %s..%s"):format(b.branch, b.from_short, b.to_short) }
  end,
})

local TARGET = { kind = "target" }

---The optional lines under the byline, in order: divergence, ↻, interdiff, narrowed.
---@param r lookout.Review
---@param m lookout.PanelModel
---@return lookout.PanelLine[]
local function optional_lines(r, m)
  local out = {}
  local b = m.header.byline
  if b.kind == "open_pr" then
    local c = b.checkout
    if c.kind == "checked_out" and (c.local_only > 0 or c.pr_only > 0) then
      out[#out + 1] = line({ ("⚠ local +%d / PR +%d (reviewing PR head)"):format(c.local_only, c.pr_only) }, TARGET)
    end
    if b.reviewed.kind == "behind" then
      out[#out + 1] = line({ ("↻ %s since your last look [i]"):format(count(b.reviewed.baseline.commits, "commit")) }, { kind = "interdiff" })
    end
  end
  local view = r.view
  if view.kind == "interdiff" then
    local text = ("Interdiff  %s..%s"):format(short(view.baseline.reviewed), short(r.target.pr.head_oid))
    if view.baseline.rebased then
      text = text .. " · rebased since your last look: includes base-branch changes"
    end
    out[#out + 1] = line({ text }, { kind = "interdiff" })
  elseif view.kind == "narrowed" then
    local subject
    for _, c in ipairs(m.commits) do
      if c.sha == view.sha then
        subject = c.subject
        break
      end
    end
    out[#out + 1] = line({ "Narrowed to " .. short(view.sha) .. (subject and " " .. subject or "") }, { kind = "commit", sha = view.sha })
  end
  return out
end

-- Description ------------------------------------------------------------------------------------------------

---@param m lookout.PanelModel
---@return string header
---@return fun(): lookout.panel.Entry[]
local function description(_, m)
  return "Description", function()
    local action = { kind = "description" }
    if #m.description == 0 then
      return { entry(ENTRY .. "No description.", action) }
    end
    return vim.tbl_map(function(l)
      return entry(ENTRY .. l, action)
    end, m.description)
  end
end

-- Files (FR-031, FR-032) -------------------------------------------------------------------------------------

---@type table<lookout.ViewedStatus, lookout.ViewedMark>
local MARK = { viewed = "✓", changed = "•", unviewed = " " }

---One hunk as unified diff lines under its file, each acting on the head line it shows at: a context or
---added line its own, a deleted line the head line it was above, except one after the hunk's last head
---line, which acts on that last line (the line it followed; the math.min clamp, not an off-by-one); a
---pure deletion's lines act on new_start; the hunk header its first head line.
---@param path lookout.RepoPath
---@param h lookout.PrHunk
---@return lookout.panel.Entry[]
local function hunk_entries(path, h)
  local new = h.new_lines
  local function at(k)
    return { kind = "hunk", path = path, line = math.max(1, h.new_start + k - 1) }
  end
  local out = { entry(DIFF_INDENT .. ("@@ -%d,%d +%d,%d @@"):format(h.old_start, h.old_count, h.new_start, h.new_count), at(1)) }
  local render = inline.render(h.old_lines, new)
  local deleted, added = {}, {}
  for _, v in ipairs(render.virt_lines) do
    deleted[v.above] = v.lines
  end
  for _, k in ipairs(render.added) do
    added[k] = true
  end
  local function deletions(above)
    local action = #new == 0 and at(1) or at(math.min(above, #new))
    for _, l in ipairs(deleted[above] or {}) do
      out[#out + 1] = { parts = { DIFF_INDENT, { "-" .. l, "DiffDelete" } }, action = action }
    end
  end
  for k, l in ipairs(new) do
    deletions(k)
    out[#out + 1] = added[k] and { parts = { DIFF_INDENT, { "+" .. l, "DiffAdd" } }, action = at(k) }
      or entry(DIFF_INDENT .. " " .. l, at(k))
  end
  deletions(#new + 1)
  return out
end

---A file's line: `<mark> <change> <path>[ ← <from>][  💬<threads>][  +<added> −<removed>]`, then its diff
---while expanded and loaded. `f` gives the change, origin and counts; `own`, the review's entry for the
---same path, the viewed mark and threads. They differ only under a catch-up group, whose `f` is what that
---group changed.
---@param r lookout.Review
---@param m lookout.PanelModel
---@param f lookout.FileEntry
---@param own lookout.FileEntry
---@return lookout.panel.Entry[]
local function file_entries(r, m, f, own)
  local counts = {}
  if f.additions > 0 then
    counts[#counts + 1] = "+" .. f.additions
  end
  if f.deletions > 0 then
    counts[#counts + 1] = "−" .. f.deletions
  end
  local text = ("%s%s %s %s"):format(ENTRY, MARK[review_core.status_of(r, m.doc, own)], f.status, f.path)
    .. (f.old_path and " ← " .. f.old_path or "")
    .. (own.threads > 0 and GAP .. "💬" .. own.threads or "")
    .. (#counts > 0 and GAP .. table.concat(counts, " ") or "")
  local out = { entry(text, { kind = "file", path = f.path }) }
  local diff = r.expanded[f.path] and m.expanded_diffs[f.path]
  if diff and diff.binary then
    out[#out + 1] = entry(DIFF_INDENT .. "binary file", { kind = "file", path = f.path })
  elseif diff then
    for _, h in ipairs(diff.hunks) do
      vim.list_extend(out, hunk_entries(f.path, h))
    end
  end
  return out
end

---A catch-up group's line, acting on the commit that landed it: a PR's `#<n> <title> · <author>`, a direct
---push's `<short> <subject> · direct push`.
---@param g lookout.MergedPrGroup
---@return lookout.panel.Entry
local function group_entry(g)
  local text = g.kind == "pr" and ("#%d %s · %s"):format(g.pr.number, g.pr.title, actor.name(g.pr.author))
    or ("%s %s · direct push"):format(short(g.commit), g.subject)
  return entry(ENTRY .. text, { kind = "commit", sha = g.commit })
end

---The files that are not generated: in path order, or for a catch-up each group's line (CT-9), then the
---files that group changed, a file changed by two groups under both. A group's file the review does not
---list (changed, then changed back) is its own entry.
---@param r lookout.Review
---@param m lookout.PanelModel
---@return lookout.panel.Entry[]
local function ungenerated(r, m)
  local out = {}
  if r.target.kind ~= "since_last_look" then
    for _, f in ipairs(r.files) do
      if not f.generated then
        vim.list_extend(out, file_entries(r, m, f, f))
      end
    end
    return out
  end
  local own = {}
  for _, f in ipairs(r.files) do
    own[f.path] = f
  end
  for _, g in ipairs(r.target.groups) do
    out[#out + 1] = group_entry(g)
    for _, f in ipairs(g.files) do
      local o = own[f.path] or f
      if not o.generated then
        vim.list_extend(out, file_entries(r, m, f, o))
      end
    end
  end
  return out
end

---The files that are not generated, then one line for the generated ones, listing them after it while
---expanded (review_core's panel order).
---@param r lookout.Review
---@param m lookout.PanelModel
---@return string header
---@return fun(): lookout.panel.Entry[]
local function files(r, m)
  local viewed = 0
  for _, f in ipairs(r.files) do
    if review_core.status_of(r, m.doc, f) == "viewed" then
      viewed = viewed + 1
    end
  end
  return ("Files  %d/%d viewed"):format(viewed, #r.files), function()
    local out, generated = ungenerated(r, m), {}
    for _, f in ipairs(r.files) do
      if f.generated then
        generated[#generated + 1] = f
      end
    end
    if #generated == 0 then
      return out
    end
    local action = { kind = "generated" }
    if not r.generated_expanded then
      local first = generated[1].path .. (#generated > 1 and " …" or "")
      out[#out + 1] = entry(("%s▸ %d generated (%s) collapsed"):format(ENTRY, #generated, first), action)
      return out
    end
    out[#out + 1] = entry(("%s▾ %d generated"):format(ENTRY, #generated), action)
    for _, f in ipairs(generated) do
      vim.list_extend(out, file_entries(r, m, f, f))
    end
    return out
  end
end

-- Threads (FR-050) -------------------------------------------------------------------------------------------

---Where a thread is, and the line it sorts by (a file-level thread before every line).
---@param t lookout.Thread
---@return string place
---@return integer line
local function thread_place(t)
  local a = t.anchor
  if a.kind == "lines" then
    return ("%s:%d"):format(t.path, a.range.first), a.range.first
  elseif a.kind == "outdated" then
    return ("%s:%d (outdated)"):format(t.path, a.original.first), a.original.first
  end
  return t.path, 0
end

---Sorted by path, then line, then the given order.
---@param m lookout.PanelModel
---@return string header
---@return fun(): lookout.panel.Entry[]
local function threads(_, m)
  local n = threads_core.counts(m.threads)
  return ("Threads  %d open · %d resolved"):format(n.open, n.resolved), function()
    local rows = {}
    for i, t in ipairs(m.threads) do
      local place, at = thread_place(t)
      rows[i] = { t = t, place = place, at = at, i = i }
    end
    table.sort(rows, function(a, b)
      if a.t.path ~= b.t.path then
        return a.t.path < b.t.path
      elseif a.at ~= b.at then
        return a.at < b.at
      end
      return a.i < b.i
    end)
    return vim.tbl_map(function(row)
      local t = row.t
      local opener = t.comments[1]
      local said = first_line(opener.body)
      local text = ("%s%s %s%s%s:%s"):format(ENTRY, t.resolved and "✓" or "●", row.place, GAP, actor.name(opener.author), said ~= "" and " " .. said or "")
      return entry(text, { kind = "thread", id = t.id })
    end, rows)
  end
end

-- Pending and Outdated (FR-052, FR-053, FR-105) -----------------------------------------------------------------

---A draft or note as its section lists it.
---@class lookout.panel.Item
---@field id string
---@field path lookout.RepoPath
---@field at integer          the line it sorts by (0: file-level)
---@field place string        `<path>`, `<path>:<lines>`, `<path>:<lines> ↷`
---@field body string
---@field snapshot string[]?  set iff outdated: the code it was written on

---@param d lookout.LineDraft
---@return lookout.LineRange
local function draft_range(d)
  return d.kind == "line" and { first = d.line, last = d.line } or d.range
end

---@param subject lookout.Draft|lookout.Note
---@param range lookout.LineRange?    where it was written (nil: file-level)
---@param relocation lookout.Relocation?
---@return lookout.panel.Item
local function item(subject, range, relocation)
  local it = { id = subject.id, path = subject.path, body = subject.body, at = 0, place = subject.path }
  if not range then
    return it
  elseif relocation.kind == "outdated" then
    it.at, it.place, it.snapshot = range.first, subject.path .. ":" .. text.range(range), subject.snapshot
  else
    local now = relocation.range
    it.at = now.first
    it.place = subject.path .. ":" .. text.range(now) .. (relocation.kind == "drifted" and " ↷" or "")
  end
  return it
end

---@param a lookout.panel.Item
---@param b lookout.panel.Item
---@return boolean
local function by_place(a, b)
  if a.path ~= b.path then
    return a.path < b.path
  elseif a.at ~= b.at then
    return a.at < b.at
  end
  return a.id < b.id
end

---Every placed draft (once per id) and note, split into pending and outdated, each in path and line
---order.
---@param m lookout.PanelModel
---@return lookout.panel.Item[] pending
---@return lookout.panel.Item[] outdated
local function partition(m)
  local items, seen = {}, {}
  for _, list in ipairs({ m.drafts, m.outdated }) do
    for _, p in ipairs(list) do
      if not seen[p.draft.id] then
        seen[p.draft.id] = true
        items[#items + 1] = p.kind == "file" and item(p.draft) or item(p.draft, draft_range(p.draft), p.relocation)
      end
    end
  end
  for _, p in ipairs(m.notes) do
    items[#items + 1] = p.kind == "file" and item(p.note) or item(p.note, p.note.range, p.relocation)
  end
  local pending, outdated = {}, {}
  for _, it in ipairs(items) do
    local into = it.snapshot and outdated or pending
    into[#into + 1] = it
  end
  table.sort(pending, by_place)
  table.sort(outdated, by_place)
  return pending, outdated
end

---`<place>  <first body line>`, then an outdated item's code quoted.
---@param it lookout.panel.Item
---@return lookout.panel.Entry[]
local function item_entries(it)
  local action = { kind = "draft", id = it.id }
  local said = first_line(it.body)
  local out = { entry(ENTRY .. it.place .. (said ~= "" and GAP .. said or ""), action) }
  for _, code in ipairs(it.snapshot or {}) do
    out[#out + 1] = entry(QUOTE .. code, action)
  end
  return out
end

---@param list lookout.panel.Item[]
---@return fun(): lookout.panel.Entry[]
local function items_of(list)
  return function()
    local out = {}
    for _, it in ipairs(list) do
      vim.list_extend(out, item_entries(it))
    end
    return out
  end
end

---@param r lookout.Review
---@param m lookout.PanelModel
---@return string header
---@return fun(): lookout.panel.Entry[]
local function pending(r, m)
  local list = partition(m)
  return ("Pending  %s"):format(count(#list, target_kind.is_pr(r.target.kind) and "draft" or "note")), items_of(list)
end

---@param m lookout.PanelModel
---@return string header
---@return fun(): lookout.panel.Entry[]
local function outdated(_, m)
  local _, list = partition(m)
  return ("Outdated  %d"):format(#list), items_of(list)
end

-- Commits ----------------------------------------------------------------------------------------------------

---@param m lookout.PanelModel
---@return string header
---@return fun(): lookout.panel.Entry[]
local function commits(_, m)
  return ("Commits (%d)"):format(#m.commits), function()
    return vim.tbl_map(function(c)
      return entry(("%s%s %s"):format(ENTRY, short(c.sha), c.subject), { kind = "commit", sha = c.sha })
    end, m.commits)
  end
end

-- render -----------------------------------------------------------------------------------------------------

---The sections in panel order, each its header text and (built only while expanded) its entries.
---@type { id: lookout.PanelSectionId, build: fun(r: lookout.Review, m: lookout.PanelModel): string, fun(): lookout.panel.Entry[] }[]
local SECTIONS = {
  { id = "description", build = description },
  { id = "files", build = files },
  { id = "threads", build = threads },
  { id = "pending", build = pending },
  { id = "outdated", build = outdated },
  { id = "commits", build = commits },
}

---@param r lookout.Review
---@param m lookout.PanelModel
---@return lookout.PanelLine[]
function M.render(r, m)
  local h = m.header
  local out = {
    line({ h.identity }, TARGET),
    line(byline_of(h.byline.kind)(h.byline, m.now), TARGET),
  }
  vim.list_extend(out, optional_lines(r, m))
  for _, s in ipairs(SECTIONS) do
    local header, entries = s.build(r, m)
    local collapsed = review_core.collapsed(r, s.id)
    out[#out + 1] = line({ (collapsed and "▸ " or "") .. header }, { kind = "toggle", section = s.id }, s.id)
    if not collapsed then
      for _, e in ipairs(entries()) do
        out[#out + 1] = line(e.parts, e.action, s.id)
      end
    end
  end
  return out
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

---The description section's lines: a PR's body, a commit's message; none for a target without either.
---@param target lookout.ReviewTarget
---@return string[]
function M.description(target)
  if target.pr then
    return lines_of(target.pr.body)
  elseif target.kind == "commit" then
    return lines_of(target.message)
  end
  return {}
end

---The row of `path`'s file line, nil when the panel lists none (a collapsed section or generated group).
---@param lines lookout.PanelLine[]
---@param path lookout.RepoPath
---@return integer?
function M.file_row(lines, path)
  for row, l in ipairs(lines) do
    if l.action.kind == "file" and l.action.path == path then
      return row
    end
  end
  return nil
end

return M
