-- wiring/overlay: the overlay's composition (AD-1; FR-001 to FR-012, FR-072). attach(deps) builds, per
-- Session, one HunkCache and one Overlay (orchestrator/overlay) over the ports below, and owns the
-- overlay's handlers, keys, commands, statusline and User events. No rule of the overlay lives here.
--
-- The repository of a buffer is the current directory's (deps.session_for(getcwd()), as :Review's): a
-- buffer that is no file of it is cleared and drawn nothing (shell/buffers.snapshot gives it no path).
-- Each Session's Overlay is built the first time a trigger reaches it; from then on its Session fires
-- LookoutRefreshed after every refresh that ran (Session's `refreshed`), once the Overlay started redrawing.
-- A PR whose hunks cannot be read is told once per kind per session (deps.background) and in the log.
--
--   BufEnter     the Overlay loads the buffer, then the Session refreshes ("enter": past the TTL only). A
--                buffer entered again without leaving is not loaded again: its edits reach it through
--                buf_changed and each refresh reloads it
--   BufLeave     the Overlay drops the buffer (work in flight is thrown away, NFR-006)
--   buf_changed  (init debounces it, 150 ms) the Overlay remaps the buffer's marks, no git or gh (FR-009)
--   FocusGained  the Session refreshes ("focus"), in event_order's session_refresh slot
--   :Review refresh  the Session refreshes ("manual"); the Session shows a failure, rate_limited on every
--                press while gated (AD-13), so nothing here shows it again
--   :Lookout log the process log and the current directory's Session's log notes (shell/log_view, FR-100)
--   statusline   overlay_status(): the current buffer's Overlay status, "" for a buffer not entered
--
-- Keys (config.keys; a key set to false is not mapped) are global normal-mode maps whose desc starts with
-- "lookout: overlay"; a second attach (setup with another config) unmaps the first one's. next_pr and
-- prev_pr jump between regions (shell/overlay_view). peek opens the peek float on the cursor's line;
-- picker offers the PRs touching the file and peeks the chosen one at the first line it marks, first
-- among the PRs there. A peek's models are taken when it opens: the float takes focus, and leaving the
-- buffer drops its Overlay model. Whether labels show is one state, this module's (config.virt_text
-- seeds it): every Overlay reads it at each draw through its `labels` port (CT-2 rev 8), so
-- toggle_virt_text flips it and has every Overlay redraw (labels_changed), and an Overlay built later
-- draws the flipped state. A peek on a line no PR marks and a pick in a file no PR touches say in one line
-- what the Overlay knows (core/overlay.nothing_found): that no open PR changes it, or why that is not known. A
-- press in a buffer no BufEnter reached (setup ran after it was opened) enters it. A picked PR with no marked
-- line in the file (its changes mapped onto no line left in the buffer) is said in one line too. blame_pr is
-- wiring/history's.
--
-- Another setup drops every entered buffer here: work in flight for it draws nothing over the new one's.
--
-- LookoutOverlayChanged { bufnr } fires after every draw or clear of a buffer. The nine sign groups are
-- defined at attach and again on ColorScheme (shell/overlay_view.define_highlights keeps user ones).

local HunkCache = require("lookout.orchestrator.hunk_cache")
local Overlay = require("lookout.orchestrator.overlay")
local index_machine = require("lookout.core.index_machine")
local overlay_core = require("lookout.core.overlay")
local buffers = require("lookout.shell.buffers")
local log_view = require("lookout.shell.log_view")
local overlay_view = require("lookout.shell.overlay_view")
local peek = require("lookout.shell.peek")
local picker = require("lookout.shell.picker")
local ports_mod = require("lookout.shell.ports")
local process = require("lookout.shell.process")
local shared = require("lookout.wiring.shared")

local M = {}

---This module's global keys: every desc starts with "lookout: overlay ", so a later attach finds them.
local KEYS = shared.global_keys("lookout: overlay ")

-- Pure --------------------------------------------------------------------------------------------------

---The i-th of `count` PRs on a line counted from the `first`-th instead of the 1st, wrapping.
---@param first integer
---@param i integer
---@param count integer
---@return integer
local function from(first, i, count)
  return (first - 1 + i - 1) % count + 1
end

-- Shell ---------------------------------------------------------------------------------------------------

---@param pattern lookout.OverlayUserEvent
---@param data table?
local function fire(pattern, data)
  vim.api.nvim_exec_autocmds("User", { pattern = pattern, data = data, modeline = false })
end

