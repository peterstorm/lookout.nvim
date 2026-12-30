-- wiring/integrations: relay.nvim in review tabs (AD-1, ADR-0036; FR-151 to FR-153). attach(deps) offers relay
-- a source (shell/relay) for the review tab's file buffers and thread floats, each time a buffer of a review
-- tab is entered, since relay may load late. relay asks it on each send and basket add, by key, command or Lua, and
-- core/relay_item builds every byte that reaches the agent. Without relay nothing is said. No text from an
-- agent comes back: nothing here drafts, posts or writes (FR-153, INV-2).
--
-- What a send from the current window's buffer gives, all of it read at the send:
--   * the review tab's pane, either side (ReviewParts.pane.place names its path and GitHub's side, which
--     core/relay_item.relay_side, the one pure mapping, names as relay's base or head): a saved real
--     file sends a reference to the file the buffer holds, which relay names for the agent, an unsaved one, or
--     one asked for as text, its text; a read-only file its origin, naming the commit shown, and diff. Not in a
--     narrowed view, whose object buffers show another commit than the target's. A view narrowed to the
--     target's own head keeps them; its base side names that view's base and sends the plain lines.
--   * a float of the review tab whose lines are the markdown of the tab's GitHub threads (the peek, K;
--     the thread view): the thread the selection starts in, its comments attributed (NFR-012).
--   * any other buffer is relay's own.
-- A read-only selection's diff block holds the hunks of the target's diff (git's,
-- -U0, every file, renames found) that overlap the range on its side, else the lines as unchanged
-- context. That diff is read through the Session's ObjectStore at the first send on the target, and the
-- Session keeps its latest read (a DiffRead: pending, then done with its answer) for the next ones,
-- read again once it failed (a branch's base side, diffed against the working tree, is read at each
-- send); the send waits for it on the event loop, at most the git and fetch timeouts, since relay asks
-- what to send at the press. A failed or late read, or a wait broken off with Ctrl-C, sends nothing, and relay
-- says why. A defect does the same, and is logged.
--
-- Every rule these choices follow is pure and lives in the core: the relay side, the overlapping hunks
-- and the root commit's diff in core/relay_item, the threads a float shows and the selected one in
-- core/threads, a target's kind, side commits and diff key in core/target. This module only reads
-- (buffers, windows, the diff) and decides which buffers are a review's.
--
-- The vim-fugitive bridge is not attached here: shell/object_buf opens fugitive's object buffers itself,
-- and wiring/history attaches blame-to-PR in fugitive's blame buffers (shell/fugitive.attach_blame,
-- answered by History:blame_commit).

local need = require("lookout.core.object_need")
local relay_item = require("lookout.core.relay_item")
local result = require("lookout.core.result")
local review_target = require("lookout.core.target")
local threads = require("lookout.core.threads")
local object_buf = require("lookout.shell.object_buf")
local ports_mod = require("lookout.shell.ports")
local relay = require("lookout.shell.relay")
local wait = require("lookout.shell.wait")

local M = {}

---A target's whole diff and the commit its base side shows: a PR's merge base, not its base branch's tip.
---@class lookout.wiring.integrations.SpanDiff
---@field base lookout.Sha
---@field files lookout.FileDiff[]

---Where a diff read is: still waiting for git, or done with its answer.
---@alias lookout.wiring.integrations.DiffReadState
---| { kind: "pending" }
---| { kind: "done", answer: lookout.Result }   Result<lookout.wiring.integrations.SpanDiff>

---A diff read, built only by M.diff_read: `state()` tells where it is. Only the read's own answer settles
---it; nothing outside it can.
---@class lookout.wiring.integrations.DiffRead
---@field state fun(): lookout.wiring.integrations.DiffReadState

---Reads `target`'s whole diff (-U0) through `objects`.
---@param objects lookout.ObjectStore
---@param target lookout.ReviewTarget
---@param cb lookout.Callback<lookout.wiring.integrations.SpanDiff>
local function read_diff(objects, target, cb)
  ---@param reads lookout.ObjectReads
  ---@param base lookout.Sha
  ---@param head lookout.Sha?   nil: the working tree
  local function diff_from(reads, base, head)
    reads.diff(base, head, {}, 0, function(files)
      cb(files.ok and result.ok({ base = base, files = files.value }) or files)
    end)
  end
  if review_target.is_pr(target) then
    local reads = objects:reads(need.pr(target.pr.number))
    return reads.merge_base(target.pr.base_oid, target.pr.head_oid, function(base)
      if not base.ok then
        return cb(base)
      end
      diff_from(reads, base.value, target.pr.head_oid)
    end)
  end
  local sides = review_target.side_commits(target)
  local base = assert(sides.base, "a root commit's diff is read from its lines")
  local wanted = need.oids({ sides.head or base, base })
  if not wanted.ok then
    return cb(wanted)
  end
  diff_from(objects:reads(wanted.value), base, sides.head)
