-- core/hunks: git's unified diff (-U0 or -U3) → lookout.FileDiff[] (AD-6), and the one derivation of
-- hunks from two versions of lines (from_lines, AD-4 / FR-011). Pure and total.
--
-- from_lines(base, head) numbers its hunks as git -U0 does, on drift.changes: no context lines, each
-- side holding exactly its changed lines. Every hunk derivation in lookout is this one (the branch
-- review's live diff, the overlay's peek), or reads drift.changes as it does (the inline view);
-- tests/matrix/drift_translation_spec.lua holds it to that.
--
-- Input is `git diff` output with git's default `a/` and `b/` prefixes (gitcmd builds the argv).
-- Text before the first `diff --git` line is ignored. Each line ends at LF; a CR right before the LF
-- belongs to a CRLF line ending, so a CRLF file's lines arrive without it, as a `dos` buffer shows them.
--
-- A file's path is its `rename to`/`copy to` path, else its `+++` path, else its `---` path, else the
-- path its `diff --git` line names (a binary, empty or mode-only change); an empty path names none and
-- the next one is taken. `old_path` is set only for a rename or a copy. A binary file has no hunks.
-- Each hunk side holds exactly its counted lines in file order, context included
-- (`#old_lines == old_count`); a hunk the text cuts short keeps the lines it has, and its counts are
-- theirs. `parse` reports in its second answer everything it read but could not show, so the shell can
-- log what the review is missing instead of showing a smaller PR silently: a `diff --git` section that
-- names no path (it yields no FileDiff), and inside a named section a hunk cut short, an `@@` line that
-- is no hunk header (skipped), and a line after a hunk's counted lines that no hunk holds.

local content = require("lookout.core.content")
local drift = require("lookout.core.drift")
local text = require("lookout.core.text")

local M = {}

---A `diff --git` section `parse` could not turn into a FileDiff.
---@class lookout.hunks.DroppedSection
---@field section integer  which `diff --git` section of the diff, counted from 1
---@field header string    its `diff --git` line, sanitized to one line
---@field reason "names no path"

---A line of a named section `parse` could not show in full: the FileDiff is kept without it.
---@class lookout.hunks.DroppedLine
---@field section integer  which `diff --git` section of the diff, counted from 1
---@field header string    its `diff --git` line, sanitized to one line
---@field reason lookout.hunks.LostReason
---@field line integer     the diff's line number, counted from 1, of the `@@` line (outside any hunk,
---of the line itself). Never the line's text: that is the PR's source, which no log holds (AD-8, AD-12).

---@alias lookout.hunks.LostReason "hunk cut short"|"unreadable hunk header"|"line outside any hunk"

---What `parse` read but could not show, for the shell to log.
---@alias lookout.hunks.Dropped lookout.hunks.DroppedSection|lookout.hunks.DroppedLine

local ESCAPES = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v" }

