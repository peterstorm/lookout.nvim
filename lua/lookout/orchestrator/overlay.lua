-- orchestrator/overlay: each entered buffer's PR overlay (FR-001 to FR-012, NFR-006, AD-11). Types:
-- lookout.OverlayOrchestrator, lookout.OverlayPorts, lookout.Peek, lookout.PickerEntry
-- (types/overlay.lua, CT-2).
--
-- Overlay.new(session, hunks, ports) subscribes to the Session's refreshes and returns at once; so does
-- every method.
--
--   buf_enter   loads the buffer: asks the HunkCache, all at once, for the hunks of every PR that may change its
--               file (which ones: core/overlay_buffer, which has every rule of one buffer's overlay); maps them
--               onto the buffer's lines as they are when the hunks answer, unsaved edits included; draws. Each
--               failure is written to ports.log with its reason, the PR, the path and whether its marks stay or
--               are left out, so an incomplete overlay can be traced (:Lookout log). One that leaves the PR out, and every object_missing (FR-074: its asker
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
--               touching means.
--   status, prs_at, peek, touching read the loaded model: the statusline text (FR-012), the PRs marking
--               a line, the peek float's model (AS-012, AS-013) and the picker's entries, each with its
--               preview precomputed (AD-11).
--
-- Each load is a view flow (async.view) on a lookout.Token of its bufnr (async.Generations): entering again,
-- leaving and each refresh end the earlier load, so only the latest load of an entered buffer draws. A raise
-- in one is a defect: it is logged and surfaces on the main loop (async.view).
--
-- The viewer's own PRs are styled from PrSummary.viewer_is_author, which the index carries (gh reads it
-- for the viewer gh is logged in as); the overlay has no login of its own to compare authors with.
-- Ages (peek titles, picker entries, the stale status) read ports.now() when asked for, not when loaded.

local async = require("lookout.async")
local overlay_buffer = require("lookout.core.overlay_buffer")
local overlay_core = require("lookout.core.overlay")

local M = {}

---@param session lookout.Session
---@param hunks lookout.HunkCache
---@param ports lookout.OverlayPorts
---@return lookout.OverlayOrchestrator
function M.new(session, hunks, ports)
  local view, snapshot, config, now, labels, log = ports.view, ports.snapshot, ports.config, ports.now, ports.labels, ports.log
  local background = ports.background
  local gens = async.Generations.new()
  local entered = {} ---@type table<integer, true>
  local loaded = {} ---@type table<integer, lookout.overlay_buffer.Loaded>
  local loading = {} ---@type table<integer, true>  a load whose hunks are still to come, over `loaded`'s or none

  ---@param bufnr integer
  ---@param l lookout.overlay_buffer.Loaded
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
    local path = snap.path
    local cands = overlay_buffer.candidates(session:facts(), state.index.prs, path, config.include_drafts)
    loading[bufnr] = true
    async.view(token, function()
      local answers = async.all(vim.tbl_map(function(c)
        return function(cb)
          hunks:hunks(c.pr, overlay_buffer.asked_path(c), cb)
        end
      end, cands))
      loading[bufnr] = nil
      local current = snapshot(bufnr)
      if current and current.path == path then
        local l, failures = overlay_buffer.load(path, cands, answers, loaded[bufnr], current.lines)
        for _, failure in ipairs(failures) do
          log(failure.line)
          if failure.notice then
            background(failure.notice)
          end
        end
        draw(bufnr, l)
      else
        load(bufnr) -- it became another file, or none, while its hunks loaded
      end
    end, {
      log = log,
      on_defect = function()
        loading[bufnr] = nil
      end,
    })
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
      draw(bufnr, overlay_buffer.on_lines(l, snap.lines))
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
    local snap = snapshot(bufnr)
    return overlay_buffer.knowledge(session:index_state(), snap and snap.path, loading[bufnr] == true, loaded[bufnr])
  end

  function overlay:prs_at(bufnr, line)
    local l = loaded[bufnr]
    return l and overlay_buffer.prs_at(l, line) or {}
  end

  function overlay:peek(bufnr, line, i)
    local l = loaded[bufnr]
    return l and overlay_buffer.peek(l, line, i, session:facts().github.repo, now())
  end

  function overlay:touching(bufnr)
    local l = loaded[bufnr]
    return l and overlay_buffer.touching(l, now()) or {}
  end

  return overlay
end

return M
