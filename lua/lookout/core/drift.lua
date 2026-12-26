-- core/drift: the single line-translation primitive (AD-6, FR-053, SC-001). Pure.
--
-- A drift is a line-index diff of two line lists (histogram). Every line translation in lookout goes
-- through translate_range / translate_line: overlay mapping, draft and note relocation,
-- gF, branch-review relocation. Every derivation of hunks from two versions of lines reads the drift's
-- changes (core/hunks.from_lines, core/inline). This is the only module that calls Neovim's diff
-- function (vim.text.diff, or vim.diff on Neovim 0.10; tests/matrix/drift_translation_spec.lua holds
-- it to that).

local M = {}

---One change: old lines old_before+1 .. old_before+old_count became new lines
---new_before+1 .. new_before+new_count. Either count may be 0; both are 0 only in a scar, which
---compose leaves where one drift inserted lines that the next removed again.
---@class lookout.drift.Hunk
---@field old_before integer
---@field old_count integer
---@field new_before integer
---@field new_count integer

---lookout.Drift's private part: its hunks in order, with at least one unchanged line between two.
---@class lookout.drift.Repr : lookout.Drift
---@field hunks lookout.drift.Hunk[]

---A changed stretch of a line: 0-based byte columns, end exclusive (extmark `col` / `end_col`).
---@class lookout.drift.Span
---@field col integer
---@field end_col integer

---The changed words of a line pair, each side in order.
---@class lookout.drift.WordSpans
---@field old lookout.drift.Span[]
---@field new lookout.drift.Span[]

---@param lines string[]
---@return string text  one "\n"-terminated line each; a line's own "\n" (a NUL in buffer lines) becomes
---"\0" so it cannot split the line in two
local function as_text(lines)
  local escaped = {}
  for i, line in ipairs(lines) do
    escaped[i] = line:gsub("\n", "\0") .. "\n"
  end
  return table.concat(escaped)
end

