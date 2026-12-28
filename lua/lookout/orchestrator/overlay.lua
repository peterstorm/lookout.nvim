-- orchestrator/overlay: each entered buffer's PR overlay (FR-001 to FR-012, NFR-006, AD-11). Types:
-- lookout.OverlayOrchestrator, lookout.OverlayPorts, lookout.Peek, lookout.PickerEntry
-- (types/overlay.lua, CT-2); lookout.overlay.Touch, lookout.overlay.Hunk (core/overlay.lua).
--
-- Overlay.new(session, hunks, ports) subscribes to the Session's refreshes and returns at once; so does
-- every method.
--
--   buf_enter   loads the buffer: of the index's PRs, those listing the buffer's path as their own or as
--               the one they renamed (FR-001), or whose list may hide it: one with more files than the
--               list holds, or one renaming a file GitHub names only by its new path, which may be the
--               buffer's old path (AS-008). It leaves out the PR whose branch is checked out (FR-006: the
--               one `:Review` opens by default) and, unless include_drafts, drafts (FR-007); asks the
--               HunkCache for each one's hunks in the file at once; maps them onto the buffer's lines as
--               they are when the hunks answer, unsaved edits included; draws. A PR whose hunks fail
--               keeps the hunks the buffer's last load of the same path drew for it (SC-007), and is left
--               out when there is none. Each failure is written to ports.log with its reason, the PR, the
--               path and whether its marks stay or are left out, so an incomplete overlay can be traced
--               (:Lookout log). One that leaves the PR out, and every object_missing (FR-074: its asker
--               shows it), also goes to ports.background, once per kind per session, as a load runs on
--               every refresh. A buffer that became another file while its hunks loaded is loaded again
--               under its new path; one that is no repository file any more is cleared.
--   buf_changed remaps the loaded hunks onto the buffer's new lines by drift alone: no git, no gh (FR-009).
--               A buffer that became another file (or none) since its load is cleared and its model
--               forgotten, still asking nothing: it stays entered, so the next refresh loads its new path.
--   buf_leave   drops the buffer: work in flight for it is thrown away (NFR-006) and its model forgotten;
--               its marks stay on screen until it is entered again.
--   refreshed   every entered buffer is loaded again (FR-009). A refresh that leaves no index (failing)
--               draws nothing, so the last marks stay (SC-007); a stale index draws from it; LC-2 off
--               clears every entered buffer.
--   labels_changed redraws every loaded buffer's overlay, asking nothing (FR-005). Whether labels
--               show is ports.labels(), read at every draw: the one labels state is the wiring's, shared
--               by every Overlay, and this module keeps no copy of it (CT-2 rev 8).
--   knowledge   what is known of the PRs touching a buffer (lookout.OverlayKnowledge): what an empty prs_at or
--               touching means. A PR counts as unread while its last read failed, though its earlier marks stay.
--   status, prs_at, peek, touching read the loaded model: the statusline text (FR-012), the PRs marking
--               a line, the peek float's model (AS-012, AS-013) and the picker's entries, each with its
--               preview precomputed (AD-11).
--
-- Each load is a view flow (async.view) on a lookout.Token of its bufnr (async.Generations): entering again,
-- leaving and each refresh end the earlier load, so only the latest load of an entered buffer draws. A raise
-- in one is a defect: it surfaces on the main loop (async.surface).
--
-- The viewer's own PRs are styled from PrSummary.viewer_is_author, which the index carries (gh reads it
-- for the viewer gh is logged in as); the overlay has no login of its own to compare authors with.
-- Ages (peek titles, picker entries, the stale status) read ports.now() when asked for, not when loaded.

local async = require("lookout.async")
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

-- Pure ----------------------------------------------------------------------------------------------

---A PR to ask the HunkCache about for one buffer's path, by how the PR's file list holds that path.
---@alias lookout.overlay_orch.Candidate
---| { kind: "listed", pr: lookout.PrSummary, file: lookout.PrFile }      -- the list names it, as the file's path or the one it renamed: asked under file.path
---| { kind: "unlisted", pr: lookout.PrSummary, path: lookout.RepoPath } -- the list does not name it but may hide it (files_truncated, or a renamed file): asked under the buffer's path

---A candidate touching the buffer's file, with its hunks from the merge base.
---@class lookout.overlay_orch.Source
---@field candidate lookout.overlay_orch.Candidate
---@field hunks lookout.PrHunks

---A hunk placed in the buffer, with the PR hunk it came from.
---@class lookout.overlay_orch.Placed : lookout.overlay.Hunk
---@field hunk lookout.PrHunk

