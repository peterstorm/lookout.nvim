-- core/notes: local notes on targets without a PR (FR-058, FR-064, FR-107). Pure.
--   place     a note's placement on the loaded content, computed (AD-6), never stored: through a
--             lookout.DraftDrift, by drafts.relocation, the one rule drafts are placed by too
--   markdown  every note as `path:line`, the code it was written on, and its text (`y`, AS-058)
-- Notes are found again by target through the review document's ReviewKey (core/repo.review_key): by
-- commit SHA, by branch, by branch plus start point for a catch-up.
--
-- Deviation from lookout.NotesModule (types/comments.lua): markdown takes no `quote` reader. A lines
-- note's snapshot is the code it was written on (#snapshot == its lines, as a draft's, FR-105). The copy
-- quotes the note's own snapshot at the range stored in the note and never reads the current file, so
-- an outdated note keeps its original code. markdown relocates nothing: it takes Notes, not PlacedNotes.
-- A caller passing a reader is unaffected (Lua drops the extra argument).

local drafts = require("lookout.core.drafts")
local text = require("lookout.core.text")

local M = {}

---A lines note relocates as its anchor does (same → anchored, moved → drifted, any changed or gone line
---→ outdated). `at` runs from the content n.range counts lines of to the content the tab loaded: head
---when that is the note's rev, so it stays on its range; unreadable when the drift could not be read, so
---it is outdated, never placed at its stored range. A file note ignores `at`.
---@param n lookout.Note
---@param at lookout.DraftDrift
---@return lookout.PlacedNote
function M.place(n, at)
  if n.kind == "file" then
    return { kind = "file", note = n }
  end
  return { kind = "lines", note = n, relocation = drafts.relocation(n, at) }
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
