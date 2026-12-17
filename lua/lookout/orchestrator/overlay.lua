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
--               out when there is none: object_missing is the ObjectStore's to show (FR-074), and any
--               other failure is written to ports.log with its reason, the PR, the path and whether its
--               marks stay or are left out, so an incomplete overlay can be traced (:Lookout log); the
--               ports hold no notifier, as a load runs on every refresh. A buffer that became another file while
--               its hunks loaded is loaded again under its new path; one that is no repository file any
--               more is cleared.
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
--   status, prs_at, peek, touching read the loaded model: the statusline text (FR-012), the PRs marking
--               a line, the peek float's model (AS-012, AS-013) and the picker's entries, each with its
--               preview precomputed (AD-11).
--
-- Each load holds a lookout.Token of its bufnr (async.Generations): entering again, leaving and each
-- refresh make the earlier token answer false, so only the latest load of an entered buffer draws.
--
-- The viewer's own PRs are styled from PrSummary.viewer_is_author, which the index carries (gh reads it
-- for the viewer gh is logged in as); the overlay has no login of its own to compare authors with.
-- Ages (peek titles, picker entries, the stale status) read ports.now() when asked for, not when loaded.

local async = require("lookout.async")
local drift = require("lookout.core.drift")
local mapping = require("lookout.core.mapping")
local overlay_core = require("lookout.core.overlay")
local result = require("lookout.core.result")
local target = require("lookout.core.target")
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

