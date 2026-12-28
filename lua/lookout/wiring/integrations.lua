-- wiring/integrations: relay.nvim in review tabs (AD-1, AD-10; FR-151 to FR-153). attach(deps) gives
-- relay's own selection keys PR-aware sends in a review tab's file buffers and thread floats, through
-- shell/relay's buffer-local shadows; core/relay_item builds every byte that reaches the agent. Without
-- relay nothing is mapped and nothing is said (shell/relay finds relay at each attach). No text from an
-- agent comes back: nothing here drafts, posts or writes (FR-153, INV-2).
--
-- Which buffers carry the shadows, decided for the buffer the cursor enters (BufEnter), for the current
-- buffer of the window the cursor enters (WinEnter: a tab switch into a window showing the buffer just
-- left fires no BufEnter, and the shadows are buffer-local, so a real file open in the review tab and in
-- another is decided again on each side) and after the pane shows a file (User LookoutReviewChanged
-- "file"):
--   * the review tab's pane, either side (ReviewParts.pane.place names its path and GitHub's side, which
--     core/relay_item.relay_side, the one pure mapping, names as relay's base or head): a saved real
--     file sends relay's ref to the file the buffer holds, named as relay names files (real paths,
--     relative under Neovim's cwd, absolute elsewhere, as in a private checkout), an unsaved one its
--     lines as text; a read-only file its origin, naming the commit shown, and diff. Not in a
--     narrowed view, whose object buffers show another commit than the target's. A view narrowed to the
--     target's own head keeps them; its base side names that view's base and sends the plain lines.
--   * a float of the review tab whose lines are the markdown of the tab's GitHub threads (the peek, K;
--     the thread view): the thread the selection starts in, its comments attributed (NFR-012).
--   * any other buffer that carried shadows loses them, so a real file that left its review is relay's
--     own again.
-- What a press sends is read at the press: the tab's target (fresh after R), the pane's path and side,
-- the selected lines. A read-only selection's diff block holds the hunks of the target's diff (git's,
-- -U0, every file, renames found) that overlap the range on its side, else the lines as unchanged
-- context. That diff is read through the Session's ObjectStore at the first press on the target, and the
-- Session keeps its latest read (a DiffRead: pending, then done with its answer) for the next presses,
-- read again once it failed (a branch's base side, diffed against the working tree, is read at each
-- press); the press waits for it on the event loop, at most the git and fetch
-- timeouts, since relay takes what it sends at once. A failed or late read, or a wait broken off with Ctrl-C,
-- is raised as its error line: relay's key sends nothing then.
--
-- Every rule these choices follow is pure and lives in the core: the relay side, the overlapping hunks
-- and the root commit's diff in core/relay_item, the threads a float shows and the selected one in
-- core/threads, a target's kind, side commits and diff key in core/target. This module only reads
-- (buffers, windows, the diff), builds the sources and decides which buffers carry the shadows.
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
local relay = require("lookout.shell.relay")
local wait = require("lookout.shell.wait")

local M = {}

local EVENT = "LookoutReviewChanged"
---shell/relay's shadows carry desc "lookout: " .. relay's own desc, which starts "relay: ".
local SHADOW_DESC = "lookout: relay: "
local SHADOW_MODES = { "n", "x" }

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

---A path with its symlinks resolved, as relay resolves the files and the directory it names.
---@param path string
---@return string
local function real(path)
  return vim.uv.fs_realpath(path) or vim.fs.normalize(path)
end

---The selected lines of the real file buffer `bufnr` holds.
---@param bufnr integer
---@param range lookout.LineRange
---@param selected string[]
---@return lookout.RelayFileSelection
local function file_selection(bufnr, range, selected)
  local name = vim.api.nvim_buf_get_name(bufnr)
  local stat = vim.uv.fs_stat(name)
  return {
    kind = "file",
    path = relay_item.display_path(real(name), real(vim.fn.getcwd())),
    saved = not vim.bo[bufnr].modified and stat ~= nil and stat.type == "file",
    filetype = vim.bo[bufnr].filetype,
    range = range,
    lines = selected,
  }
end

---Removes the shadows of relay's keys from `bufnr` (found by shell/relay's desc).
---@param bufnr integer
local function unshadow(bufnr)
  for _, mode in ipairs(SHADOW_MODES) do
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, mode)) do
      if type(m.desc) == "string" and vim.startswith(m.desc, SHADOW_DESC) then
        vim.keymap.del(mode, m.lhs, { buffer = bufnr })
      end
    end
  end
end