end

---Starts reading `target`'s whole diff (-U0) through `objects`: pending until its answer comes (at once
---when the objects cannot be named), then done with it.
---@param objects lookout.ObjectStore
---@param target lookout.ReviewTarget
---@return lookout.wiring.integrations.DiffRead
function M.diff_read(objects, target)
  local state = { kind = "pending" } ---@type lookout.wiring.integrations.DiffReadState
  read_diff(objects, target, function(answer)
    state = { kind = "done", answer = answer }
  end)
  return {
    state = function()
      return state
    end,
  }
end

---Whether a read is done with a failure: a read to start again, never to keep.
---@param read lookout.wiring.integrations.DiffRead
---@return boolean
local function failed(read)
  local state = read.state()
  return state.kind == "done" and not state.answer.ok
end

---A path with its symlinks resolved, as relay resolves the files it names.
---@param path string
---@return string
local function real(path)
  return vim.uv.fs_realpath(path) or vim.fs.normalize(path)
end

---The selection in the real file `press.bufnr` holds.
---@param press lookout.RelayPress
---@return lookout.RelayFileSelection
local function file_selection(press)
  local bo, name = vim.bo[press.bufnr], vim.api.nvim_buf_get_name(press.bufnr)
  local stat = vim.uv.fs_stat(name)
  local saved = not bo.modified and stat ~= nil and stat.type == "file"
  return {
    kind = "file",
    path = real(name),
    filetype = bo.filetype,
    range = press.range,
    content = saved and not press.inline and { kind = "on_disk" } or { kind = "inline", text = press.text, unsaved = not saved },
  }
end

