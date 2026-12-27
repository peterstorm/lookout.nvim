-- core/placement: where a stored line draft or line note stands on the loaded content (FR-010, FR-053,
-- FR-064, FR-107, AD-3, AD-6). The one placement rule, pure: anchors, item drifts and file lines arrive as
-- parameters, and every relocation goes through core/drift. What a place_* function answers is recomputed at
-- each call, never stored. A stored range has two writers, both of notes: worktree_relocations moves a
-- working-tree note's range with its code (below), and the note copy (`y`, core/notes.follow) puts a commit
-- note whose lines moved at its new lines on the commit reviewed. A stored draft's lines never change: a
-- submission counts them on the head it reviews in a copy (core/drafts.follow).
--
--   capture, relocate      an anchor (lines and the code on them), and where a drift puts it
--   relocation             the same through an item drift (lookout.ItemDrift): written on the loaded
--                          content, a drift to it, or a drift that could not be read
--   stands_on              whether a relocation is exactly the lines asked about: what a comment resumes
--   place_line_draft, place_line_note, place_drafts
--                          a draft, or a note written at a commit, through its item drift
--   place_worktree_note    a branch review's note, on the working tree's content
--   worktree_relocations   the put_notes that keep those notes on their code as that content changes
--   place_file_draft, place_file_note
--                          a file item stands on its file and takes no drift
--
-- An item with any changed or deleted line, or whose drift could not be read, is outdated (its cause says
-- which), never placed on different code or left at its stored lines.
--
-- A working-tree note's stored range is its place, so the copy (`y`, notes.markdown) and the next placement
-- read it. worktree_relocations moves it, finding its code in the content now (placed_range):
--   1. When the content last seen for the file holds the note's code at its range, that content's drift to
--      the one now relocates it: exact, even for code repeated elsewhere in the file.
--   2. Otherwise (nothing seen yet: a review opening, or the first change after it; or Review has not
--      applied an earlier answer, so the document is behind), or when that drift says outdated: the note
--      holds at its range, or its code is found by the drift from the note's own code to the content (its
--      lines kept, contiguous), or it is outdated. This depends only on what the document says and the
--      content, so it is the same however many answers Review dropped.

local drift = require("lookout.core.drift")

local M = {}

-- Anchors -------------------------------------------------------------------------------------------------

---@param lines string[]
---@param range lookout.LineRange  within lines
---@return lookout.LinesAnchor
function M.capture(lines, range)
  assert(
    1 <= range.first and range.first <= range.last and range.last <= #lines,
    "capture needs a range within the lines"
  )
  return {
    range = { first = range.first, last = range.last },
    snapshot = vim.list_slice(lines, range.first, range.last),
  }
end

---What each preserved translation makes of an anchor; any other is outdated.
local PLACED = { same = "anchored", moved = "drifted" }

---@param a lookout.LinesAnchor
---@param d lookout.Drift  a.range within d's old side
---@return lookout.Relocation
function M.relocate(a, d)
  assert(a.range.last <= d.old_len, "relocate needs the anchor's range within the drift's old side")
  local t = drift.translate_range(d, a.range)
  local kind = PLACED[t.kind]
  return kind and { kind = kind, range = t.range } or { kind = "outdated", cause = "changed" }
end

---Where an anchor stored against one content is on the loaded one, as `at` says: written on the loaded
---content, its own lines; through a drift whose old side holds its lines, wherever relocate puts them;
---through a drift whose old side lacks them, or one that could not be read, outdated.
---@param a lookout.LinesAnchor
---@param at lookout.ItemDrift
---@return lookout.Relocation
function M.relocation(a, at)
  local kind = type(at) == "table" and at.kind
  if kind == "head" then
    return { kind = "anchored", range = { first = a.range.first, last = a.range.last } }
  elseif kind == "drift" then
    return a.range.last <= at.drift.old_len and M.relocate(a, at.drift) or { kind = "outdated", cause = "changed" }
  end
  assert(kind == "unreadable", "placing a line item needs its ItemDrift: head, drift or unreadable")
  return { kind = "outdated", cause = "unreadable" }
end

---Whether an item relocated to `at` stands on exactly `range`. An outdated one stands on no line.
---@param at lookout.Relocation
---@param range lookout.LineRange  counted on the content the item was placed on
---@return boolean
function M.stands_on(at, range)
  return at.kind ~= "outdated" and at.range.first == range.first and at.range.last == range.last
end

-- Drafts --------------------------------------------------------------------------------------------------

---@param d lookout.FileDraft
---@return lookout.PlacedFileDraft
function M.place_file_draft(d)
  return { kind = "file", draft = d }
end

---@param d lookout.LineDraft
---@param at lookout.ItemDrift  from d's side's file at d.commit to the same side's file loaded
---@return lookout.PlacedLineDraft
function M.place_line_draft(d, at)
  -- The anchor d was started on (capture); store_parse re-checks that the snapshot covers it.
  local range = d.kind == "line" and { first = d.line, last = d.line } or d.range
  return { kind = "lines", draft = d, relocation = M.relocation({ range = range, snapshot = d.snapshot }, at) }
