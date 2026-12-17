-- core/mapping: where a PR hunk's old lines are in the buffer (FR-002, AD-6). Pure.
--
-- The drift runs from the merge base (old side) to the buffer (new side); every translation goes
-- through drift.translate_range. same/moved → exact, changed/gone → nearby, a pure addition → insert.

local drift = require("lookout.core.drift")

local M = {}

---What each translation with a range makes of a hunk; gone has no range.
local MAPPED = { same = "exact", moved = "exact", changed = "nearby" }

---@param h lookout.PrHunk
---@param d lookout.Drift  merge base → buffer; d.new_len >= 1
---@return lookout.Mapping
function M.map_hunk(h, d)
  assert(d.new_len >= 1, "map_hunk needs a drift onto a buffer of at least one line")
  local first, last = h.old_start, h.old_start + h.old_count - 1
  assert(
    h.old_count == 0 and 0 <= first and first <= d.old_len or h.old_count > 0 and 1 <= first and last <= d.old_len,
    "map_hunk needs the hunk's old lines within the drift's old side"
  )
  if h.old_count == 0 then
    if first == 0 then
      return { kind = "insert", after = 0 }
    end
    -- the addition follows line `first`, or whatever replaced it, or the line a deletion of it followed
    local t = drift.translate_range(d, { first = first, last = first })
    return { kind = "insert", after = t.range and t.range.last or t.near }
  end
  local t = drift.translate_range(d, { first = first, last = last })
  if t.range then
    return { kind = MAPPED[t.kind], range = t.range }
  end
  local line = math.max(t.near, 1) -- deleted at the top: the buffer's first line
  return { kind = "nearby", range = { first = line, last = line } }
end

return M
