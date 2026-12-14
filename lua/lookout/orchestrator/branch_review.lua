-- orchestrator/branch_review: a branch review's live diff and its local notes as the content changes
-- (FR-064, AS-069, FR-107, AD-25). Draws nothing and holds no token: it answers Review, which applies
-- the changes, renders and checks its own tab token (stale-work exempt).
--
-- on_change(target, snapshot, doc, cb) answers, for the snapshot's file:
--   * diff: from the target's merge base to the buffer's lines, unsaved edits included (zero context
--     lines, as git's -U0). The merge-base content is the one git read, through objects:reads (FR-074);
--     it never changes for a merge base, so each (merge base, path) is read once and later changes of
--     that file read nothing. Changes made while the read is out share it and are answered in the order
--     they were made. A path the merge base lacks is added ("A"): the merge base's `show` fails and the
--     working tree's `git diff <merge base> -- <path>` reports it added; any other failed read is answered
--     as its error. The diff names the snapshot's path only: a file renamed since the merge base is
--     answered as added, as git answers a one-path diff.
--   * changes: the live worktree lines notes of that file whose code moved, each a put_note at its new
--     range (snapshot and text unchanged), in note id order. The stored range is the note's place, so
--     the copy (`y`, notes.markdown) and the next placement read it; a note whose code was rewritten or
--     deleted gets no change and stays on its old range, outdated (FR-053), with its original code.
--
-- Where a note's code is now, through drift (AD-6):
--   1. When the content last seen for this file (per working tree and path) holds the note's code at
--      its range, that content's drift to the snapshot relocates it (notes.place): exact, even for code
--      repeated elsewhere in the file.
--   2. Otherwise (nothing seen yet: the first change since open or a restart; or Review has not applied
--      an earlier answer, so the document is behind), or when that drift says outdated: the note holds
--      at its range, or its code is found by the drift from the note's own code to the snapshot (its
--      lines kept, contiguous), or it is outdated. The answer depends only on what the document says
--      and the content, so it is the same however many answers Review dropped.
--
-- Viewed marks get no change. A mark names the blob the file was viewed at, and Review's file entry
-- the blob of the content now, so review_core.status_of already answers `changed` after an edit and
-- `viewed` once the content is back; a whole-file mark has no range to move.
--
-- Pure, for Review to call as a branch review opens (AS-069, FR-107), with no buffer edited yet:
--   diff(path, base, lines)        the diff on_change answers for those lines
--   relocations(doc, path, now)    the put_notes on_change answers with nothing seen of the file (rule 2)
--   place(n, now, first)           where a working-tree note stands on the content the tab has for its
--                                  file: its stored range is its place, so it stands there while that
--                                  content holds its code there, moved (↷) once that is not the range the
--                                  tab first placed it at, and is outdated once its code is gone from it

local drift = require("lookout.core.drift")
local need = require("lookout.core.object_need")
local notes = require("lookout.core.notes")
local result = require("lookout.core.result")

local M = {}

-- Pure: the diff ----------------------------------------------------------------------------------------