---shell/overlay_view, announcing every draw and clear (types/overlay.lua's User events).
---@type lookout.OverlayView
local VIEW = {
  draw = function(bufnr, ov, opts)
    overlay_view.draw(bufnr, ov, opts)
    fire("LookoutOverlayChanged", { bufnr = bufnr })
  end,
  clear = function(bufnr)
    overlay_view.clear(bufnr)
    fire("LookoutOverlayChanged", { bufnr = bufnr })
  end,
}

---A buffer's snapshot under the Session's work tree; nil while the Session holds no index (before its
---first good refresh it may not have chosen its repository, so it knows no work tree yet).
---@param session lookout.Session
---@return fun(bufnr: integer): lookout.BufferSnapshot?
local function snapshot_in(session)
  return function(bufnr)
    if not index_machine.good_index(session:index_state()) then
      return nil
    end
    return buffers.snapshot(session:facts().toplevel, bufnr)
  end
end

---The peek models of every PR marking `line`, counted from the `first`-th, each numbered by its place
---in that order; none when no PR marks the line.
---@param overlay lookout.OverlayOrchestrator
---@param bufnr integer
---@param line integer
---@param first integer
---@return lookout.Peek[]
local function peeks_at(overlay, bufnr, line, first)
  local count = #overlay:prs_at(bufnr, line)
  local out = {}
  for i = 1, count do
    local p = assert(overlay:peek(bufnr, line, from(first, i, count)), "wiring/overlay: a PR on the line has a peek")
    out[i] = vim.tbl_extend("force", p, { index = i })
  end
  return out
end

---Each PR's first marked line in `bufnr` and its place among the PRs there, by PR number.
---@param overlay lookout.OverlayOrchestrator
---@param bufnr integer
---@return table<integer, { line: integer, place: integer }>
local function first_marks(overlay, bufnr)
  local out = {}
  for line = 1, vim.api.nvim_buf_line_count(bufnr) do
    for place, pr in ipairs(overlay:prs_at(bufnr, line)) do
      out[pr.number] = out[pr.number] or { line = line, place = place }
    end
  end
  return out
end

---One Session's overlay: its Overlay and the snapshot port it reads buffers through.
---@class lookout.wiring.Context
---@field overlay lookout.OverlayOrchestrator
---@field snapshot fun(bufnr: integer): lookout.BufferSnapshot?

---@param deps lookout.WiringDeps
function M.attach(deps)
  local cfg = deps.config
  local virt_text = cfg.virt_text -- the one labels state (FR-005), read by every Overlay at each draw
  local contexts = {} ---@type table<lookout.Session, lookout.wiring.Context>
  local logs = {} ---@type table<lookout.Session, fun(line: string)>  each Session's log, from its ports
  local entered = {} ---@type table<integer, lookout.wiring.Context>  each entered buffer's context
  local peek_view = peek.new({ config = cfg, open_review = deps.open_review })
  local pick = picker.new(deps.notify)

  ---@param msg string
  local function say(msg)
    deps.notify(msg, vim.log.levels.INFO)
  end

  ---The Session's context, built on first use.
  ---@param session lookout.Session
  ---@return lookout.wiring.Context
  local function context_of(session)
    if not contexts[session] then
      local snapshot = snapshot_in(session)
      local log = assert(logs[session], "wiring/overlay: every Session reached on_session first")
      contexts[session] = {
        overlay = Overlay.new(session, HunkCache.new(session, log), {
          view = VIEW,
          snapshot = snapshot,
          config = cfg,
          now = deps.now,
          labels = function()
            return virt_text
          end,
          log = log,
          background = deps.background,
        }),
        snapshot = snapshot,
      }
      session:on_refreshed(function()
        fire("LookoutRefreshed")
      end)
    end
    return contexts[session]
  end

  ---The current directory's Session and its context; nil when the directory is gone.
  ---@return lookout.Session?
  ---@return lookout.wiring.Context?
  local function current()
    local session = deps.session_for(vim.fn.getcwd())
    if session then
      return session, context_of(session)
    end
  end

  ---Opens the peek float over `peeks`, taken earlier (see the header), of the file at `path`.
  ---@param path lookout.RepoPath
  ---@param peeks lookout.Peek[]
  local function show(path, peeks)
    peek_view.show(path, function(i)
      return peeks[i]
    end)
  end

  ---The path of an entered buffer some PR touches: a repository file, as only those are loaded.
  ---@param ctx lookout.wiring.Context
  ---@param bufnr integer
  ---@return lookout.RepoPath
  local function marked_path(ctx, bufnr)
    local snap = ctx.snapshot(bufnr)
    return assert(snap and snap.path, "wiring/overlay: a buffer a PR touches is a repository file")
  end

  deps.on_session(function(session, ports)
    logs[session] = ports_mod.line_log(ports.log)
  end)

  overlay_view.define_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = deps.augroup,
    desc = "lookout: the overlay's highlight groups",
    callback = overlay_view.define_highlights,
  })

  ---Drops `bufnr` from the Overlay it was entered in, if any.
  ---@param bufnr integer
  local function leave(bufnr)
    local ctx = entered[bufnr]
    if ctx then
      entered[bufnr] = nil
      ctx.overlay:buf_leave(bufnr)
    end
  end

  ---Enters `bufnr` in the current directory's Overlay; nothing when that directory is gone.
  ---@param bufnr integer
  local function enter(bufnr)
    local session, ctx = current()
    if not (session and ctx) then
      return
    end
    if entered[bufnr] ~= ctx then
      leave(bufnr) -- entered under another directory's repository and never left
      entered[bufnr] = ctx
      ctx.overlay:buf_enter(bufnr)
    end
    session:refresh("enter")
  end

  deps.on_buf("BufEnter", enter)
  deps.on_buf("BufLeave", leave)

  deps.on_replace({
    close = function()
      vim.iter(vim.tbl_keys(entered)):each(leave)
    end,
  })

  deps.fill("buf_changed", "overlay", function(bufnr)
    local ctx = entered[bufnr]
    if ctx then
      ctx.overlay:buf_changed(bufnr)
    end
  end)

  deps.fill("focus_gained", "session_refresh", function()
    local session = current()
    if session then
      session:refresh("focus")
    end
  end)

  deps.review_command("refresh", function(_, session)
    context_of(session)
    session:refresh("manual")
  end)

  deps.lookout_command("log", function()
    local _, ports = deps.session_for(vim.fn.getcwd())
    log_view.open(process.entries(), cfg, ports and ports.log.notes() or {})
  end)

  deps.status("overlay", function()
    local bufnr = vim.api.nvim_get_current_buf()
    local ctx = entered[bufnr]
    return ctx and ctx.overlay:status(bufnr) or ""
  end)

  local keys, map = cfg.keys, KEYS.map
  KEYS.unmap_earlier()
  map(keys.next_pr, function()
    overlay_view.jump(0, 1, vim.v.count1)
  end, "next PR region")
  map(keys.prev_pr, function()
    overlay_view.jump(0, -1, vim.v.count1)
  end, "previous PR region")
  ---The current buffer and its context, entered now if no BufEnter reached it; nil, said in one line, when the
  ---current directory is gone.
  ---@return integer bufnr
  ---@return lookout.wiring.Context?
  local function pressed()
    local bufnr = vim.api.nvim_get_current_buf()
    if not entered[bufnr] then
      enter(bufnr)
    end
    if not entered[bufnr] then
      say(("lookout: the current directory %s does not exist"):format(vim.fn.getcwd()))
    end
    return bufnr, entered[bufnr]
  end

  map(keys.peek, function()
    local bufnr, ctx = pressed()
    if not ctx then
      return
    end
    local line = vim.api.nvim_win_get_cursor(0)[1]
    local peeks = peeks_at(ctx.overlay, bufnr, line, 1)
    if #peeks == 0 then
      return say(overlay_core.nothing_found(("line %d"):format(line), ctx.overlay:knowledge(bufnr), deps.now()))
    end
    show(marked_path(ctx, bufnr), peeks)
  end, "peek the PRs on the line")
  map(keys.picker, function()
    local bufnr, ctx = pressed()
    if not ctx then
      return
    end
    local entries = ctx.overlay:touching(bufnr)
    if #entries == 0 then
      local snap = ctx.snapshot(bufnr)
      return say(overlay_core.nothing_found(snap and snap.path or "this file", ctx.overlay:knowledge(bufnr), deps.now()))
    end
    local path = marked_path(ctx, bufnr)
    local peeks = {} ---@type table<integer, lookout.Peek[]>  by PR number, each PR marking a line (not every touching one)
    for number, at in pairs(first_marks(ctx.overlay, bufnr)) do
      peeks[number] = peeks_at(ctx.overlay, bufnr, at.line, at.place)
    end
    pick.pick(entries, {}, function(entry)
      if not entry then
        return
      elseif not peeks[entry.pr.number] then
        return say(("lookout: PR #%d has no marked line in this file"):format(entry.pr.number))
      end
      show(path, peeks[entry.pr.number])
    end)
  end, "pick a PR touching the file")
  map(keys.toggle_virt_text, function()
    virt_text = not virt_text
    for _, ctx in pairs(contexts) do
      ctx.overlay:labels_changed()
    end
  end, "toggle the labels")
end

return M
