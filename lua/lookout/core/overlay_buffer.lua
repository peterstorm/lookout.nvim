-- core/overlay_buffer: one buffer's overlay of the open PRs changing its file (FR-001 to FR-011, AS-012 to AS-014,
-- SC-007). Pure. orchestrator/overlay reads the index, the hunks and the buffer, and draws what this answers.
--
--   candidates  the PRs to ask the HunkCache about. A PR's list may name the file, as its own path or the one it
--               renamed, or may hide it: a list with more files than it holds, or one renaming a file GitHub names
--               only by its new path, which may be the buffer's old path (AS-008). The PR whose branch is checked
--               out is left out (FR-006: the one `:Review` opens by default), and drafts unless asked for (FR-007).
--   load        the overlay of what the HunkCache answered, over the buffer's lines. A PR whose hunks failed keeps
--               those the last load of the same path had for it (SC-007), and is left out when there are none.
--   on_lines    the same overlay on the buffer's lines as they are now, by drift alone (FR-009).
--   knowledge   what finding no PR in the buffer means.
--   prs_at, peek, touching  the PRs marking a line, the peek's model and the picker's entries.

local actor = require("lookout.core.actor")
local drift = require("lookout.core.drift")
local hunks_core = require("lookout.core.hunks")
local mapping = require("lookout.core.mapping")
local overlay_core = require("lookout.core.overlay")
local result = require("lookout.core.result")
local target = require("lookout.core.target")
local time = require("lookout.core.time")
local urls = require("lookout.core.urls")

local M = {}

---No login: overlay_core.build matches no author by name, so "mine" comes from viewer_is_author alone.
local NO_LOGIN = ""

---A unified diff hunk header: old start and count, new start and count.
local HEADER = "@@ -%d,%d +%d,%d @@"

---A PR to ask the HunkCache about for one buffer's path, by how the PR's file list holds that path.
---@alias lookout.overlay_buffer.Candidate
---| { kind: "listed", pr: lookout.PrSummary, file: lookout.PrFile }      -- the list names it, as the file's path or the one it renamed: asked under file.path
---| { kind: "unlisted", pr: lookout.PrSummary, path: lookout.RepoPath } -- the list does not name it but may hide it (files_truncated, or a renamed file): asked under the buffer's path

---A candidate touching the buffer's file, with its hunks from the merge base.
---@class lookout.overlay_buffer.Source
---@field candidate lookout.overlay_buffer.Candidate
---@field hunks lookout.PrHunks

---A hunk placed in the buffer, with the PR hunk it came from.
---@class lookout.overlay_buffer.Placed : lookout.overlay.Hunk
---@field hunk lookout.PrHunk

---One loaded buffer: its file's sources, the lines they are mapped onto and what that drew.
---@class lookout.overlay_buffer.Loaded
---@field path lookout.RepoPath
---@field sources lookout.overlay_buffer.Source[]
---@field lines string[]
---@field touches { pr: lookout.PrSummary, hunks: lookout.overlay_buffer.Placed[] }[]  sources, placed
---@field overlay lookout.Overlay
---@field unread lookout.UnreadPr[]  the PRs whose hunks in the file could not be read, in index order

---The PR whose branch is checked out (FR-006): the one `:Review` opens by default.
---@param facts lookout.RepoFacts
---@param prs lookout.PrSummary[]
---@return integer?
local function checked_out(facts, prs)
  local default = target.choose_default(facts.head, facts.default_branch, prs)
  return default.kind == "open_pr" and default.number or nil
end

