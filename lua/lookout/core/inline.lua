-- core/inline: a head file drawn over itself, the review tab's inline pane (FR-033, AS-025). Pure.
--
-- The buffer holds exactly the head's lines; what the base had instead comes from the drift's changes
-- (AD-6, drift.changes):
--   * virt_lines: each change's deleted base lines, shown above head line `above`. `above` runs from 1 to
--     #head + 1, where #head + 1 means below the last line (a deletion that ends the file).
--   * added: every head line a change brought in, ascending.
--   * words: a change's base and head lines are paired in order (its k-th head line with its k-th base
--     line, as Vim's diff mode pairs them); each paired head line gets its changed words.
--   * folds: the maximal runs of head lines farther than CONTEXT lines from every change. A change
--     occupies its added lines, or for a pure deletion the boundary between the two head lines around
--     it. An unchanged file folds whole.
--   * hunks: the lines ]c / [c land on, strictly ascending: each change's first added line, else the
--     line its deletion shows on (the line after it, or the last line when it ends the file; line 1 of
--     an empty head). A deletion ending the file can show on the line a deletion above it starts on;
--     the two then share that one hunk.

local drift = require("lookout.core.drift")

local M = {}

---Unchanged lines kept open on each side of a change.
local CONTEXT = 3

---@param base string[]
---@param head string[]
---@return lookout.InlineRender
function M.render(base, head)
  local r = { virt_lines = {}, added = {}, words = {}, folds = {}, hunks = {} }
  local open_until = 0 -- the last head line kept open so far
  for _, c in ipairs(drift.changes(drift.compute(base, head))) do
    if c.old_count > 0 then
      r.virt_lines[#r.virt_lines + 1] =
        { above = c.new_before + 1, lines = vim.list_slice(base, c.old_before + 1, c.old_before + c.old_count) }
    end
    for k = 1, c.new_count do
      local line = c.new_before + k
      r.added[#r.added + 1] = line
      if k <= c.old_count then
        for _, s in ipairs(drift.word_spans(base[c.old_before + k], head[line]).new) do
          r.words[#r.words + 1] = { line = line, col = s.col, end_col = s.end_col }
        end
      end
    end
    local start = math.max(1, math.min(c.new_before + 1, #head))
    if start ~= r.hunks[#r.hunks] then
      r.hunks[#r.hunks + 1] = start
    end
    local open_from = c.new_before + 1 - CONTEXT
    if open_from > open_until + 1 then
      r.folds[#r.folds + 1] = { first = open_until + 1, last = open_from - 1 }
    end
    open_until = c.new_before + c.new_count + CONTEXT
  end
  if #head > open_until then
    r.folds[#r.folds + 1] = { first = open_until + 1, last = #head }
  end
  return r
end

return M
