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
--     relay_side(side), the one pure mapping, names as relay's base or head): a real file
--     sends relay's ref; a read-only file its origin and diff. Not in a narrowed view, whose object
--     buffers show another commit than the target's.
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
-- timeouts, since relay takes what it sends at once. A failed or late read is raised as its error line:
-- relay's key sends nothing then.
--
-- The vim-fugitive bridge is not attached here: shell/object_buf opens fugitive's object buffers itself,
-- and wiring/history attaches blame-to-PR in fugitive's blame buffers (shell/fugitive.attach_blame,
-- answered by History:blame_commit).

local need = require("lookout.core.object_need")
local relay_item = require("lookout.core.relay_item")
local result = require("lookout.core.result")
local text = require("lookout.core.text")
local threads = require("lookout.core.threads")
local object_buf = require("lookout.shell.object_buf")
local relay = require("lookout.shell.relay")

local M = {}

local EVENT = "LookoutReviewChanged"
---shell/relay's shadows carry desc "lookout: " .. relay's own desc, which starts "relay: ".
local SHADOW_DESC = "lookout: relay: "
local SHADOW_MODES = { "n", "x" }
---What thread_view's peek puts between two threads.
local THREAD_SEPARATOR = { "", "---", "" }

-- Pure -----------------------------------------------------------------------------------------------------

---The side relay names for each pane side: GitHub's LEFT shows the base, RIGHT the head.
---@type table<lookout.Side, lookout.RelaySide>
local RELAY_SIDE = { LEFT = "base", RIGHT = "head" }

---The relay side a pane side shows. Total over lookout.Side; any other value is a programming error,
---raised.
---@param side lookout.Side
---@return lookout.RelaySide
function M.relay_side(side)
  return (assert(RELAY_SIDE[side], "a pane side is LEFT or RIGHT"))
end

---The lines `hunk` covers on `side`, as a range to test overlap against. A hunk with no line on that side
---sits between its start line and the next one, so it covers both.
---@param hunk lookout.PrHunk
---@param side lookout.RelaySide
---@return integer first, integer last
local function hunk_span(hunk, side)
  local start, count
  if side == "head" then
    start, count = hunk.new_start, hunk.new_count
  else
    start, count = hunk.old_start, hunk.old_count
  end
  if count == 0 then
    return math.max(start, 1), start + 1
  end
  return start, start + count - 1
end

---git's `-U<n>` side of a hunk header: `<start>` for one line, `<start>,<count>` otherwise.
---@param start integer
---@param count integer
---@return string
local function header_side(start, count)
  return count == 1 and tostring(start) or ("%d,%d"):format(start, count)
end