end

---Every draft placed, in order; each line draft through drift_of(d.side, d.commit, d.path), so a LEFT
---draft only ever meets its base file's drift. A file draft asks for none.
---@param drafts lookout.Draft[]
---@param drift_of fun(side: lookout.Side, commit: lookout.Sha, path: lookout.RepoPath): lookout.ItemDrift
---@return lookout.PlacedDraft[]
function M.place_drafts(drafts, drift_of)
  return vim.tbl_map(function(d)
    return d.kind == "file" and M.place_file_draft(d) or M.place_line_draft(d, drift_of(d.side, d.commit, d.path))
  end, drafts)
end

-- Notes ---------------------------------------------------------------------------------------------------

---@param n lookout.FileNote
---@return lookout.PlacedNote
function M.place_file_note(n)
  return { kind = "file", note = n }
end

---@param n lookout.LinesNote  rev commit
---@param at lookout.ItemDrift  from n.path's file at that commit to the one loaded
---@return lookout.PlacedNote
function M.place_line_note(n, at)
  assert(n.rev.kind == "commit", "place_line_note needs a note written at a commit, not one on the working tree")
  return { kind = "lines", note = n, relocation = M.relocation(n --[[@as lookout.LinesAnchor]], at) }
end

---Whether `lines` hold `code` at `range`.
---@param lines string[]
---@param range lookout.LineRange
---@param code string[]
---@return boolean
local function holds(lines, range, code)
  return range.last <= #lines and vim.deep_equal(vim.list_slice(lines, range.first, range.last), code)
end

---Where a working-tree note stands on `now`, the content the tab has for its file (nil: none, so it
---stands at its range). It stands at its stored range while `now` holds its code there: anchored at
---`first`, the range the tab first saw it at, else moved there (drifted, ↷). Once its code is gone from
---its range it is outdated (FR-053).
---@param n lookout.LinesNote  rev worktree
---@param now string[]?
---@param first lookout.LineRange
---@return lookout.PlacedNote
function M.place_worktree_note(n, now, first)
  assert(n.rev.kind == "worktree", "place_worktree_note needs a note on the working tree, not one written at a commit")
  assert(first, "place_worktree_note needs the range the tab first saw the note at")
  local relocation
  if now and not holds(now, n.range, n.snapshot) then
    relocation = { kind = "outdated", cause = "changed" }
  else
    local kind = vim.deep_equal(n.range, first) and "anchored" or "drifted"
    relocation = { kind = kind, range = { first = n.range.first, last = n.range.last } }
  end
  return { kind = "lines", note = n, relocation = relocation }
end

---Where `code` is in `lines`, found by the drift from the code itself: every line kept, contiguous. nil
---when that drift does not keep it so: `lines` lack some of it, or hold it whole but the diff matched its
---lines apart ({ "", "a" } in { "", "", "a" }). The note is then outdated, never placed on other code.
---@param code string[]
---@param lines string[]
---@return lookout.LineRange?
local function find(code, lines)
  return M.relocate({ range = { first = 1, last = #code }, snapshot = code }, drift.compute(code, lines)).range
end

---Where a working-tree note's code is in `now` (rules 1 and 2 above); nil when it is outdated.
---@param n lookout.LinesNote
---@param seen string[]?  the content last seen for the file
---@param now string[]
---@return lookout.LineRange?
local function placed_range(n, seen, now)
  local followed = seen and holds(seen, n.range, n.snapshot) and M.relocate(n --[[@as lookout.LinesAnchor]], drift.compute(seen, now)).range
  if followed then
    return followed
  end
  return holds(now, n.range, n.snapshot) and n.range or find(n.snapshot, now)
end

---A put_note at its new range (code and text unchanged) for each live working-tree lines note of `path`
---whose code moved, in note id order. A note whose code was rewritten or deleted gets none: it keeps its
---range and original code, outdated.
---@param doc lookout.ReviewDoc
---@param path lookout.RepoPath
---@param seen string[]?  the content last seen for the file; nil when nothing was
---@param now string[]
---@return lookout.DocChange[]
function M.worktree_relocations(doc, path, seen, now)
  local ids = vim.tbl_keys(doc.notes)
  table.sort(ids)
  local changes = {}
  for _, id in ipairs(ids) do
    local item = doc.notes[id]
    local n = not item.deleted and item.value or nil
    if n and n.kind == "lines" and n.path == path and n.rev.kind == "worktree" then
      local range = placed_range(n, seen, now)
      if range and not vim.deep_equal(range, n.range) then
        changes[#changes + 1] = { kind = "put_note", note = vim.tbl_extend("force", n, { range = range }) }
      end
    end
  end
  return changes
end

return M
