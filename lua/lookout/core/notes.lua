-- core/notes: local notes on targets without a PR (FR-058, FR-064, FR-107). Pure.
--   start     a fresh note for a compose request
--   resume    the note a compose request would edit, by where the notes now stand
--   as_draft  the draft a note is shown as in the composer
--   follow    the notes brought to the commit reviewed: what `y` copies, and what it stores
--   markdown  every note as `path:line`, the code it was written on, and its text (`y`, AS-058)
-- Where a note stands on the loaded content is core/placement's to decide.
-- Notes are found again by target through the review document's ReviewKey (core/repo.review_key): by
-- commit SHA, by branch, by branch plus start point for a catch-up.
--
-- A lines note's snapshot is the code it was written on (#snapshot == its lines, as a draft's, FR-105).
-- markdown quotes that snapshot at the range stored in the note and never reads the current file, so an
-- outdated note keeps its original code. It relocates nothing: it takes Notes, not PlacedNotes.

local placement = require("lookout.core.placement")
local text = require("lookout.core.text")

local M = {}

-- Composing -----------------------------------------------------------------------------------------------

---A fresh note: on the whole file for C, else on req's lines with the code they hold in `file_lines`. S
---makes a lines note too: a local note proposes a change to no one.
---@param id string
---@param req lookout.ComposeRequest
---@param rev lookout.NoteRev
---@param file_lines string[]
---@return lookout.Note
function M.start(id, req, rev, file_lines)
  if req.kind == "file" then
    return { kind = "file", id = id, path = req.path, rev = rev, body = "" }
  end
  local a = placement.capture(file_lines, req.range)
  return { kind = "lines", id = id, path = req.path, rev = rev, range = a.range, snapshot = a.snapshot, body = "" }
end

---The note req would edit: the path's file note for C, else the lines note that now stands on req's lines.
---nil when there is none. The line numbers a note was written with decide nothing, as in drafts.resume.
---@param placed lookout.PlacedNote[]  where the notes stand on the content req's lines count
---@param req lookout.ComposeRequest
---@return lookout.Note?
function M.resume(placed, req)
  for _, p in ipairs(placed) do
    if p.note.path == req.path and (req.kind == "file") == (p.kind == "file") then
      if p.kind == "file" or placement.stands_on(p.relocation, req.range) then
        return p.note
      end
    end
  end
  return nil
end

---The draft a note is composed as: the composer shows a draft's place, code and text, which a note has
---on the side it was written on, and drafts.with_text reads the note's text back.
---@param n lookout.Note
---@return lookout.Draft
function M.as_draft(n)
  local at = { id = n.id, path = n.path, side = "RIGHT", commit = n.rev.kind == "commit" and n.rev.sha or "", body = n.body }
  if n.kind == "file" then
    return vim.tbl_extend("force", at, { kind = "file" })
  elseif n.range.first == n.range.last then
    return vim.tbl_extend("force", at, { kind = "line", line = n.range.first, snapshot = n.snapshot })
  end
  return vim.tbl_extend("force", at, { kind = "range", range = n.range, snapshot = n.snapshot })
end

-- The copy ------------------------------------------------------------------------------------------------

---`notes` brought to `head`, the commit reviewed. A lines note written at another commit whose lines moved
---is put at its new lines on `head`, both in `notes` and in `changes`, which stores it there. An outdated
---one keeps the lines and code it was written on; `unread` counts those outdated because how their file
---changed could not be read.
---@param notes lookout.Note[]
---@param placed lookout.PlacedNote[]  where they stand on `head`
---@param head lookout.Sha
---@return lookout.FollowedNotes
function M.follow(notes, placed, head)
  local at = {} ---@type table<string, lookout.Relocation>
  for _, p in ipairs(placed) do
    if p.kind == "lines" and p.note.rev.kind == "commit" then
      at[p.note.id] = p.relocation
    end
  end
  local out = { notes = {}, changes = {}, unread = 0 } ---@type lookout.FollowedNotes
  for i, n in ipairs(notes) do
    local now = at[n.id]
    if now and now.kind == "drifted" then
      n = vim.tbl_extend("force", n, { range = now.range, rev = { kind = "commit", sha = head } })
      out.changes[#out.changes + 1] = { kind = "put_note", note = n }
    elseif now and now.kind == "outdated" and now.cause == "unreadable" then
      out.unread = out.unread + 1
    end
    out.notes[i] = n
  end
  return out
end

---Copy order: by path, a file note first, then by first line, then by id.
---@param a lookout.Note
---@param b lookout.Note
---@return boolean
local function copy_order(a, b)
  local la, lb = a.kind == "file" and 0 or a.range.first, b.kind == "file" and 0 or b.range.first
  if a.path ~= b.path then
    return a.path < b.path
  elseif la ~= lb then
    return la < lb
  end
  return a.id < b.id
end

---A note's place (`path`, or `path:line[-last]`), its code fenced for a lines note, then its text; a note
---without text ends at its place or code.
---@param n lookout.Note
---@return string
local function section(n)
  local parts
  if n.kind == "file" then
    parts = { n.path }
  else
    local r = n.range
    local where = r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
    local code = table.concat(n.snapshot, "\n")
    local fence = text.fence_for(code)
    parts = { n.path .. ":" .. where, fence, code, fence }
  end
  if n.body ~= "" then
    parts[#parts + 1] = n.body
  end
  return table.concat(parts, "\n")
end

---Every note, in copy order, a blank line apart; no notes copy as "".
---@param notes lookout.Note[]
---@return string
function M.markdown(notes)
  local sorted = vim.list_slice(notes)
  table.sort(sorted, copy_order)
  return table.concat(vim.tbl_map(section, sorted), "\n\n")
end

return M