---A -U0 hunk as unified-diff lines: its `@@` header, the removed lines, then the added ones.
---@param hunk lookout.PrHunk
---@return string[]
local function unified(hunk)
  local out = {
    ("@@ -%s +%s @@"):format(header_side(hunk.old_start, hunk.old_count), header_side(hunk.new_start, hunk.new_count)),
  }
  for _, line in ipairs(hunk.old_lines) do
    out[#out + 1] = "-" .. line
  end
  for _, line in ipairs(hunk.new_lines) do
    out[#out + 1] = "+" .. line
  end
  return out
end

---What a read-only selection's diff block holds (lookout.RelayDiff): the hunks overlapping `range` on
---`side`, else the selected lines as unchanged context lines.
---@param hunks lookout.PrHunk[]
---@param side lookout.RelaySide
---@param range lookout.LineRange
---@param selected string[]   the buffer's lines in `range`
---@return lookout.RelayDiff
local function relay_diff(hunks, side, range, selected)
  local lines = {}
  for _, hunk in ipairs(hunks) do
    local first, last = hunk_span(hunk, side)
    if first <= range.last and range.first <= last then
      vim.list_extend(lines, unified(hunk))
    end
  end
  if #lines > 0 then
    return { kind = "hunks", lines = lines }
  end
  return {
    kind = "unchanged",
    lines = vim.tbl_map(function(l)
      return " " .. l
    end, selected),
  }
end

---A root commit's diff of a file: every line added, one hunk.
---@param lines string[]
---@return lookout.PrHunk[]
local function all_added(lines)
  return { { old_start = 0, old_count = 0, new_start = 1, new_count = #lines, old_lines = {}, new_lines = lines } }
end

---Lines `lines` holds from `at` on equal `want`.
---@param lines string[]
---@param at integer
---@param want string[]
---@return boolean
local function holds_at(lines, at, want)
  return #want > 0 and vim.deep_equal(vim.list_slice(lines, at, at + #want - 1), want)
end

---A thread a float shows and the float's lines it spans.
---@class lookout.wiring.integrations.ShownThread
---@field thread lookout.Thread
---@field first integer
---@field last integer

---The threads a float shows, in order, when its lines are exactly their markdown as it is put on screen
---(each line sanitized) joined by THREAD_SEPARATOR: the peek's several threads, the thread view's one.
---Empty when any line is no thread's.
---@param lines string[]
---@param candidates lookout.Thread[]
---@return lookout.wiring.integrations.ShownThread[]
local function shown_threads(lines, candidates)
  local shown, at = {}, 1
  while at <= #lines do
    local found
    for _, t in ipairs(candidates) do
      local md = vim.tbl_map(text.sanitize, threads.markdown(t))
      if holds_at(lines, at, md) then
        found = { thread = t, first = at, last = at + #md - 1 }
        break
      end
    end
    if not found then
      return {}
    end
    shown[#shown + 1] = found
    at = found.last + 1
    if at <= #lines then
      if not holds_at(lines, at, THREAD_SEPARATOR) then
        return {}
      end
      at = at + #THREAD_SEPARATOR
    end
  end
  return shown
end

---The thread a selection starting at `line` is in: the last one starting at or above it.
---@param shown lookout.wiring.integrations.ShownThread[]   non-empty
---@param line integer
---@return lookout.Thread
local function thread_at(shown, line)
  local pick = shown[1]
  for _, s in ipairs(shown) do
    if s.first <= line then
      pick = s
    end
  end
  return pick.thread
end

---The RelayThreadSelection of a thread: its opener and every reply, as GitHub returned them.
---@param t lookout.Thread
---@return lookout.RelayThreadSelection
local function thread_selection(t)
  local function quote(c)
    return { author = c.author, body = c.body }
  end
  return {
    kind = "thread",
    anchor = t.anchor,
    opener = quote(t.comments[1]),
    replies = vim.tbl_map(quote, vim.list_slice(t.comments, 2)),
  }
end

---The ReviewTarget kinds that review a PR: each carries `pr`, and its diff runs from the merge base.
---@type table<lookout.ReviewTargetKind, true>
local PR_KINDS = { open_pr = true, merged_pr = true, closed_pr = true }

---Whether `target` reviews a PR, by its kind; a kind outside lookout.ReviewTarget's closed set is a
---defect, raised.
---@param target lookout.ReviewTarget
---@return boolean
local function is_pr(target)
  local kind = target.kind
  if PR_KINDS[kind] then
    return true
  elseif kind == "commit" or kind == "since_last_look" or kind == "branch" then
    return false
  end
  error(("wiring/integrations: a ReviewTarget kind outside the closed set: %s"):format(tostring(kind)), 2)
end

---The commit each side of a target shows (nil: that side is the working tree, or a root commit's missing
---base). Its diff runs from base to head, a PR's from their merge base. A narrowed view's object buffer
---shows another commit than `head`.
---@param target lookout.ReviewTarget
---@return { head: lookout.Sha?, base: lookout.Sha? }
local function side_commits(target)
  if is_pr(target) then
    return { head = target.pr.head_oid, base = target.pr.base_oid }
  elseif target.kind == "commit" then
    return { head = target.sha, base = target.parent }
  elseif target.kind == "since_last_look" then
    return { head = target.to, base = target.from }
  end
  return { base = target.merge_base } -- a branch, diffed against the working tree
end

---What a target's diff is kept under: its span. Nil for a branch's, diffed against the working tree.
---@param target lookout.ReviewTarget
---@return string?
local function diff_key(target)
  local sides = side_commits(target)
  if sides.head == nil then
    return nil
  end
  return (is_pr(target) and "%s...%s" or "%s..%s"):format(sides.base, sides.head)
end

-- Shell ------------------------------------------------------------------------------------------------------

---Where a diff read is: still waiting for git, or done with its answer.
---@alias lookout.wiring.integrations.DiffReadState
---| { kind: "pending" }
---| { kind: "done", answer: lookout.Result }   Result<lookout.FileDiff[]>

---A diff read, built only by M.diff_read: `state()` tells where it is. Only the read's own answer settles
---it; nothing outside it can.
---@class lookout.wiring.integrations.DiffRead
---@field state fun(): lookout.wiring.integrations.DiffReadState

---Reads `target`'s whole diff (-U0) through `objects`.
---@param objects lookout.ObjectStore
---@param target lookout.ReviewTarget
---@param cb lookout.Callback<lookout.FileDiff[]>
local function read_diff(objects, target, cb)
  if is_pr(target) then
    local reads = objects:reads(need.pr(target.pr.number))
    return reads.merge_base(target.pr.base_oid, target.pr.head_oid, function(base)
      if not base.ok then
        return cb(base)
      end
      reads.diff(base.value, target.pr.head_oid, {}, 0, cb)
    end)
  end
  local sides = side_commits(target)
  local base = assert(sides.base, "a root commit's diff is read from its lines")
  local wanted = need.oids({ sides.head or base, base })
  if not wanted.ok then
    return cb(wanted)
  end
  objects:reads(wanted.value).diff(base, sides.head, {}, 0, cb)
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
    local session, key = parts.session, diff_key(target)
    local latest = kept[session]
    if key and latest and latest.key == key and not failed(latest.read) then
      return latest.read
    end
    local read = M.diff_read(session:objects(), target)
    kept[session] = key and { key = key, read = read } or nil
    return read
  end

  ---The hunks of `path` in `target`'s diff, waited for on the event loop. Raises the read's error line.
  ---@param parts lookout.ReviewParts
  ---@param target lookout.ReviewTarget
  ---@param path lookout.RepoPath
  ---@param file string[]   the file's lines: a root commit's diff
  ---@return lookout.PrHunk[]
  local function hunks_of(parts, target, path, file)
    if target.kind == "commit" and not target.parent then
      return all_added(file)
    end
    local read = span_read(parts, target)
    local ms = timeouts.git_ms + timeouts.fetch_ms
    vim.wait(ms, function()
      return read.state().kind == "done"
    end, 10)
    local state = read.state()
    if state.kind == "pending" then
      error(("lookout: the review's diff gave no answer within %d ms: nothing was sent"):format(ms), 0)
    elseif not state.answer.ok then
      error(result.describe(state.answer.error), 0)
    end
    for _, d in ipairs(state.answer.value) do
      if d.path == path then
        return d.hunks
      end
    end
    return {}
  end

  ---Whether the pane of `tab`, showing `path`, shows the target's own `side`: not a narrowed view's
  ---commit, not a root commit's missing base.
  ---@param tab integer
  ---@param target lookout.ReviewTarget
  ---@param path lookout.RepoPath
  ---@param side lookout.RelaySide
  ---@return boolean
  local function shows_target(tab, target, path, side)
    local commits = side_commits(target)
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
      local side = M.relay_side(place.side)
      local selected = vim.api.nvim_buf_get_lines(bufnr, range.first - 1, range.last, false)
      if side == "head" and object_buf.object_of(bufnr) == nil then
        return { context = context, selection = { kind = "file", range = range, lines = selected } }
      end
      -- read before the wait, which may let the pane draw its file again in new buffers
      local file = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local hunks = hunks_of(parts, h.target, place.path, file)
      return {
        context = context,
        selection = { kind = "object", side = side, range = range, diff = relay_diff(hunks, side, range, selected) },
      }
    end
  end

  ---What a press in a float showing `shown` of `target` sends: the thread the selection starts in.
  ---@param target lookout.ReviewTarget
  ---@param shown lookout.wiring.integrations.ShownThread[]
  ---@return lookout.RelaySource
  local function thread_source(target, shown)
    return function(range)
      local t = thread_at(shown, range.first)
      return { context = relay_item.context(target, t.path), selection = thread_selection(t) }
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
      if not (is_pr(h.target) and vim.b[bufnr].lookout_safe) then
        return nil
      end
      local shown = shown_threads(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), h.state:threads())
      return #shown > 0 and thread_source(h.target, shown) or nil
    end
    local place = parts.pane.place(tab)
    if not (place and place.win == win and vim.api.nvim_win_get_buf(win) == bufnr) then
      return nil
    end
    return shows_target(tab, h.target, place.path, M.relay_side(place.side)) and pane_source(tab, bufnr) or nil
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