---@param deps lookout.WiringDeps
function M.attach(deps)
  local timeouts = deps.config.timeouts
  local kept = {} ---@type table<lookout.Session, { key: string, read: lookout.wiring.integrations.DiffRead }>  each Session's latest diff read
  local entered ---@type { bufnr: integer, threads: lookout.Thread[] }?  the thread float entered last, with the tab's threads then

  ---The diff of `target`'s span: the Session's latest read when it is of that span and has not failed,
  ---else one started now, kept in its place unless it is a branch's (against the working tree).
  ---@param parts lookout.ReviewParts
  ---@param target lookout.ReviewTarget
  ---@return lookout.wiring.integrations.DiffRead
  local function span_read(parts, target)
    local session, key = parts.session, review_target.diff_key(target)
    local latest = kept[session]
    if key and latest and latest.key == key and not failed(latest.read) then
      return latest.read
    end
    local read = M.diff_read(session:objects(), target)
    kept[session] = key and { key = key, read = read } or nil
    return read
  end

  ---The hunks of `path` in `target`'s diff, waited for on the event loop, and the commit the diff's base
  ---side shows (nil: a root commit has none); or nil and why there are none to send.
  ---@param parts lookout.ReviewParts
  ---@param target lookout.ReviewTarget
  ---@param path lookout.RepoPath
  ---@param file string[]   the file's lines: a root commit's diff
  ---@return { hunks: lookout.PrHunk[], base: lookout.Sha? }?
  ---@return string? why
  local function hunks_of(parts, target, path, file)
    if target.kind == "commit" and not target.parent then
      return { hunks = relay_item.all_added(file) }
    end
    local read = span_read(parts, target)
    local ms = timeouts.git_ms + timeouts.fetch_ms
    local ended = wait(ms, function()
      return read.state().kind == "done"
    end)
    local state = read.state()
    if state.kind == "pending" and ended == "interrupted" then
      return nil, "the wait for the review's diff was interrupted"
    elseif state.kind == "pending" then
      return nil, ("the review's diff gave no answer within %d ms"):format(ms)
    elseif not state.answer.ok then
      return nil, result.reason(state.answer.error)
    end
    local span = state.answer.value ---@type lookout.wiring.integrations.SpanDiff
    for _, d in ipairs(span.files) do
      if d.path == path then
        return { hunks = d.hunks, base = span.base }
      end
    end
    return { hunks = {}, base = span.base }
  end

  ---Whether the pane of `tab`, showing `path`, shows the target's own `side`: not a narrowed view's
  ---commit, not a root commit's missing base.
  ---@param tab integer
  ---@param target lookout.ReviewTarget
  ---@param path lookout.RepoPath
  ---@param side lookout.RelaySide
  ---@return boolean
  local function shows_target(tab, target, path, side)
    local commits = review_target.side_commits(target)
    if side == "base" and commits.base == nil then
      return false
    end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local object = object_buf.object_of(vim.api.nvim_win_get_buf(win))
      if object and object.path == path and object.sha ~= commits.head then
        return false
      end
    end
    return true
  end

  ---What a press in the review file `place` names sends.
  ---@param press lookout.RelayPress
  ---@param parts lookout.ReviewParts
  ---@param target lookout.ReviewTarget
  ---@param place lookout.PanePlace
  ---@return lookout.RelaySend?
  ---@return string? why
  local function file_send(press, parts, target, place)
    local context, range = relay_item.context(target, place.path), press.range
    local side = relay_item.relay_side(place.side)
    local object = object_buf.object_of(press.bufnr)
    if side == "head" and object == nil then
      return { context = context, selection = file_selection(press) }
    end
    -- read before the wait, which may let the pane draw its file again in new buffers
    local file = vim.api.nvim_buf_get_lines(press.bufnr, 0, -1, false)
    local span, why = hunks_of(parts, target, place.path, file)
    if span == nil then
      return nil, why
    end
    -- a narrowed view's own base: the target's hunks count another commit's lines
    local hunks = (side == "base" and place.base ~= span.base) and {} or span.hunks
    return {
      context = context,
      selection = {
        kind = "object",
        side = side,
        commit = object and object.sha or place.base,
        range = range,
        diff = relay_item.relay_diff(hunks, side, range, vim.list_slice(file, range.first, range.last)),
      },
    }
  end

  ---What a press in a float of `h`'s tab sends: the thread the selection starts in, as the float shows it; nil
  ---alone when the float shows none. The float is drawn again when a reply posts; the threads can also be read
  ---again with it left as it was, so those the tab had when it was entered are looked through too.
  ---@param press lookout.RelayPress
  ---@param h lookout.ReviewHandle
  ---@return lookout.RelaySend?
  ---@return string? why
  local function thread_send(press, h)
    local lines = vim.api.nvim_buf_get_lines(press.bufnr, 0, -1, false)
    local shown = threads.shown_threads(lines, h.state:threads())
    if #shown == 0 and entered and entered.bufnr == press.bufnr then
      shown = threads.shown_threads(lines, entered.threads)
    end
    if #shown == 0 then
      return nil
    end
    local t = threads.thread_at(shown, press.range.first)
    if not t then
      return nil, "this float's thread changed since it was drawn; open it again"
    end
    return { context = relay_item.context(h.target, t.path), selection = threads.thread_selection(t) }
  end

  ---Whether the current window is one of lookout's floats over a PR's review `h`.
  ---@param bufnr integer   the window's
  ---@param h lookout.ReviewHandle
  ---@return boolean
  local function in_pr_float(bufnr, h)
    local float = vim.api.nvim_win_get_config(0).relative ~= ""
    return float and review_target.is_pr(h.target) and vim.b[bufnr].lookout_safe ~= nil
  end

  ---What a press sends in the review `parts` and `h` of the current tab; nil alone for a buffer that is none of
  ---the review's.
  ---@param press lookout.RelayPress
  ---@param parts lookout.ReviewParts
  ---@param h lookout.ReviewHandle
  ---@return lookout.RelaySend?
  ---@return string? why
  local function review_send(press, parts, h)
    if in_pr_float(press.bufnr, h) then
      return thread_send(press, h)
    end
    local tab = vim.api.nvim_get_current_tabpage()
    local place = parts.pane.place(tab)
    if not (place and place.win == vim.api.nvim_get_current_win()) then
      return nil
    end
    if not shows_target(tab, h.target, place.path, relay_item.relay_side(place.side)) then
      return nil
    end
    return file_send(press, parts, h.target, place)
  end

  ---@type lookout.RelaySource
  local function source(press)
    local parts, h = deps.reviews.of_tab(vim.api.nvim_get_current_tabpage())
    if not (parts and h and press.bufnr == vim.api.nvim_get_current_buf()) then
      return nil
    end
    local send, why
    local ran, trace = xpcall(function()
      send, why = review_send(press, parts, h)
    end, debug.traceback)
    if not ran then
      ports_mod.line_log(parts.ports.log)(tostring(trace))
      return nil, "lookout failed; see :Lookout log"
    end
    return send, why
  end

  local bridge = relay.new(deps.notify)
  deps.on_buf("BufEnter", function(bufnr)
    local _, h = deps.reviews.of_tab(vim.api.nvim_get_current_tabpage())
    if h == nil then
      return
    end
    bridge.offer(source)
    if in_pr_float(bufnr, h) then
      entered = { bufnr = bufnr, threads = h.state:threads() }
    end
  end)
end

return M
