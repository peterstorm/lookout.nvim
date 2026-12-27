-- The only builder of text sent to an agent (AD-8, AD-10). Pure: a review target and a selection in,
-- relay.nvim items out, every string cleaned by core/text.lua per types/relay.lua's text rules (CT-12).
--   context(target, path)  -> RelayContext: total over ReviewTarget
--   context_line(ctx)      -> one line per context kind
--   items(send)            -> the selection's item, then the context item
--   text_item(send)        -> the selection's item as text, for a receiver that takes no reference
--   display_path(path, cwd) -> a file as the agent reads it: relative under its cwd, absolute elsewhere
--   quote_github(author, body) -> "Written by @<login> on GitHub, not by me:" and the body, fenced
--   relay_side(side)       -> the relay side a pane side shows: LEFT the base, RIGHT the head
--   relay_diff(hunks, side, range, selected) -> a read-only selection's diff block (RelayDiff)
--   unified(hunk)          -> a -U0 hunk as unified-diff lines, its `@@` header first
--   all_added(lines)       -> a root commit's diff of a file: one hunk adding every line

local text = require("lookout.core.text")

local M = {}

local SEP = " · "

---Text from GitHub or git that sits on one line: one line, no control character.
---@param s string
---@return string
local function one_line(s)
  return text.single_line(text.sanitize(s))
end

---@param sha lookout.Sha
---@return string
local function short(sha)
  return sha:sub(1, 7)
end