---The PRs to ask about `path`, in index order (see the header).
---@param facts lookout.RepoFacts
---@param prs lookout.PrSummary[]
---@param path lookout.RepoPath
---@param include_drafts boolean
---@return lookout.overlay_buffer.Candidate[]
function M.candidates(facts, prs, path, include_drafts)
  local own, out = checked_out(facts, prs), {}
  for _, pr in ipairs(prs) do
    if pr.number ~= own and (include_drafts or not pr.is_draft) then
      local file = vim.iter(pr.files):find(function(f)
        return f.path == path or f.previous_path == path
      end)
      if file then
        out[#out + 1] = { kind = "listed", pr = pr, file = file }
      elseif pr.files_truncated or vim.iter(pr.files):any(function(f)
        return f.renamed
      end) then
        out[#out + 1] = { kind = "unlisted", pr = pr, path = path }
      end
    end
  end
  return out
end

---The path the HunkCache is asked about: the file's path on the PR's head.
---@param c lookout.overlay_buffer.Candidate
---@return lookout.RepoPath
function M.asked_path(c)
  return c.kind == "listed" and c.file.path or c.path
end

---The sources a buffer's last load of `path` drew, by PR number; none when it was another file's.
---@param l lookout.overlay_buffer.Loaded?
---@param path lookout.RepoPath
---@return table<integer, lookout.overlay_buffer.Source>
local function kept_sources(l, path)
  local out = {}
  if l and l.path == path then
    for _, s in ipairs(l.sources) do
      out[s.candidate.pr.number] = s
    end
  end
  return out
end

---The candidates touching the file: each answered one listing it or with hunks in it, and for each
---failed answer the source `kept` holds for its PR, if any (SC-007).
---@param cands lookout.overlay_buffer.Candidate[]
---@param answers lookout.Result<lookout.PrHunks>[]  in the order of `cands`
---@param kept table<integer, lookout.overlay_buffer.Source>  by PR number (kept_sources)
---@return lookout.overlay_buffer.Source[]
local function sources(cands, answers, kept)
  local out = {}
  for i, c in ipairs(cands) do
    local a = answers[i]
    local s ---@type lookout.overlay_buffer.Source?
    if not a.ok then
      s = kept[c.pr.number]
    else
      local hunks = a.value ---@type lookout.PrHunks
      s = (c.kind == "listed" or #hunks.diff.hunks > 0) and { candidate = c, hunks = hunks } or nil
    end
    if s then
      out[#out + 1] = s
    end
  end
  return out
end

---A failed answer, to tell: its log line, and the error `background` shows (nil: only the log tells it).
---@class lookout.overlay_buffer.Failure
---@field line string
---@field notice lookout.Error?

---What each failed answer tells: which PR's hunks in which path could not be read, why, and what the buffer
---draws for it instead. Marks of the last load that stay are told in the log alone, but for an
---object_missing, which its asker always shows (FR-074).
---@param cands lookout.overlay_buffer.Candidate[]
---@param answers lookout.Result<lookout.PrHunks>[]  in the order of `cands`
---@param kept table<integer, lookout.overlay_buffer.Source>  by PR number (kept_sources)
---@return lookout.overlay_buffer.Failure[]
local function failures(cands, answers, kept)
  local out = {}
  for i, c in ipairs(cands) do
    local a = answers[i]
    if not a.ok then
      local stays = kept[c.pr.number] ~= nil
      local instead = stays and "the marks its last load drew stay" or "it is left out of the overlay"
      out[#out + 1] = {
        line = ("overlay: PR #%d's hunks in %s could not be read, so %s: %s"):format(c.pr.number, M.asked_path(c), instead, result.describe(a.error)),
        notice = (not stays or a.error.kind == "object_missing") and a.error or nil,
      }
    end
  end
  return out
end

---The PRs whose hunks could not be read, whether or not marks of an earlier load stand in for them.
---@param cands lookout.overlay_buffer.Candidate[]
---@param answers lookout.Result<lookout.PrHunks>[]  in the order of `cands`
---@return lookout.UnreadPr[]
local function unread(cands, answers)
  local out = {}
  for i, c in ipairs(cands) do
    if not answers[i].ok then
      out[#out + 1] = { pr = c.pr.number, error = answers[i].error }
    end
  end
  return out
end

---Each source's hunks placed in `lines`: one drift per distinct base (PRs sharing a merge base share
---its lines), merge base to buffer.
---@param srcs lookout.overlay_buffer.Source[]
---@param lines string[]
---@return { pr: lookout.PrSummary, hunks: lookout.overlay_buffer.Placed[] }[]
local function place(srcs, lines)
  local drifts = {} ---@type table<string[], lookout.Drift>
  return vim.tbl_map(function(s)
    local base = s.hunks.base_lines
    drifts[base] = drifts[base] or drift.compute(base, lines)
    return {
      pr = s.candidate.pr,
      hunks = vim.tbl_map(function(h)
        return { mapping = mapping.map_hunk(h, drifts[base]), added = h.new_count, hunk = h }
      end, s.hunks.diff.hunks),
    }
  end, srcs)
end

---@param path lookout.RepoPath
---@param srcs lookout.overlay_buffer.Source[]
---@param lines string[]  at least one line, as in every buffer
---@param failed lookout.UnreadPr[]
---@return lookout.overlay_buffer.Loaded
local function load_onto(path, srcs, lines, failed)
  local touches = place(srcs, lines)
  return {
    path = path,
    sources = srcs,
    lines = lines,
    touches = touches,
    overlay = overlay_core.build(touches, NO_LOGIN, #lines),
    unread = failed,
  }
end

---The overlay of `path` over `lines` by what the HunkCache answered, and what each failed answer tells.
---@param path lookout.RepoPath
---@param cands lookout.overlay_buffer.Candidate[]
---@param answers lookout.Result<lookout.PrHunks>[]  in the order of `cands`
---@param last lookout.overlay_buffer.Loaded?  the buffer's last load, of whatever file it then was
---@param lines string[]
---@return lookout.overlay_buffer.Loaded
---@return lookout.overlay_buffer.Failure[]
function M.load(path, cands, answers, last, lines)
  local kept = kept_sources(last, path)
  return load_onto(path, sources(cands, answers, kept), lines, unread(cands, answers)), failures(cands, answers, kept)
end

---@param l lookout.overlay_buffer.Loaded
---@param lines string[]
---@return lookout.overlay_buffer.Loaded
function M.on_lines(l, lines)
  return load_onto(l.path, l.sources, lines, l.unread)
end

---The touches marking `line`, in mark order.
---@param l lookout.overlay_buffer.Loaded
---@param line integer
---@return { pr: lookout.PrSummary, hunks: lookout.overlay_buffer.Placed[] }[]
local function touches_at(l, line)
  local by_number = {}
  for _, t in ipairs(l.touches) do
    by_number[t.pr.number] = t
  end
  local out = {}
  for _, m in ipairs(l.overlay.marks) do
    if m.line == line then
      out[#out + 1] = by_number[m.pr]
    end
  end
  return out
end

---The PRs marking `line`, in mark order.
---@param l lookout.overlay_buffer.Loaded
---@param line integer
---@return lookout.PrSummary[]
function M.prs_at(l, line)
  return vim.tbl_map(function(t)
    return t.pr
  end, touches_at(l, line))
end

---Hunks as unified-diff lines: each one's header, then its old lines as `-`, its new lines as `+`. The
---headers name lines `old_by` and `new_by` further down than the hunks do (0 for the hunks' own numbers).
---@param hunks lookout.PrHunk[]
---@param old_by integer
---@param new_by integer
---@return string[]
local function unified(hunks, old_by, new_by)
  local out = {}
  for _, h in ipairs(hunks) do
    out[#out + 1] = HEADER:format(old_by + h.old_start, h.old_count, new_by + h.new_start, h.new_count)
    for _, l in ipairs(h.old_lines) do
      out[#out + 1] = "-" .. l
    end
    for _, l in ipairs(h.new_lines) do
      out[#out + 1] = "+" .. l
    end
  end
  return out
end

---The PR's version of a placed hunk diffed against the buffer lines in its place (AS-012), by
---hunks.from_lines: headers name buffer lines on the old side and the PR head's lines on the new side.
---@param p lookout.overlay_buffer.Placed
---@param lines string[]
---@return string[]
local function against(p, lines)
  local m, h = p.mapping, p.hunk
  local before, current = m.after, {}
  if m.kind ~= "insert" then
    before, current = m.range.first - 1, vim.list_slice(lines, m.range.first, m.range.last)
  end
  local pr_before = h.new_count == 0 and h.new_start or h.new_start - 1 -- git names the line before
  return unified(hunks_core.from_lines(current, h.new_lines), before, pr_before)
end

---The PR head's line a buffer line in a placed hunk stands for: where `o` opens the review.
---@param p lookout.overlay_buffer.Placed
---@param line integer
---@return integer
local function pr_line(p, line)
  local m, h = p.mapping, p.hunk
  if h.new_count == 0 then
    return math.max(h.new_start, 1)
  elseif m.kind == "insert" then
    return h.new_start
  end
  return h.new_start + math.min(line - m.range.first, h.new_count - 1)
end

---The peek model of the i-th PR marking `line`; nil when there is none. Its hunks there are found by
---the rule its marks were drawn by (overlay_core.marked_lines), so a PR marking the line has one.
---@param l lookout.overlay_buffer.Loaded
---@param line integer
---@param i integer
---@param repo lookout.GitHubRepo
---@param now integer
---@return lookout.Peek?
function M.peek(l, line, i, repo, now)
  local on = touches_at(l, line)
  local t = on[i]
  if not t then
    return nil
  end
  local here = vim.tbl_filter(function(p)
    local first, last = overlay_core.marked_lines(p.mapping, #l.lines)
    return first <= line and line <= last
  end, t.hunks)
  local diff = {}
  for _, p in ipairs(here) do
    vim.list_extend(diff, against(p, l.lines))
  end
  local pr = t.pr
  return {
    pr = pr,
    index = i,
    count = #on,
    title = ("#%d %s · %s · %s"):format(pr.number, pr.title, actor.name(pr.author), time.ago(now, pr.updated_at)),
    diff = diff,
    url = urls.pr(repo, pr.number),
    line = pr_line(here[1], line),
  }
end

---A picker entry: this file's line counts are the PR's own, or its hunks' when its list does not name it.
---@param s lookout.overlay_buffer.Source
---@param now integer
---@return lookout.PickerEntry
local function entry(s, now)
  local c, hunks = s.candidate, s.hunks.diff.hunks
  local additions, deletions = 0, 0
  if c.kind == "listed" then
    additions, deletions = c.file.additions, c.file.deletions
  else
    for _, h in ipairs(hunks) do
      additions, deletions = additions + h.new_count, deletions + h.old_count
    end
  end
  local pr = c.pr
  return {
    pr = pr,
    text = ("#%d %s · %s · %s · +%d −%d"):format(pr.number, pr.title, actor.name(pr.author), time.ago(now, pr.updated_at), additions, deletions),
    preview = unified(hunks, 0, 0), -- the PR's hunks in the file, merge base to head (AS-014)
  }
end

---The picker's entries: every PR touching the file, most relevant first.
---@param l lookout.overlay_buffer.Loaded
---@param now integer
---@return lookout.PickerEntry[]
function M.touching(l, now)
  return vim.tbl_map(function(s)
    return entry(s, now)
  end, l.sources)
end

---What finding no PR in the buffer means (lookout.OverlayKnowledge). A PR counts as unread while its last read
---failed, though its earlier marks stay.
---@param state lookout.IndexState
---@param path lookout.RepoPath?  the buffer's now; nil: no file of the repository
---@param loading boolean         its hunks are still to come
---@param l lookout.overlay_buffer.Loaded?
---@return lookout.OverlayKnowledge
function M.knowledge(state, path, loading, l)
  if state.kind == "off" then
    return { kind = "off", reason = state.reason }
  elseif state.kind == "failing" then
    return { kind = "no_index", error = state.error }
  elseif state.kind == "empty" then
    return { kind = "not_read" }
  elseif not path then
    return { kind = "no_file" }
  elseif loading or not (l and l.path == path) then
    return { kind = "not_read" }
  end
  return { kind = "read", index = state, unread = l.unread }
end

return M