---@param deps lookout.WiringDeps
function M.attach(deps)
  local timeouts = deps.config.timeouts
  local held = {} ---@type lookout.ReviewParts[]  every Session's parts, as built
  local kept = {} ---@type table<lookout.Session, { key: string, read: lookout.wiring.integrations.DiffRead }>  each Session's latest diff read
  local shadowed = {} ---@type table<integer, true>  buffers given shadows

  deps.reviews.on_parts(function(parts)
    held[#held + 1] = parts
  end)

  ---The parts whose Review holds tab `tab`, and the tab's handle.
  ---@param tab integer
  ---@return lookout.ReviewParts?, lookout.ReviewHandle?
  local function review_of(tab)
    for _, parts in ipairs(held) do
      local h = parts.review:handle(tab)
      if h then
        return parts, h
      end
    end
    return nil
  end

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
  ---side shows (nil: a root commit has none). Raises the read's error line.
  ---@param parts lookout.ReviewParts
  ---@param target lookout.ReviewTarget
  ---@param path lookout.RepoPath
  ---@param file string[]   the file's lines: a root commit's diff
  ---@return lookout.PrHunk[] hunks
  ---@return lookout.Sha? base
  local function hunks_of(parts, target, path, file)
    if target.kind == "commit" and not target.parent then
      return relay_item.all_added(file)
    end
    local read = span_read(parts, target)
    local ms = timeouts.git_ms + timeouts.fetch_ms
    local ended = wait(ms, function()
      return read.state().kind == "done"
    end)
    local state = read.state()
    if state.kind == "pending" and ended == "interrupted" then
      error("lookout: the wait for the review's diff was interrupted: nothing was sent", 0)
    elseif state.kind == "pending" then
      error(("lookout: the review's diff gave no answer within %d ms: nothing was sent"):format(ms), 0)
    elseif not state.answer.ok then
      error(result.describe(state.answer.error), 0)
    end
    local span = state.answer.value ---@type lookout.wiring.integrations.SpanDiff
    for _, d in ipairs(span.files) do
      if d.path == path then
        return d.hunks, span.base
      end
    end
    return {}, span.base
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

  ---What a press in the pane buffer `bufnr` of `tab` sends, read at the press.
  ---@param tab integer
  ---@param bufnr integer
  ---@return lookout.RelaySource
  local function pane_source(tab, bufnr)
    return function(range)
      local parts, h = review_of(tab)
      local place = parts and parts.pane.place(tab)
      if not (parts and h and place) then
        error("lookout: this buffer left its review: nothing was sent", 0)
      end
      local context = relay_item.context(h.target, place.path)
      local side = relay_item.relay_side(place.side)
      local selected = vim.api.nvim_buf_get_lines(bufnr, range.first - 1, range.last, false)
      local object = object_buf.object_of(bufnr)
      if side == "head" and object == nil then
        return { context = context, selection = file_selection(bufnr, range, selected) }
      end
      -- read before the wait, which may let the pane draw its file again in new buffers
      local file = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local hunks, base = hunks_of(parts, h.target, place.path, file)
      if side == "base" and place.base ~= base then
        hunks = {} -- a narrowed view's own base: the target's hunks count another commit's lines
      end
      return {
        context = context,
        selection = {
          kind = "object",
          side = side,
          commit = object and object.sha or place.base,
          range = range,
          diff = relay_item.relay_diff(hunks, side, range, selected),
        },
      }
    end
  end

  ---What a press in the thread float `bufnr` of `h`'s tab sends, read at the press: the thread the selection starts
  ---in, as the float shows it. The float is drawn again when a reply posts; the threads can also be read again with
  ---it left as it was, so those it showed when it was entered are looked through too. Nil when it shows none now.
  ---@param bufnr integer
  ---@param h lookout.ReviewHandle
  ---@return lookout.RelaySource?
  local function thread_source(bufnr, h)
    local entered = h.state:threads()
    ---@return lookout.core.threads.ShownThread[]
    local function shown()
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local now = threads.shown_threads(lines, h.state:threads())
      return #now > 0 and now or threads.shown_threads(lines, entered)
    end
    if #shown() == 0 then
      return nil
    end
    return function(range)
      local t = threads.thread_at(shown(), range.first)
      if not t then
        error("lookout: this float's thread changed since it was drawn: nothing was sent; open it again", 0)
      end
      return { context = relay_item.context(h.target, t.path), selection = threads.thread_selection(t) }
    end
  end

  ---The source of relay's keys in the current buffer `bufnr`, or nil when it is no review file or
  ---thread float of the current tab.
  ---@param bufnr integer
  ---@return lookout.RelaySource?
  local function source_for(bufnr)
    local tab = vim.api.nvim_get_current_tabpage()
    local parts, h = review_of(tab)
    if not (parts and h) then
      return nil
    end
    local win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      if not (review_target.is_pr(h.target) and vim.b[bufnr].lookout_safe) then
        return nil
      end
      return thread_source(bufnr, h)
    end
    local place = parts.pane.place(tab)
    if not (place and place.win == win and vim.api.nvim_win_get_buf(win) == bufnr) then
      return nil
    end
    return shows_target(tab, h.target, place.path, relay_item.relay_side(place.side)) and pane_source(tab, bufnr) or nil
  end

  ---Shadows relay's keys in the current buffer when it is a review file or thread float, else removes
  ---the shadows it carried.
  local function decide()
    local bufnr = vim.api.nvim_get_current_buf()
    local source = source_for(bufnr)
    if source then
      shadowed[bufnr] = true
      relay.attach(bufnr, source)
    elseif shadowed[bufnr] then
      shadowed[bufnr] = nil
      unshadow(bufnr)
    end
  end

  deps.on_buf("BufEnter", decide) -- the entered buffer is the current one

  vim.api.nvim_create_autocmd("WinEnter", {
    group = deps.augroup,
    desc = "lookout: relay's keys in the buffer of the entered window",
    callback = decide,
  })

  vim.api.nvim_create_autocmd("User", {
    group = deps.augroup,
    pattern = EVENT,
    desc = "lookout: relay's keys in the file the pane shows",
    callback = function(args)
      local data = args.data or {}
      if data.what == "file" and data.tab == vim.api.nvim_get_current_tabpage() then
        decide()
      end
    end,
  })
end

return M