---A log line for each failed answer other than object_missing (the ObjectStore's to show, FR-074):
---which PR's hunks in which path could not be read, why, and what the buffer draws for it instead.
---@param cands lookout.overlay_orch.Candidate[]
---@param answers lookout.Result<lookout.PrHunks>[]  in the order of `cands`
---@param kept table<integer, lookout.overlay_orch.Source>  by PR number (kept_sources)
---@return string[]
local function failures(cands, answers, kept)
  local out = {}
  for i, c in ipairs(cands) do
    local a = answers[i]
    if not a.ok and a.error.kind ~= "object_missing" then
      local instead = kept[c.pr.number] and "the marks its last load drew stay" or "it is left out of the overlay"
      out[#out + 1] = ("overlay: PR #%d's hunks in %s could not be read, so %s: %s"):format(c.pr.number, asked_path(c), instead, result.describe(a.error))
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
---@return lookout.overlay_orch.Loaded
local function load_onto(path, srcs, lines)
  local touches = place(srcs, lines)
  return { path = path, sources = srcs, lines = lines, touches = touches, overlay = overlay_core.build(touches, NO_LOGIN, #lines) }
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

---A unified hunk header over 1-based first lines; a count of 0 names the line before, as git does.
---@return string
local function header(old_first, old_count, new_first, new_count)
  return HEADER:format(
    old_count == 0 and old_first - 1 or old_first,
    old_count,
    new_count == 0 and new_first - 1 or new_first,
    new_count
  )
end

---The stretches where `old` and `new` differ, through drift (the one diff in lookout): a line drift
---keeps (same or moved) pairs with its image, and the lines between two kept pairs are one change.
---@param old string[]
---@param new string[]
---@return { old_first: integer, old_count: integer, new_first: integer, new_count: integer }[]
local function changes(old, new)
  local d = drift.compute(old, new)
  local image, imaged = {}, {} ---@type table<integer, integer>, table<integer, true>
  for i = 1, #old do
    local t = drift.translate_line(d, i)
    if t.kind == "same" or t.kind == "moved" then
      image[i], imaged[t.line] = t.line, true
    end
  end
  local out, i, j = {}, 1, 1
  while i <= #old or j <= #new do
    if image[i] and image[i] == j then
      i, j = i + 1, j + 1
    else
      local old_first, new_first = i, j
      while i <= #old and not image[i] do
        i = i + 1
      end
      while j <= #new and not imaged[j] do
        j = j + 1
      end
      out[#out + 1] = { old_first = old_first, old_count = i - old_first, new_first = new_first, new_count = j - new_first }
    end
  end
  return out
end

---The PR's version of a placed hunk diffed against the buffer lines in its place (AS-012): headers name
---buffer lines on the old side and the PR head's lines on the new side.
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
  local out = {}
  for _, c in ipairs(changes(current, h.new_lines)) do
    out[#out + 1] = header(before + c.old_first, c.old_count, pr_before + c.new_first, c.new_count)
    for k = c.old_first, c.old_first + c.old_count - 1 do
      out[#out + 1] = "-" .. current[k]
    end
    for k = c.new_first, c.new_first + c.new_count - 1 do
      out[#out + 1] = "+" .. h.new_lines[k]
    end
  end
  return out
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

---A PR's hunks in the file as the diff from the merge base to its head (AS-014's preview).
---@param hunks lookout.PrHunk[]
---@return string[]
local function preview(hunks)
  local out = {}
  for _, h in ipairs(hunks) do
    out[#out + 1] = HEADER:format(h.old_start, h.old_count, h.new_start, h.new_count)
    for _, l in ipairs(h.old_lines) do
      out[#out + 1] = "-" .. l
    end
    for _, l in ipairs(h.new_lines) do
      out[#out + 1] = "+" .. l
    end
  end
  return out
end

---How long ago `at` was: `just now` under a minute (or ahead of `now`), then minutes, hours, days.
---@param now integer
---@param at integer
---@return string
local function age(now, at)
  local s = now - at
  if s < 60 then
    return "just now"
  elseif s < 3600 then
    return ("%dm ago"):format(math.floor(s / 60))
  elseif s < 86400 then
    return ("%dh ago"):format(math.floor(s / 3600))
  end
  return ("%dd ago"):format(math.floor(s / 86400))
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
    title = ("#%d %s · %s · %s"):format(pr.number, pr.title, who(pr.author), age(now, pr.updated_at)),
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
    text = ("#%d %s · %s · %s · +%d −%d"):format(pr.number, pr.title, who(pr.author), age(now, pr.updated_at), additions, deletions),
    preview = preview(hunks),
  }
end

-- Shell ---------------------------------------------------------------------------------------------

---A raise in a load flow is a defect: re-raised on the main loop, so it surfaces without unwinding
---through the HunkCache callback that resumed the flow.
---@param msg string
local function surface(msg)
  vim.schedule(function()
    error(msg, 0)
  end)
end

---@param session lookout.Session
---@param hunks lookout.HunkCache
---@param ports lookout.OverlayPorts
---@return lookout.OverlayOrchestrator
function M.new(session, hunks, ports)
  local view, snapshot, config, now, labels, log = ports.view, ports.snapshot, ports.config, ports.now, ports.labels, ports.log
  local gens = async.Generations.new()
  local entered = {} ---@type table<integer, true>
  local loaded = {} ---@type table<integer, lookout.overlay_orch.Loaded>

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
    async.run(function()
      local answers = async.all(vim.tbl_map(function(c)
        return function(cb)
          hunks:hunks(c.pr, asked_path(c), cb)
        end
      end, cands))
      if not token() then
        return
      end
      local current = snapshot(bufnr)
      if current and current.path == path then
        local kept = kept_sources(loaded[bufnr], path)
        for _, line in ipairs(failures(cands, answers, kept)) do
          log(line)
        end
        draw(bufnr, load_onto(path, sources(cands, answers, kept), current.lines))
      else
        load(bufnr) -- it became another file, or none, while its hunks loaded
      end
    end, surface)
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
      draw(bufnr, load_onto(l.path, l.sources, snap.lines))
    else
      forget(bufnr)
    end
  end

  function overlay:buf_leave(bufnr)
    gens:drop(bufnr)
    entered[bufnr], loaded[bufnr] = nil, nil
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