---One loaded buffer: its file's sources, the lines they are mapped onto and what that drew.
---@class lookout.overlay_orch.Loaded
---@field path lookout.RepoPath
---@field sources lookout.overlay_orch.Source[]
---@field lines string[]
---@field touches { pr: lookout.PrSummary, hunks: lookout.overlay_orch.Placed[] }[]  sources, placed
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
---@param prs lookout.PrSummary[]
---@param own integer?  the checked-out PR
---@param path lookout.RepoPath
---@param include_drafts boolean
---@return lookout.overlay_orch.Candidate[]
local function candidates(prs, own, path, include_drafts)
  local out = {}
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
---@param c lookout.overlay_orch.Candidate
---@return lookout.RepoPath
local function asked_path(c)
  return c.kind == "listed" and c.file.path or c.path
end

---The sources a buffer's last load of `path` drew, by PR number; none when it was another file's.
---@param l lookout.overlay_orch.Loaded?
---@param path lookout.RepoPath
---@return table<integer, lookout.overlay_orch.Source>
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
---@param cands lookout.overlay_orch.Candidate[]
---@param answers lookout.Result<lookout.PrHunks>[]  in the order of `cands`
---@param kept table<integer, lookout.overlay_orch.Source>  by PR number (kept_sources)
---@return lookout.overlay_orch.Source[]
local function sources(cands, answers, kept)
  local out = {}
  for i, c in ipairs(cands) do
    local a = answers[i]
    local s ---@type lookout.overlay_orch.Source?
    if not a.ok then
      s = kept[c.pr.number]
    elseif c.kind == "listed" or #a.value.diff.hunks > 0 then
      s = { candidate = c, hunks = a.value }
    end
    if s then
      out[#out + 1] = s
    end
  end
  return out
end

---A failed answer, to tell: its log line, and the error `background` shows (nil: only the log tells it).
---@class lookout.overlay_orch.Failure
---@field line string
---@field notice lookout.Error?

---What each failed answer tells: which PR's hunks in which path could not be read, why, and what the buffer
---draws for it instead. Marks of the last load that stay are told in the log alone, but for an
---object_missing, which its asker always shows (FR-074).
---@param cands lookout.overlay_orch.Candidate[]
---@param answers lookout.Result<lookout.PrHunks>[]  in the order of `cands`
---@param kept table<integer, lookout.overlay_orch.Source>  by PR number (kept_sources)
---@return lookout.overlay_orch.Failure[]
local function failures(cands, answers, kept)
  local out = {}
  for i, c in ipairs(cands) do
    local a = answers[i]
    if not a.ok then
      local stays = kept[c.pr.number] ~= nil
      local instead = stays and "the marks its last load drew stay" or "it is left out of the overlay"
      out[#out + 1] = {
        line = ("overlay: PR #%d's hunks in %s could not be read, so %s: %s"):format(c.pr.number, asked_path(c), instead, result.describe(a.error)),
        notice = (not stays or a.error.kind == "object_missing") and a.error or nil,
      }
    end
  end
  return out
end

---The PRs whose hunks could not be read, whether or not marks of an earlier load stand in for them.
---@param cands lookout.overlay_orch.Candidate[]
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
---@param srcs lookout.overlay_orch.Source[]
---@param lines string[]
---@return { pr: lookout.PrSummary, hunks: lookout.overlay_orch.Placed[] }[]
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
---@param srcs lookout.overlay_orch.Source[]
---@param lines string[]  at least one line, as in every buffer
---@param failed lookout.UnreadPr[]
---@return lookout.overlay_orch.Loaded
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

---The touches marking `line`, in mark order.
---@param l lookout.overlay_orch.Loaded
---@param line integer
---@return { pr: lookout.PrSummary, hunks: lookout.overlay_orch.Placed[] }[]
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
---@param p lookout.overlay_orch.Placed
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
---@param p lookout.overlay_orch.Placed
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

---@param actor lookout.Actor
---@return string
local function who(actor)
  return actor.kind == "user" and actor.login or "unknown"
end

---The peek model of the i-th PR marking `line`; nil when there is none. Its hunks there are found by
---the rule its marks were drawn by (overlay_core.marked_lines), so a PR marking the line has one.
---@param l lookout.overlay_orch.Loaded
---@param line integer
---@param i integer
---@param repo lookout.GitHubRepo
---@param now integer
---@return lookout.Peek?
local function peek_of(l, line, i, repo, now)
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
    title = ("#%d %s · %s · %s"):format(pr.number, pr.title, who(pr.author), time.ago(now, pr.updated_at)),
    diff = diff,
    url = urls.pr(repo, pr.number),
    line = pr_line(here[1], line),
  }
end

---A picker entry: this file's line counts are the PR's own, or its hunks' when its list does not name it.
---@param s lookout.overlay_orch.Source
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
    text = ("#%d %s · %s · %s · +%d −%d"):format(pr.number, pr.title, who(pr.author), time.ago(now, pr.updated_at), additions, deletions),
    preview = unified(hunks, 0, 0), -- the PR's hunks in the file, merge base to head (AS-014)
  }
end

-- Shell ---------------------------------------------------------------------------------------------

