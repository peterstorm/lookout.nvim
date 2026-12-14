-- core/threads: GitHub review threads as the review tab shows them (FR-050, FR-051). Pure: threads and
-- placed drafts arrive as parameters. A thread renders as markdown; threads and placed drafts become the
-- gutter signs of a file (open, resolved, pending) that ]t / [t visit; K finds the threads on a line.
--
-- Signs and K live in the buffer that shows a path's head file, so only RIGHT-side lines count there:
-- a LEFT thread's or draft's numbers are the base file's, and signing them would mark different code.

local M = {}

---`n` for one line, `first-last` for more.
---@param r lookout.LineRange
---@return string
local function span(r)
  return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
end

---Where the thread is, as its header names it.
---@param t lookout.Thread
---@return string
local function where(t)
  local a = t.anchor
  if a.kind == "lines" then
    return ("%s:%s (%s)"):format(t.path, span(a.range), a.side)
  elseif a.kind == "file" then
    return t.path .. " (file)"
  end
  return ("%s:%s (outdated)"):format(t.path, span(a.original))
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
---under its author, separated by rules. Bodies keep their lines (CRLF or LF).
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
  return out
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
---@return lookout.Thread[]
function M.at_line(threads, path, line)
  local found = {}
  for _, t in ipairs(threads) do
    local r = head_lines(t, path)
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

return M
