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
--
-- `translate` draws such a render on another version of the head: a checked-out PR's real file, which local
-- commits and unsaved edits may have moved on from the PR's head. Every mark goes with its line through
-- drift; one on a line that version changed or deleted is dropped, since it no longer says anything true
-- about the text there. `line_map` is where the lines of one version are in the other, wherever its text went:
-- where the pane puts its cursor (`line_in`, for one line) and a thread's or draft's sign, which K finds again,
-- where gF opens the working tree's file, and which line of the version gx names.
--
-- `base_hunks` and `base_folds` are the same hunks and folds in the base's own lines, for a split's base window.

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

---`render`, made over `from`, as it is drawn on `to`, and the changes it still shows: where each starts now
---and the line of `from` that is.
---  * added lines and words go with their line, or are dropped with it;
---  * deleted lines go with the line they show above (a deletion ending the file: with the last line, below
---    it), or are dropped with it;
---  * a change starts at the first of its added lines `to` still has, or where its deletion shows; one with
---    neither is no stop;
---  * a fold keeps the lines `to` still has, broken where `to` changed or inserted some, so what `to` did
---    there stays open.
---@param render lookout.InlineRender
---@param from string[]
---@param to string[]
---@return lookout.InlineRender
---@return lookout.PaneStop[]   ascending
function M.translate(render, from, to)
  if vim.deep_equal(from, to) then
    return render, vim.tbl_map(function(line)
      return { line = line, version = line }
    end, render.hunks)
  end
  local d = drift.compute(from, to)
  ---@param line integer
  ---@return integer?   nil: `to` changed or deleted the line
  local function kept(line)
    if #from == 0 then
      return 1 -- no line to go with: a deletion of the whole file shows at the top
    end
    local t = drift.translate_line(d, line)
    return (t.kind == "same" or t.kind == "moved") and t.line or nil
  end

  local out = { virt_lines = {}, added = {}, words = {}, folds = {}, hunks = {} }
  for _, v in ipairs(render.virt_lines) do
    local below = #from > 0 and v.above > #from
    local line = kept(below and #from or v.above)
    if line then
      out.virt_lines[#out.virt_lines + 1] = { above = below and line + 1 or line, lines = v.lines }
    end
  end
  local added = {}
  for _, line in ipairs(render.added) do
    added[line] = true
    out.added[#out.added + 1] = kept(line)
  end
  for _, w in ipairs(render.words) do
    local line = kept(w.line)
    if line then
      out.words[#out.words + 1] = { line = line, col = w.col, end_col = w.end_col }
    end
  end
  for _, f in ipairs(render.folds) do
    local run ---@type lookout.LineRange?
    for l = f.first, f.last do
      local line = kept(l)
      if line and run and line == run.last + 1 then
        run.last = line
      elseif line then
        run = { first = line, last = line }
        out.folds[#out.folds + 1] = run
      end
    end
  end
  local stops = {}
  for _, hunk in ipairs(render.hunks) do
    local version = hunk
    local line = kept(version)
    while not line and added[version] and added[version + 1] do
      version = version + 1
      line = kept(version)
    end
    if line then
      out.hunks[#out.hunks + 1] = line
      stops[#stops + 1] = { line = line, version = version }
    end
  end
  return out, stops
end

---Where a line of `from` is in `to`, or was when `to` no longer has it; a line past the end of `from` is its
---last. The first line when `from` is the empty file. Never takes a later line to an earlier place.
---@param from string[]
---@param to string[]
---@return fun(line: integer): integer
function M.line_map(from, to)
  if #from == 0 then
    return function()
      return 1
    end
  end
  local d = vim.deep_equal(from, to) and drift.identity(#from) or drift.compute(from, to)
  return function(line)
    return math.max(1, drift.translate_line(d, math.max(1, math.min(line, #from))).line)
  end
end

---line_map for one line.
---@param from string[]
---@param to string[]
---@param line integer
---@return integer
function M.line_in(from, to, line)
  return M.line_map(from, to)(line)
end

---The changes of `render`, top down: the head line each starts at (its first added line, or the line its
---deleted lines show above) and how many base lines more than head lines it has. A head line is in the base at
---itself plus the `shift` of every change above it.
---@param render lookout.InlineRender
---@return { at: integer, shift: integer }[]
local function changes_of(render)
  local size = {} -- head line a change starts at -> { deleted, added }
  local function change(at)
    size[at] = size[at] or { deleted = 0, added = 0 }
    return size[at]
  end
  for _, v in ipairs(render.virt_lines) do
    change(v.above).deleted = #v.lines
  end
  local run, prev -- a change's added lines are one run of consecutive lines
  for _, line in ipairs(render.added) do
    run = line == (prev or -1) + 1 and run or line
    change(run).added = change(run).added + 1
    prev = line
  end
  local starts = vim.tbl_keys(size)
  table.sort(starts)
  return vim.tbl_map(function(at)
    return { at = at, shift = size[at].deleted - size[at].added }
  end, starts)
end

---The base lines ]c / [c land on in the split's base window, strictly ascending, one per base side of a
---change in `render`: its first deleted base line, or for an insertion the base line after it, clamped to
---1 .. max(1, `base_count`); changes whose sides clamp to one line (an insertion ending the file after a
---change on the base's last line) share one stop.
---@param render lookout.InlineRender
---@param base_count integer
---@return integer[]
function M.base_hunks(render, base_count)
  local hunks, shift = {}, 0
  for _, c in ipairs(changes_of(render)) do
    local line = math.max(1, math.min(c.at + shift, base_count))
    if line ~= hunks[#hunks] then
      hunks[#hunks + 1] = line
    end
    shift = shift + c.shift
  end
  return hunks
end

---The base's lines of each of `render`'s folds, in order: both windows of a split fold the same code, so they
---stay level.
---@param render lookout.InlineRender
---@return lookout.LineRange[]
function M.base_folds(render)
  local changes, next_change, shift = changes_of(render), 1, 0
  return vim.tbl_map(function(f)
    while changes[next_change] and changes[next_change].at <= f.first do
      shift = shift + changes[next_change].shift
      next_change = next_change + 1
    end
    return { first = f.first + shift, last = f.last + shift }
  end, render.folds)
end

return M