---@param session lookout.Session
---@param hunks lookout.HunkCache
---@param ports lookout.OverlayPorts
---@return lookout.OverlayOrchestrator
function M.new(session, hunks, ports)
  local view, snapshot, config, now, labels, log = ports.view, ports.snapshot, ports.config, ports.now, ports.labels, ports.log
  local background = ports.background
  local gens = async.Generations.new()
  local entered = {} ---@type table<integer, true>
  local loaded = {} ---@type table<integer, lookout.overlay_orch.Loaded>
  local loading = {} ---@type table<integer, true>  a load whose hunks are still to come, over `loaded`'s or none

  ---@param bufnr integer
  ---@param l lookout.overlay_orch.Loaded
  local function draw(bufnr, l)
    loaded[bufnr] = l
    view.draw(bufnr, l.overlay, { virt_text = labels() })
  end

  ---Forgets a buffer's model and clears what it drew; a buffer with nothing drawn is left alone.
  ---@param bufnr integer
  local function forget(bufnr)
    if loaded[bufnr] then
      loaded[bufnr] = nil
      view.clear(bufnr)
    end
  end

  ---Loads an entered buffer from the index the Session holds now (see the header).
  ---@param bufnr integer
  local function load(bufnr)
    local token = gens:bump(bufnr)
    loading[bufnr] = nil -- the load it ends, if any
    local state = session:index_state()
    if state.kind == "off" then
      loaded[bufnr] = nil
      return view.clear(bufnr)
    end
    local snap = snapshot(bufnr)
    if not (snap and snap.path) then
      return forget(bufnr)
    elseif not state.index then
      return
    end
    local path, prs = snap.path, state.index.prs
    local cands = candidates(prs, checked_out(session:facts(), prs), path, config.include_drafts)
    loading[bufnr] = true
    async.view(token, function()
      local answers = async.all(vim.tbl_map(function(c)
        return function(cb)
          hunks:hunks(c.pr, asked_path(c), cb)
        end
      end, cands))
      loading[bufnr] = nil
      local current = snapshot(bufnr)
      if current and current.path == path then
        local kept = kept_sources(loaded[bufnr], path)
        for _, failure in ipairs(failures(cands, answers, kept)) do
          log(failure.line)
          if failure.notice then
            background(failure.notice)
          end
        end
        draw(bufnr, load_onto(path, sources(cands, answers, kept), current.lines, unread(cands, answers)))
      else
        load(bufnr) -- it became another file, or none, while its hunks loaded
      end
    end, function(msg)
      loading[bufnr] = nil
      async.surface(msg)
    end)
  end

  session:on_refreshed(function()
    for bufnr in pairs(entered) do
      load(bufnr)
    end
  end)

  local overlay = {} ---@type lookout.OverlayOrchestrator

  function overlay:buf_enter(bufnr)
    entered[bufnr] = true
    load(bufnr)
  end

  function overlay:buf_changed(bufnr)
    local l = loaded[bufnr]
    if not l then
      return
    end
    local snap = snapshot(bufnr)
    if snap and snap.path == l.path then
      draw(bufnr, load_onto(l.path, l.sources, snap.lines, l.unread))
    else
      forget(bufnr)
    end
  end

  function overlay:buf_leave(bufnr)
    gens:drop(bufnr)
    entered[bufnr], loaded[bufnr], loading[bufnr] = nil, nil, nil
  end

  function overlay:labels_changed()
    for bufnr, l in pairs(loaded) do
      draw(bufnr, l)
    end
  end

  function overlay:status(bufnr)
    local l = loaded[bufnr]
    return overlay_core.status(session:index_state(), l and #l.sources or 0, now())
  end

  function overlay:knowledge(bufnr)
    local state = session:index_state()
    if state.kind == "off" then
      return { kind = "off", reason = state.reason }
    elseif state.kind == "failing" then
      return { kind = "no_index", error = state.error }
    elseif state.kind == "empty" then
      return { kind = "not_read" }
    end
    local snap, l = snapshot(bufnr), loaded[bufnr]
    if not (snap and snap.path) then
      return { kind = "no_file" }
    elseif loading[bufnr] or not (l and l.path == snap.path) then
      return { kind = "not_read" }
    end
    return { kind = "read", index = state, unread = l.unread }
  end

  function overlay:prs_at(bufnr, line)
    local l = loaded[bufnr]
    return l and vim.tbl_map(function(t)
      return t.pr
    end, touches_at(l, line)) or {}
  end

  function overlay:peek(bufnr, line, i)
    local l = loaded[bufnr]
    return l and peek_of(l, line, i, session:facts().github.repo, now())
  end

  function overlay:touching(bufnr)
    local l = loaded[bufnr]
    local at = now()
    return l and vim.tbl_map(function(s)
      return entry(s, at)
    end, l.sources) or {}
  end

  return overlay
end

return M
