-- core/anchor: the lines a draft, note or viewed mark is attached to, and where they are after a drift
-- (FR-053, AD-6). Pure. Relocation goes through drift.translate_range and is never stored: an anchor
-- with any changed or deleted line is outdated, never re-placed on different code.

local drift = require("lookout.core.drift")

local M = {}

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
  return kind and { kind = kind, range = t.range } or { kind = "outdated" }
end

return M