---Reads git's C-quoted string that opens at `s[i] == '"'`.
---@param s string
---@param i integer
---@return string? text  unquoted; nil when the quote never closes
---@return integer? after  the index after the closing quote
local function read_quoted(s, i)
  local out, j = {}, i + 1
  while j <= #s do
    local c = s:sub(j, j)
    if c == '"' then
      return table.concat(out), j + 1
    elseif c == "\\" then
      local octal = s:match("^[0-3][0-7][0-7]", j + 1)
      if octal then
        out[#out + 1] = string.char(tonumber(octal, 8))
        j = j + 4
      else
        local e = s:sub(j + 1, j + 1)
        out[#out + 1] = ESCAPES[e] or e
        j = j + 2
      end
    else
      out[#out + 1] = c
      j = j + 1
    end
  end
  return nil
end

---A path as git prints it: C-quoted when it holds a control, `"`, `\` or non-ASCII byte.
---@param s string
---@return string
local function unquote(s)
  if s:sub(1, 1) == '"' then
    local text, after = read_quoted(s, 1)
    if text and after == #s + 1 then
      return text
    end
  end
  return s
end

---@param path string
---@param prefix string
---@return string
local function strip_prefix(path, prefix)
  return path:sub(1, #prefix) == prefix and path:sub(#prefix + 1) or path
end

---The path a `---`/`+++` line names; nil for /dev/null. git ends a path holding a space with a tab.
---@param rest string  the line after `--- ` or `+++ `
---@param prefix "a/"|"b/"
---@return string?
local function marker_path(rest, prefix)
  local raw = unquote((rest:gsub("\t$", "")))
  return raw ~= "/dev/null" and strip_prefix(raw, prefix) or nil
end

---The path a `diff --git` line names. When its first token is quoted, the b side after it, unquoted
---and with `b/` stripped; the a side is not compared. Otherwise only one unquoted path twice
---(`a/P b/P`, split at its middle, so P may hold spaces) names one: P. A rename's sides differ; its
---`rename to` line names it instead.
---@param rest string  the line after `diff --git `
---@return string?
local function header_path(rest)
  if rest:sub(1, 1) == '"' then
    local _, after = read_quoted(rest, 1)
    return after and rest:sub(after, after) == " " and strip_prefix(unquote(rest:sub(after + 1)), "b/") or nil
  end
  local half = (#rest - 1) / 2
  local a, b = rest:sub(1, half), rest:sub(half + 2)
  local symmetric = half % 1 == 0 and rest:sub(half + 1, half + 1) == " " and a:sub(1, 2) == "a/" and b:sub(1, 2) == "b/"
  return symmetric and a:sub(3) == b:sub(3) and b:sub(3) or nil
end

---@class lookout.hunks.Facts  what a section's extended header lines say, before its first hunk
---@field status "A"|"M"|"D"|"R"|"C"
---@field old_path string?  rename from / copy from
---@field to string?  rename to / copy to
---@field minus string?  the --- path
---@field plus string?  the +++ path

---Extended header lines, by prefix. Lines no entry matches (`index`, modes, similarity) say nothing.
---@type { prefix: string, apply: fun(facts: lookout.hunks.Facts, rest: string) }[]
local HEADER_LINES = {
  { prefix = "rename from ", apply = function(f, rest) f.status, f.old_path = "R", unquote(rest) end },
  { prefix = "rename to ", apply = function(f, rest) f.status, f.to = "R", unquote(rest) end },
  { prefix = "copy from ", apply = function(f, rest) f.status, f.old_path = "C", unquote(rest) end },
  { prefix = "copy to ", apply = function(f, rest) f.status, f.to = "C", unquote(rest) end },
  { prefix = "new file mode ", apply = function(f) f.status = "A" end },
  { prefix = "deleted file mode ", apply = function(f) f.status = "D" end },
  { prefix = "--- ", apply = function(f, rest) f.minus = marker_path(rest, "a/") end },
  { prefix = "+++ ", apply = function(f, rest) f.plus = marker_path(rest, "b/") end },
}

---@param line string
---@return boolean
local function is_binary_marker(line)
  return line:sub(1, 13) == "Binary files " or line == "GIT binary patch"
end

---@param count string  a hunk header count; git omits it when it is 1
---@return integer
local function count_of(count)
  return count == "" and 1 or tonumber(count) --[[@as integer]]
end

---Reads the hunk whose `@@` header is `lines[i]`: body lines until both sides hold their counted
---lines, a line that is no body line, or `last`; then the no-newline-at-EOF markers after it.
---@param lines string[]
---@param i integer
---@param last integer
---@return lookout.PrHunk? hunk  nil when `lines[i]` is no hunk header
---@return integer next  the index after the hunk
---@return boolean cut  the hunk holds fewer lines than its header counts
local function read_hunk(lines, i, last)
  local old_start, old_count, new_start, new_count = lines[i]:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
  if not old_start then
    return nil, i + 1, false
  end
  local want_old, want_new = count_of(old_count), count_of(new_count)
  local old_lines, new_lines = {}, {}
  local j = i + 1
  while j <= last and (#old_lines < want_old or #new_lines < want_new) do
    local line = lines[j]
    local kind, body = line:sub(1, 1), line:sub(2)
    if kind == " " or line == "" then -- "" is blank context under diff.suppressBlankEmpty
      old_lines[#old_lines + 1], new_lines[#new_lines + 1] = body, body
    elseif kind == "-" then
      old_lines[#old_lines + 1] = body
    elseif kind == "+" then
      new_lines[#new_lines + 1] = body
    elseif kind ~= "\\" then -- "\ No newline at end of file" ends the line before it; it is no line
      break
    end
    j = j + 1
  end
  local cut = #old_lines < want_old or #new_lines < want_new
  while j <= last and lines[j]:sub(1, 1) == "\\" do
    j = j + 1
  end
  return {
    old_start = tonumber(old_start) --[[@as integer]],
    old_count = #old_lines,
    new_start = tonumber(new_start) --[[@as integer]],
    new_count = #new_lines,
    old_lines = old_lines,
    new_lines = new_lines,
  },
    j,
    cut
end

---The first candidate path that names a file: an empty one names none.
---@param ... string?
---@return string?
local function first_named(...)
  for i = 1, select("#", ...) do
    local path = select(i, ...)
    if path and path ~= "" then
      return path
    end
  end
  return nil
end

---A line of a section the FileDiff does not show in full, before the section is known to name a path.
---@class lookout.hunks.Lost
---@field reason lookout.hunks.LostReason
---@field line integer  the diff's line number

---Parses the section `lines[first..last]`, whose first line is its `diff --git` line.
---@param lines string[]
---@param first integer
---@param last integer
---@return lookout.FileDiff?  nil when the section names no path
---@return lookout.hunks.Lost[] lost  in the section's order
local function parse_file(lines, first, last)
  local facts = { status = "M" } ---@type lookout.hunks.Facts
  local binary, file_hunks, lost = false, {}, {} ---@type boolean, lookout.PrHunk[], lookout.hunks.Lost[]
  local seen_hunk = false -- an `@@` line was read: later lines are hunks or lost, never header
  local i = first + 1
  while i <= last do
    local line = lines[i]
    if line:sub(1, 3) == "@@ " then
      seen_hunk = true
      local hunk, next_i, cut = read_hunk(lines, i, last)
      if not hunk then
        lost[#lost + 1] = { reason = "unreadable hunk header", line = i }
      else
        file_hunks[#file_hunks + 1] = hunk
        if cut then
          lost[#lost + 1] = { reason = "hunk cut short", line = i }
        end
      end
      i = next_i
    elseif is_binary_marker(line) then
      binary = true -- the rest of the section is patch data
      break
    else
      if not seen_hunk then
        for _, h in ipairs(HEADER_LINES) do
          if line:sub(1, #h.prefix) == h.prefix then
            h.apply(facts, line:sub(#h.prefix + 1))
            break
          end
        end
      else
        lost[#lost + 1] = { reason = "line outside any hunk", line = i }
      end
      i = i + 1
    end
  end
  local path = first_named(facts.to, facts.plus, facts.minus, header_path(lines[first]:sub(12)))
  if not path then
    return nil, lost
  end
  local moved = facts.status == "R" or facts.status == "C"
  return { path = path, old_path = moved and facts.old_path or nil, status = facts.status, binary = binary, hunks = file_hunks },
    lost
end

---@param text string
---@return string[]  each line without its LF or CRLF ending
local function split_lines(text)
  local lines, from = {}, 1
  while from <= #text do
    local nl = text:find("\n", from, true) or #text + 1
    lines[#lines + 1] = (text:sub(from, nl - 1):gsub("\r$", ""))
    from = nl + 1
  end
  return lines
end

---git's unified diff (-U0 or -U3, renames and copies detected or not) → one FileDiff per file, in
---the diff's order, and what it could not show. Total: any text parses.
---@param diff_text string
---@return lookout.FileDiff[] files
---@return lookout.hunks.Dropped[] dropped  in the diff's order; empty when every section named its
---file and every hunk held its counted lines
function M.parse(diff_text)
  local lines = split_lines(diff_text)
  local starts = {} ---@type integer[]
  for i, line in ipairs(lines) do
    if line:sub(1, 11) == "diff --git " then
      starts[#starts + 1] = i
    end
  end
  local files, dropped = {}, {} ---@type lookout.FileDiff[], lookout.hunks.Dropped[]
  for k, first in ipairs(starts) do
    local file, lost = parse_file(lines, first, (starts[k + 1] or #lines + 1) - 1)
    local header = text.single_line(text.sanitize(lines[first]))
    if file then
      files[#files + 1] = file
      for _, l in ipairs(lost) do
        dropped[#dropped + 1] = { section = k, header = header, reason = l.reason, line = l.line }
      end
    else -- the whole section is missing: its lines are not reported one by one
      dropped[#dropped + 1] = { section = k, header = header, reason = "names no path" }
    end
  end
  return files, dropped
end

---@param before integer  the lines before the change on this side
---@param count integer
---@return integer  -U0 numbering: the first changed line, or for none the line the change follows
local function start(before, count)
  return count == 0 and before or before + 1
end

---The hunks from `base` to `head`, -U0: one per change drift.changes reports, in order.
---@param base string[]
---@param head string[]
---@return lookout.PrHunk[]
function M.from_lines(base, head)
  return vim.tbl_map(function(c)
    return {
      old_start = start(c.old_before, c.old_count),
      old_count = c.old_count,
      new_start = start(c.new_before, c.new_count),
      new_count = c.new_count,
      old_lines = vim.list_slice(base, c.old_before + 1, c.old_before + c.old_count),
      new_lines = vim.list_slice(head, c.new_before + 1, c.new_before + c.new_count),
    }
  end, drift.changes(drift.compute(base, head)))
end

---A working-tree file's live diff: from the merge base to the lines a buffer holds (AS-069).
---@param path lookout.RepoPath
---@param base string[]?  the file at the merge base; nil when the merge base lacks it: the file is added
---@param lines string[]  the buffer's lines
---@return lookout.FileDiff
function M.buffer_diff(path, base, lines)
  return { path = path, status = base and "M" or "A", binary = false, hunks = M.from_lines(base or {}, content.of_buffer(lines, base)) }
end

return M