---Buffer lines as file content: a buffer always has a line, so an empty file is one empty line.
---@param lines string[]
---@return string[]
local function content(lines)
  return (#lines == 1 and lines[1] == "") and {} or lines
end

---@param before integer  the lines before the change on this side
---@param count integer
---@return integer  unified-diff numbering: the first changed line, or for none the line it follows
local function start(before, count)
  return count == 0 and before or before + 1
end

---The hunks from base to head, read from the drift's line translations: a base line the drift keeps
---(same or moved) is unchanged, and between two kept lines lies at most one change.
---@param base string[]
---@param head string[]
---@return lookout.PrHunk[]
local function hunks(base, head)
  local d = drift.compute(base, head)
  local found, last_old, last_new = {}, 0, 0
  ---The next kept pair: base line `old` is head line `new`.
  local function keep(old, new)
    local old_count, new_count = old - last_old - 1, new - last_new - 1
    if old_count > 0 or new_count > 0 then
      found[#found + 1] = {
        old_start = start(last_old, old_count),
        old_count = old_count,
        new_start = start(last_new, new_count),
        new_count = new_count,
        old_lines = vim.list_slice(base, last_old + 1, old - 1),
        new_lines = vim.list_slice(head, last_new + 1, new - 1),
      }
    end
    last_old, last_new = old, new
  end
  for n = 1, #base do
    local t = drift.translate_line(d, n)
    if t.kind == "same" or t.kind == "moved" then
      keep(n, t.line)
    end
  end
  keep(#base + 1, #head + 1) -- both ends are kept
  return found
end

---@param path lookout.RepoPath
---@param base string[]?  the file at the merge base; nil when the merge base lacks it
---@param lines string[]  the buffer's lines
---@return lookout.FileDiff
function M.diff(path, base, lines)
  return { path = path, status = base and "M" or "A", binary = false, hunks = hunks(base or {}, content(lines)) }
end

-- Pure: note relocation ------------------------------------------------------------------------------------

---Whether `lines` hold `code` at `range`.
---@param lines string[]
---@param range lookout.LineRange
---@param code string[]
---@return boolean
local function holds(lines, range, code)
  return range.last <= #lines and vim.deep_equal(vim.list_slice(lines, range.first, range.last), code)
end

---Where the note's code is in `lines`, found by the drift from the code itself: every line kept,
---contiguous. nil when it is not.
---@param code string[]
---@param lines string[]
---@return lookout.LineRange?
local function find(code, lines)
  local t = drift.translate_range(drift.compute(code, lines), { first = 1, last = #code })
  return (t.kind == "same" or t.kind == "moved") and t.range or nil
end

---Where a lines note's code is in `now`; nil when it is outdated.
---@param n lookout.LinesNote
---@param seen string[]?  the content last seen for the file
---@param now string[]
---@return lookout.LineRange?
local function placed_range(n, seen, now)
  if seen and holds(seen, n.range, n.snapshot) then
    local relocation = notes.place(n, { kind = "drift", drift = drift.compute(seen, now) }).relocation
    if relocation.kind ~= "outdated" then
      return relocation.range
    end
  end
  if holds(now, n.range, n.snapshot) then
    return n.range
  end
  return find(n.snapshot, now)
end

---A put_note for each live worktree lines note of `path` whose code moved, in note id order.
---@param doc lookout.ReviewDoc
---@param path lookout.RepoPath
---@param seen string[]?
---@param now string[]
---@return lookout.DocChange[]
local function relocations(doc, path, seen, now)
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

---A put_note for each live worktree lines note of `path` whose code moved in `now`, nothing of the file
---seen before (a review opening), in note id order.
---@param doc lookout.ReviewDoc
---@param path lookout.RepoPath
---@param now string[]
---@return lookout.DocChange[]
function M.relocations(doc, path, now)
  return relocations(doc, path, nil, now)
end

---Where a working-tree note stands on `now`, the content the tab has for its file (nil: none, so it
---stands at its range). A lines note stands at its stored range while `now` holds its code there:
---anchored at `first`, the range the tab first placed it at, else moved there (drifted, ↷). Once its code
---is gone from its range it is outdated, quoting the code it was written on (FR-053).
---@param n lookout.Note  rev worktree
---@param now string[]?
---@param first lookout.LineRange?  nil for a file note
---@return lookout.PlacedNote
function M.place(n, now, first)
  if n.kind == "file" then
    return notes.place(n, { kind = "head" })
  elseif now and not holds(now, n.range, n.snapshot) then
    return { kind = "lines", note = n, relocation = { kind = "outdated" } }
  end
  local kind = vim.deep_equal(n.range, first) and "anchored" or "drifted"
  return { kind = "lines", note = n, relocation = { kind = kind, range = { first = n.range.first, last = n.range.last } } }
end

-- Shell -------------------------------------------------------------------------------------------------------

---@alias lookout.branch_review.Base
---| { kind: "loaded", lines: string[]? }                                   -- nil: the merge base lacks the path
---| { kind: "reading", waiting: fun(r: lookout.Result<string[]?>)[] }

---@param objects lookout.ObjectStore
---@return lookout.BranchReview
function M.new(objects)
  local branch = {}
  local bases = {} ---@type table<string, lookout.branch_review.Base>  "<merge base>\0<path>"
  local seen = {} ---@type table<string, string[]>                      "<root>\0<path>" -> lines

  ---The file at the merge base (nil: absent there), read through the ObjectStore.
  ---@param merge_base lookout.Sha
  ---@param path lookout.RepoPath
  ---@param cb fun(r: lookout.Result<string[]?>)
  local function read_base(merge_base, path, cb)
    local oids = need.oids({ merge_base })
    if not oids.ok then
      return cb(oids)
    end
    local reads = objects:reads(oids.value)
    reads.show(merge_base, path, function(shown)
      if shown.ok or shown.error.kind ~= "local_failed" then
        return cb(shown)
      end
      reads.diff(merge_base, nil, { path }, 0, function(diffed)
        for _, d in ipairs(diffed.ok and diffed.value or {}) do
          if d.path == path and d.status == "A" then
            return cb(result.ok(nil))
          end
        end
        cb(shown)
      end)
    end)
  end

  ---read_base once per (merge base, path): joined while out, kept once read, forgotten on failure.
  ---@param merge_base lookout.Sha
  ---@param path lookout.RepoPath
  ---@param cb fun(r: lookout.Result<string[]?>)
  local function base_of(merge_base, path, cb)
    local key = merge_base .. "\0" .. path
    local known = bases[key]
    if known and known.kind == "loaded" then
      return cb(result.ok(known.lines))
    elseif known then
      known.waiting[#known.waiting + 1] = cb
      return
    end
    local reading = { kind = "reading", waiting = { cb } }
    bases[key] = reading
    read_base(merge_base, path, function(r)
      bases[key] = r.ok and { kind = "loaded", lines = r.value } or nil
      for _, waiting in ipairs(reading.waiting) do
        waiting(r)
      end
    end)
  end

  function branch:on_change(target, snapshot, doc, cb)
    assert(target.kind == "branch", "branch_review.on_change needs a branch review's target")
    local path = assert(snapshot.path, "branch_review.on_change needs a buffer with a repository path")
    local now = vim.list_slice(snapshot.lines)
    local key = target.root .. "\0" .. path
    local changes = relocations(doc, path, seen[key], now)
    seen[key] = now
    base_of(target.merge_base, path, function(base)
      if not base.ok then
        return cb(base)
      end
      cb(result.ok({ diff = M.diff(path, base.value, now), changes = changes }))
    end)
  end

  return branch
end

return M