---`<first>-<last>`, or `<first>` alone when first == last (relay's own rendering).
---@param r lookout.LineRange
---@return string
local function range_text(r)
  return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
end

---The Actor's login, or `unknown_as` for a deleted or unknown account.
---@param actor lookout.Actor
---@param unknown_as string
---@return string
local function login(actor, unknown_as)
  return actor.kind == "user" and one_line(actor.login) or unknown_as
end

-- context --------------------------------------------------------------------------------------------

---@param pr lookout.PrCore|lookout.PrRef
---@return lookout.RelayPr
local function relay_pr(pr)
  return { number = pr.number, title = pr.title, author = pr.author }
end

---@param group lookout.PrGroup
---@param path lookout.RepoPath
local function group_changes(group, path)
  for _, f in ipairs(group.files) do
    if f.path == path or f.old_path == path then
      return true
    end
  end
  return false
end

---The merged PRs whose group changed `path`, in range order and once each; direct pushes name none.
---@param groups lookout.MergedPrGroup[]
---@param path lookout.RepoPath
---@return lookout.RelayPr[]
local function catch_up_prs(groups, path)
  local prs, seen = {}, {}
  for _, g in ipairs(groups) do
    if g.kind == "pr" and not seen[g.pr.number] and group_changes(g, path) then
      seen[g.pr.number] = true
      prs[#prs + 1] = relay_pr(g.pr)
    end
  end
  return prs
end

---A detached HEAD has no branch name: it reads as git's own `(HEAD detached at <short>)`.
---@param head lookout.CommittedHead
---@return string
local function branch_name(head)
  return head.kind == "branch" and head.name or ("(HEAD detached at %s)"):format(short(head.oid))
end

---@param t lookout.PrTarget
---@param path lookout.RepoPath
---@return lookout.RelayPrContext
local function pr_context(t, path)
  return { kind = "pr", path = path, pr = relay_pr(t.pr), base = t.pr.base_oid, head = t.pr.head_oid }
end

---@type table<lookout.ReviewTargetKind, fun(t: lookout.ReviewTarget, path: lookout.RepoPath): lookout.RelayContext>
local CONTEXT_OF = {
  open_pr = pr_context,
  merged_pr = pr_context,
  closed_pr = pr_context,
  commit = function(t, path)
    return { kind = "commit", path = path, sha = t.sha, parent = t.parent, subject = t.subject, author = t.author }
  end,
  since_last_look = function(t, path)
    return { kind = "catch_up", path = path, branch = t.branch, from = t.from, to = t.to, prs = catch_up_prs(t.groups, path) }
  end,
  branch = function(t, path)
    return { kind = "branch", path = path, branch = branch_name(t.head), base_branch = t.base_branch, merge_base = t.merge_base }
  end,
}

---@param target lookout.ReviewTarget
---@param path lookout.RepoPath
---@return lookout.RelayContext
function M.context(target, path)
  return CONTEXT_OF[target.kind](target, path)
end

-- context_line ---------------------------------------------------------------------------------------

---`PR #<n> "<title>" by <login>`
---@param pr lookout.RelayPr
---@return string
local function pr_name(pr)
  return ('PR #%d "%s" by %s'):format(pr.number, one_line(pr.title), login(pr.author, "unknown"))
end

---Each context kind's parts, joined by SEP.
---@type table<string, fun(c: lookout.RelayContext): string[]>
local LINE_PARTS = {
  pr = function(c)
    return {
      pr_name(c.pr),
      "base " .. short(c.base),
      "head " .. short(c.head),
      ("see: git diff %s...%s -- %s"):format(c.base, c.head, c.path),
    }
  end,
  catch_up = function(c)
    local changed_by = #c.prs == 0 and "direct pushes, no PR" or table.concat(vim.tbl_map(pr_name, c.prs), ", ")
    return {
      ("Catch-up on %s: %s"):format(one_line(c.branch), changed_by),
      "base " .. short(c.from),
      "head " .. short(c.to),
      ("see: git diff %s..%s -- %s"):format(c.from, c.to, c.path),
    }
  end,
  branch = function(c)
    return {
      ("Branch %s, no PR"):format(one_line(c.branch)),
      ("base %s (merge base with %s)"):format(short(c.merge_base), one_line(c.base_branch)),
      "head: working tree, unsaved edits included",
      ("see: git diff %s -- %s"):format(c.merge_base, c.path),
    }
  end,
  commit = function(c)
    local sha = short(c.sha)
    return {
      ('Commit %s "%s" by %s'):format(sha, one_line(c.subject), one_line(c.author)),
      c.parent and "base " .. short(c.parent) or "base none (root commit)",
      "head " .. sha,
      ("see: git show %s -- %s"):format(sha, c.path),
    }
  end,
}

---@param ctx lookout.RelayContext
---@return string
function M.context_line(ctx)
  return table.concat(LINE_PARTS[ctx.kind](ctx), SEP)
end

-- quote_github ---------------------------------------------------------------------------------------

---@param author lookout.Actor
---@param body string
---@return string
function M.quote_github(author, body)
  local inner = table.concat(vim.tbl_map(text.sanitize, vim.split(body, "\n", { plain = true })), "\n")
  local fence = text.fence_for(inner)
  return table.concat({ ("Written by @%s on GitHub, not by me:"):format(login(author, "ghost")), fence, inner, fence }, "\n")
end

-- relay_side, relay_diff -----------------------------------------------------------------------------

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
---sits between its start line and the next one, so it covers both (never a line before 1).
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
function M.unified(hunk)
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
---`side`, whole and in the diff's order, else the selected lines as unchanged context lines.
---@param hunks lookout.PrHunk[]
---@param side lookout.RelaySide
---@param range lookout.LineRange
---@param selected string[]   the buffer's lines in `range`
---@return lookout.RelayDiff
function M.relay_diff(hunks, side, range, selected)
  local lines = {}
  for _, hunk in ipairs(hunks) do
    local first, last = hunk_span(hunk, side)
    if first <= range.last and range.first <= last then
      vim.list_extend(lines, M.unified(hunk))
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
function M.all_added(lines)
  return { { old_start = 0, old_count = 0, new_start = 1, new_count = #lines, old_lines = {}, new_lines = lines } }
end

-- items ----------------------------------------------------------------------------------------------

---An absolute path as the agent should read it from `cwd`: relative when it is under it, else as it is
---(relay's own rule for the files it names, so both name a file alike).
---@param path string   absolute
---@param cwd string    absolute, no trailing slash
---@return string
function M.display_path(path, cwd)
  local prefix = cwd == "/" and "/" or cwd .. "/"
  return vim.startswith(path, prefix) and path:sub(#prefix + 1) or path
end

---Raises for a selection RelaySend's shape rules out: a programming error, never user input.
---@param ctx lookout.RelayContext
---@param what string
local function refuse(ctx, what)
  error(("relay_item: a %s review holds no %s"):format(ctx.kind, what), 3)
end

---Lines as one text, each cleaned.
---@param lines string[]
---@return string
local function clean_lines(lines)
  return table.concat(vim.tbl_map(text.sanitize, lines), "\n")
end

---@param ctx lookout.RelayContext
---@param sel lookout.RelayObjectSelection
---@return lookout.RelayText
local function object_item(ctx, sel)
  -- a branch's head is the working tree and a root commit has no base: neither side is a commit
  local missing = ctx.kind == "branch" and "head" or ctx.kind == "commit" and ctx.parent == nil and "base"
  if sel.side == missing then
    refuse(ctx, sel.side .. " side")
  end
  local origin = ctx.kind == "pr" and ("#%d:%s:%s (%s %s)"):format(ctx.pr.number, ctx.path, range_text(sel.range), sel.side, sel.commit)
    or ("%s:%s:%s"):format(short(sel.commit), ctx.path, range_text(sel.range))
  return { kind = "text", origin = origin, lang = "diff", text = clean_lines(sel.diff.lines) }
end

---@type table<string, fun(n: integer, path: lookout.RepoPath, anchor: lookout.ThreadAnchor): string>
local THREAD_ORIGIN = {
  lines = function(n, path, a)
    return ("#%d:%s:%s (GitHub thread)"):format(n, path, range_text(a.range))
  end,
  file = function(n, path)
    return ("#%d:%s (GitHub thread on the file)"):format(n, path)
  end,
  outdated = function(n, path, a)
    return ("#%d:%s:%s (GitHub thread, outdated)"):format(n, path, range_text(a.original))
  end,
}

---@param ctx lookout.RelayContext
---@param sel lookout.RelayThreadSelection
---@return lookout.RelayText
local function thread_item(ctx, sel)
  if ctx.kind ~= "pr" then
    refuse(ctx, "GitHub thread")
  end
  local quotes = { M.quote_github(sel.opener.author, sel.opener.body) }
  for _, reply in ipairs(sel.replies) do
    quotes[#quotes + 1] = M.quote_github(reply.author, reply.body)
  end
  return {
    kind = "text",
    origin = THREAD_ORIGIN[sel.anchor.kind](ctx.pr.number, ctx.path, sel.anchor),
    lang = "markdown",
    text = table.concat(quotes, "\n\n"),
  }
end

---@param ctx lookout.RelayContext
---@param sel lookout.RelayFileSelection
---@return lookout.RelayText
local function file_text(ctx, sel)
  if ctx.kind == "commit" then
    refuse(ctx, "real file")
  end
  local origin = ("%s:%s%s"):format(one_line(sel.path), range_text(sel.range), sel.saved and "" or " (unsaved)")
  return { kind = "text", origin = origin, lang = sel.filetype, text = clean_lines(sel.lines) }
end

local TEXT_ITEM = { file = file_text, object = object_item, thread = thread_item }

---@param send lookout.RelaySend
---@return lookout.RelayText
function M.text_item(send)
  return TEXT_ITEM[send.selection.kind](send.context, send.selection)
end

---@param send lookout.RelaySend
---@return lookout.RelayItems
function M.items(send)
  local sel, item = send.selection, M.text_item(send)
  if sel.kind == "file" and sel.saved then
    item = { kind = "ref", path = sel.path, range = { first = sel.range.first, last = sel.range.last } }
  end
  return { item, { kind = "text", origin = "review context", lang = "", text = M.context_line(send.context) } }
end

return M