---@param old string[]
---@param new string[]
---@return lookout.drift.Repr
function M.compute(old, new)
  local diff = vim.text and vim.text.diff or vim.diff -- looked up per call: vim.text.diff is 0.11+
  local found = diff(as_text(old), as_text(new), { result_type = "indices", algorithm = "histogram" })
  local hunks = {}
  -- an index names the first changed line, or for a count of 0 the line the change follows
  for i, h in ipairs(found) do
    local old_start, old_count, new_start, new_count = h[1], h[2], h[3], h[4]
    hunks[i] = {
      old_before = old_count == 0 and old_start or old_start - 1,
      old_count = old_count,
      new_before = new_count == 0 and new_start or new_start - 1,
      new_count = new_count,
    }
  end
  return { old_len = #old, new_len = #new, hunks = hunks }
end

---@param n integer
---@return lookout.drift.Repr
function M.identity(n)
  assert(n >= 0, "identity needs a line count >= 0")
  return { old_len = n, new_len = n, hunks = {} }
end

---The unchanged lines of a drift, both ways round.
---@param d lookout.drift.Repr
---@return table<integer, integer> new_of  old line -> new line
---@return table<integer, integer> old_of  new line -> old line
local function kept(d)
  local new_of, old_of, i, j = {}, {}, 0, 0
  local function keep_until(old_line)
    while i < old_line do
      i, j = i + 1, j + 1
      new_of[i], old_of[j] = j, i
    end
  end
  for _, h in ipairs(d.hunks) do
    keep_until(h.old_before)
    i, j = i + h.old_count, j + h.new_count
  end
  keep_until(d.old_len)
  return new_of, old_of
end

---a then b combined (a.new_len == b.old_len). An old line survives only when it survives a and its
---image survives b; any change of a or b between two surviving lines leaves a hunk there, a scar when
---both sides of it are empty. So translating through compose(a, b) equals translating through a,
---then through b.
---@param a lookout.drift.Repr
---@param b lookout.drift.Repr
---@return lookout.drift.Repr
function M.compose(a, b)
  assert(a.new_len == b.old_len, "compose needs a.new_len == b.old_len")
  local mid = a.new_len
  local _, x_of = kept(a) -- middle line -> a's old line
  local z_of = kept(b) -- middle line -> b's new line
  x_of[mid + 1], z_of[mid + 1] = a.old_len + 1, b.new_len + 1 -- both ends survive
  local cut = {} -- middle boundaries where a removed lines or b inserted some
  for _, h in ipairs(a.hunks) do
    if h.new_count == 0 then
      cut[h.new_before] = true
    end
  end
  for _, h in ipairs(b.hunks) do
    if h.old_count == 0 then
      cut[h.old_before] = true
    end
  end
  local hunks = {}
  local y0, x0, z0 = 0, 0, 0 -- the last surviving line, in each list
  for y = 1, mid + 1 do
    local x, z = x_of[y], z_of[y]
    if x and z then
      if y > y0 + 1 or cut[y0] then
        hunks[#hunks + 1] = { old_before = x0, old_count = x - x0 - 1, new_before = z0, new_count = z - z0 - 1 }
      end
      y0, x0, z0 = y, x, z
    end
  end
  return { old_len = a.old_len, new_len = b.new_len, hunks = hunks }
end

---Where the boundary below old line p (0 = above the first line) is on the new side. A boundary inside
---a hunk widens to the hunk's start for a range's start and to its end for a range's end; an insertion
---right at p lies outside the range either way.
---@param hunks lookout.drift.Hunk[]
---@param p integer
---@param is_end boolean
---@return integer
local function boundary(hunks, p, is_end)
  local shift = 0
  for _, h in ipairs(hunks) do
    local old_after = h.old_before + h.old_count
    if h.old_before < p and p < old_after then
      return is_end and h.new_before + h.new_count or h.new_before
    elseif old_after < p or (old_after == p and (h.old_count > 0 or not is_end)) then
      shift = shift + h.new_count - h.old_count
    else
      break
    end
  end
  return p + shift
end

---Whether a hunk removes one of r's lines or sits between two of them.
---@param hunks lookout.drift.Hunk[]
---@param r lookout.LineRange
---@return boolean
local function touches(hunks, r)
  for _, h in ipairs(hunks) do
    if h.old_before < r.last and h.old_before + h.old_count >= r.first then
      return true
    end
  end
  return false
end

---@param d lookout.drift.Repr
---@param r lookout.LineRange  within d's old lines
---@return lookout.Translation
function M.translate_range(d, r)
  assert(1 <= r.first and r.first <= r.last and r.last <= d.old_len, "range outside the drift's old lines")
  local start, stop = boundary(d.hunks, r.first - 1, false), boundary(d.hunks, r.last, true)
  if not touches(d.hunks, r) then
    return { kind = start == r.first - 1 and "same" or "moved", range = { first = start + 1, last = stop } }
  elseif stop > start then
    return { kind = "changed", range = { first = start + 1, last = stop } }
  end
  return { kind = "gone", near = start }
end

---@param d lookout.drift.Repr
---@param n integer  within d's old lines
---@return lookout.LineTranslation
function M.translate_line(d, n)
  local t = M.translate_range(d, { first = n, last = n })
  return { kind = t.kind, line = t.near or t.range.first }
end

---The drift's changes in order, scars left out: its hunks, which already hold at least one unchanged
---line between two, so leaving a scar out joins no neighbours. Fresh tables, so the drift stays opaque.
---@param d lookout.drift.Repr
---@return lookout.drift.Change[]
function M.changes(d)
  local out = {}
  for _, h in ipairs(d.hunks) do
    if h.old_count > 0 or h.new_count > 0 then
      out[#out + 1] = { old_before = h.old_before, old_count = h.old_count, new_before = h.new_before, new_count = h.new_count }
    end
  end
  return out
end

---A line split into words (letters, digits, `_` and any non-ASCII byte, so a multibyte character stays
---whole), whitespace runs and single other characters.
---@param line string
---@return string[] words
---@return integer[] cols  0-based byte column of each word
local function words(line)
  local found, cols, at = {}, {}, 1
  while at <= #line do
    local word = line:match("^[%w_\128-\255]+", at) or line:match("^%s+", at) or line:sub(at, at)
    found[#found + 1], cols[#cols + 1] = word, at - 1
    at = at + #word
  end
  return found, cols
end

---The changed words of a line pair, merged where they touch.
---@param old_line string
---@param new_line string
---@return lookout.drift.WordSpans
function M.word_spans(old_line, new_line)
  local old_words, old_cols = words(old_line)
  local new_words, new_cols = words(new_line)
  local spans = { old = {}, new = {} }
  local function add(side, list, cols, before, count)
    if count > 0 then
      side[#side + 1] = { col = cols[before + 1], end_col = cols[before + count] + #list[before + count] }
    end
  end
  for _, h in ipairs(M.compute(old_words, new_words).hunks) do
    add(spans.old, old_words, old_cols, h.old_before, h.old_count)
    add(spans.new, new_words, new_cols, h.new_before, h.new_count)
  end
  return spans
end

return M
