-- core/threads: GitHub review threads as the review tab shows them (FR-050, FR-051). Pure: threads and
-- placed drafts arrive as parameters. A thread renders as markdown; threads and placed drafts become the
-- gutter signs of a file (open, resolved, pending) that ]t / [t visit; K finds the threads on a line.
--
-- Signs and K live in the buffer that shows a path's head file, so only RIGHT-side lines count there:
-- a LEFT thread's or draft's numbers are the base file's, and signing them would mark different code. That
-- buffer may be a real file that moved on from the head: the pane draws each sign where its line is there now,
-- and at_line takes the same map, so K finds a thread where its sign is.
--
-- with_reply and with_resolved are the threads after GitHub answered one of mine; after_reply and forget_refused what
-- the document keeps of a reply's text (FR-051).
--
-- For relay (FR-152): shown_threads finds the threads a float shows from its lines, thread_at the one a
-- selection starts in, and thread_selection what is sent of it.

local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local text = require("lookout.core.text")

local M = {}

---What a peek puts between two threads.
local THREAD_SEPARATOR = { "", "---", "" }

---Where the thread is, as its header names it.
---@param t lookout.Thread
---@return string
local function where(t)
  local a = t.anchor
  if a.kind == "lines" then
    return ("%s:%s (%s)"):format(t.path, text.range(a.range), a.side)
  elseif a.kind == "file" then
    return t.path .. " (file)"
  end
  return ("%s:%s (outdated)"):format(t.path, text.range(a.original))
end

---Where a thread's floats say it is, and its state, e.g. "src/auth.lua:40 ● open", "src/auth.lua (file) ✓ resolved".
---@param t lookout.Thread
---@return string
function M.heading(t)
  local a, place = t.anchor, t.path
  if a.kind == "lines" then
    place = place .. ":" .. text.range(a.range)
  elseif a.kind == "outdated" then
    place = ("%s:%d (outdated)"):format(place, a.original.first)
  else
    place = place .. " (file)"
  end
  return text.single_line(text.sanitize(place .. (t.resolved and " ✓ resolved" or " ● open")))
end

---The reply area's title: its keys as configured, e.g. "reply  <C-s> send · <C-r> resolve · q close".
---@param keys table<string, string>
---@param resolved boolean
---@return string
function M.reply_title(keys, resolved)
  return text.key_title("reply", text.key_hints(keys, {
    { "send", "send" }, { "toggle_resolved", resolved and "unresolve" or "resolve" }, { "close", "close" },
  }))
end

---The threads on a line as one float shows them: titled by the first one's place and state, and by how many there
---are when there are more; their conversations with THREAD_SEPARATOR between two.
---@param list lookout.Thread[]   at least one
---@param markdown fun(t: lookout.Thread): string[]
---@return string title
---@return string[] lines
function M.peek(list, markdown)
  local lines = {}
  for i, t in ipairs(list) do
    if i > 1 then
      vim.list_extend(lines, THREAD_SEPARATOR)
    end
    vim.list_extend(lines, markdown(t))
  end
  local title = M.heading(list[1])
  return #list == 1 and title or ("%s · %d threads"):format(title, #list), lines
end

---What the reply area holding `held` becomes when a redraw says `area`; nil leaves it. Text the user typed there
---is never overwritten: a posted reply is cleared only while it still holds that reply, and an unsent one is put
---back only while it is blank.
---@param held string
---@param area lookout.ReplyArea
---@return string?
function M.reply_area(held, area)
  if area.kind == "posted" and held == area.text then
    return ""
  elseif area.kind == "restore" and not held:find("%S") then
    return area.text
  end
  return nil
end

---@param actor lookout.Actor
---@return string
local function byline(actor)
  return actor.kind == "user" and ("**@%s**"):format(actor.login) or "**unknown**"
end

---@param t lookout.Thread
---@return lookout.ThreadSignState
local function state_of(t)
  return t.resolved and "resolved" or "open"
end

---The conversation, oldest first: a header naming where the thread is and its state, then each comment
---under its author, separated by rules. Bodies keep their lines (CRLF or LF). Comments that were not read are
---counted at the end, with where to read them: the conversation never looks whole when it is not.
---@param t lookout.Thread
---@return string[]
function M.markdown(t)
  local out = { ("# %s · %s"):format(where(t), state_of(t)) }
  for i, c in ipairs(t.comments) do
    if i > 1 then
      vim.list_extend(out, { "", "---" })
    end
    vim.list_extend(out, { "", byline(c.author), "" })
    vim.list_extend(out, vim.split(c.body, "\r?\n"))
  end
  if t.unread then
    local more = t.unread == 1 and "1 more comment is" or ("%d more comments are"):format(t.unread)
    vim.list_extend(out, { "", "---", "", ("%s not shown here; read the thread on GitHub: %s"):format(more, t.comments[1].url) })
  end
  return out
end

---@param list lookout.Thread[]
---@param id string
---@return lookout.Thread?
function M.find(list, id)
  return vim.iter(list):find(function(t)
    return t.id == id
  end)
end

---The threads with the one named `id` having the fields `change` answers for it.
---@param list lookout.Thread[]
---@param id string
---@param change fun(t: lookout.Thread): table
---@return lookout.Thread[]
local function with(list, id, change)
  return vim.tbl_map(function(t)
    return t.id == id and vim.tbl_extend("force", t, change(t)) or t
  end, list)
end

---The threads with the reply `c` GitHub posted at the end of the one named `id`; as they are when a read of them
---brought it already.
---@param list lookout.Thread[]
---@param id string
---@param c lookout.ThreadComment
---@return lookout.Thread[]
function M.with_reply(list, id, c)
  return with(list, id, function(t)
    local held = vim.iter(t.comments):any(function(x)
      return x.id == c.id
    end)
    return held and {} or { comments = vim.list_extend(vim.list_slice(t.comments), { c }) }
  end)
end

---@param list lookout.Thread[]
---@param id string
---@param resolved boolean   as GitHub answered
---@return lookout.Thread[]
function M.with_resolved(list, id, resolved)
  return with(list, id, function()
    return { resolved = resolved }
  end)
end

---The edits that drop the text kept of a reply to the thread `id` that did not post; none when none is kept.
---@param doc lookout.ReviewDoc?   nil: none is loaded
---@param id string
---@return lookout.DocChange[]
function M.forget_refused(doc, id)
  return doc and review_doc.live_value(doc.refused, id) and { { kind = "delete_refused", id = id } } or {}
end

---The edits the answer `r` to the reply `text` leaves: the text of one that did not post is kept, with why, and one
---that did keeps none from earlier, which would be sent twice.
---@param doc lookout.ReviewDoc?   nil: none is loaded
---@param id string
---@param text string
---@param r lookout.Result<lookout.ThreadComment>
---@return lookout.DocChange[]
function M.after_reply(doc, id, text, r)
  if r.ok then
    return M.forget_refused(doc, id)
  end
  local reason = r.error.kind == "reply_refused" and r.error.reason or result.reason(r.error)
  return { { kind = "put_refused", refused = { id = id, text = text, reason = reason } } }
end

---The thread's lines in path's head file, or nil: another path, a file-level or outdated thread, or a
---LEFT thread (base lines).
---@param t lookout.Thread
---@param path lookout.RepoPath
---@return lookout.LineRange?
local function head_lines(t, path)
  local a = t.anchor
  if t.path == path and a.kind == "lines" and a.side == "RIGHT" then
    return a.range
  end
  return nil
end

---One sign per thread on the head lines of path (open or resolved) and one per placed, not outdated,
---RIGHT draft of path (pending), on its first line, ascending by line; on one line, threads come before
---drafts, each in the order given.
---@param threads lookout.Thread[]
---@param drafts lookout.PlacedDraft[]
---@param path lookout.RepoPath
---@return lookout.ThreadSign[]
function M.signs(threads, drafts, path)
  local signs = {}
  for _, t in ipairs(threads) do
    local r = head_lines(t, path)
    if r then
      signs[#signs + 1] = { line = r.first, state = state_of(t) }
    end
  end
  for _, p in ipairs(drafts) do
    local r = p.kind == "lines" and p.relocation.range -- nil when outdated
    if r and p.draft.path == path and p.draft.side == "RIGHT" then
      signs[#signs + 1] = { line = r.first, state = "pending" }
    end
  end
  -- table.sort is not stable: the index breaks ties, keeping the order above.
  local order = {}
  for i = 1, #signs do
    order[i] = i
  end
  table.sort(order, function(a, b)
    local la, lb = signs[a].line, signs[b].line
    return la < lb or (la == lb and a < b)
  end)
  return vim.tbl_map(function(i)
    return signs[i]
  end, order)
end

---The line ]t (dir 1) or [t (dir -1) moves to from line `from`: the nearest signed line strictly past
---it in that direction, or nil.
---@param signs lookout.ThreadSign[]
---@param from integer
---@param dir 1|-1
---@return integer?
function M.next_sign(signs, from, dir)
  local best
  for _, s in ipairs(signs) do
    if (s.line - from) * dir > 0 and (best == nil or (s.line - best) * dir < 0) then
      best = s.line
    end
  end
  return best
end

---The threads whose head lines of path hold `line`, in the order given (K).
---@param threads lookout.Thread[]
---@param path lookout.RepoPath
---@param line integer
---@param in_buffer (fun(line: integer): integer)?   where a head line is in the buffer `line` counts; nil: that buffer is the head
---@return lookout.Thread[]
function M.at_line(threads, path, line, in_buffer)
  local found = {}
  for _, t in ipairs(threads) do
    local r = head_lines(t, path)
    if r and in_buffer then
      r = { first = in_buffer(r.first), last = in_buffer(r.last) }
    end
    if r and r.first <= line and line <= r.last then
      found[#found + 1] = t
    end
  end
  return found
end

---How many threads are open and how many resolved, over every path and anchor.
---@param threads lookout.Thread[]
---@return { open: integer, resolved: integer }
function M.counts(threads)
  local n = { open = 0, resolved = 0 }
  for _, t in ipairs(threads) do
    local s = state_of(t)
    n[s] = n[s] + 1
  end
  return n
end

-- shown_threads, thread_at, thread_selection -------------------------------------------------------------

---Whether `lines` holds `want` from `at` on.
---@param lines string[]
---@param at integer
---@param want string[]   never empty: a thread's markdown has its header, and the separator is constant
---@return boolean
local function holds_at(lines, at, want)
  return vim.deep_equal(vim.list_slice(lines, at, at + #want - 1), want)
end

---A thread a float shows and the float's lines it spans.
---@class lookout.core.threads.ShownThread
---@field thread lookout.Thread
---@field first integer
---@field last integer

---The threads a float shows, in order, read off its lines: their markdown as it is put on screen (each
---line sanitized) joined by THREAD_SEPARATOR (the peek's several threads, the thread view's one). At each
---step the first candidate given whose lines match is taken, and no other is tried later: so of two
---holding the same lines it is the first given, and a candidate whose markdown starts another's, given
---before it, leaves the longer one's other lines unread. Empty when any line is left that no thread, taken
---so, accounts for.
---@param lines string[]
---@param candidates lookout.Thread[]
---@return lookout.core.threads.ShownThread[]
function M.shown_threads(lines, candidates)
  local shown, at = {}, 1
  while at <= #lines do
    local found
    for _, t in ipairs(candidates) do
      local md = vim.tbl_map(text.sanitize, M.markdown(t))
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

---The thread a selection starting at `line` is in: the last one starting at or above it (a selection
---starting on a separator is in the thread above it). Nil when the float shows none.
---@param shown lookout.core.threads.ShownThread[]   shown_threads' answer
---@param line integer
---@return lookout.Thread?
function M.thread_at(shown, line)
  local pick = shown[1]
  for _, s in ipairs(shown) do
    if s.first <= line then
      pick = s
    end
  end
  return pick and pick.thread
end

---The RelayThreadSelection of a thread: its opener and every reply, as GitHub returned them.
---@param t lookout.Thread
---@return lookout.RelayThreadSelection
function M.thread_selection(t)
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

return M
