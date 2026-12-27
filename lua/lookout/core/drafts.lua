-- core/drafts: review comments not yet submitted (FR-052, FR-053, FR-105, AD-27). Pure: ids and file lines
-- arrive as parameters. A draft is created per kind (line, range, suggestion, file) and resumed by the
-- request on the lines it now stands on; an outdated one can become a file draft (to_file); a submission
-- takes them on the head's own lines (follow). Where a draft stands on the loaded head is core/placement's
-- to decide.

local placement = require("lookout.core.placement")
local text = require("lookout.core.text")

local M = {}

M.CODE_MAX = 5

---`n` for one line, `first-last` for more.
---@param r lookout.LineRange
---@return string
local function span(r)
  return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
end

---The lines a line draft covers, counted in its side's file at its commit.
---@param d lookout.LineDraft
---@return lookout.LineRange
local function range_of(d)
  return d.kind == "line" and { first = d.line, last = d.line } or d.range
end

---A comment on the anchor's lines: one line is a `line` draft, two or more a `range` draft.
---@param d { id: string, path: lookout.RepoPath, side: lookout.Side, commit: lookout.Sha }
---@param a lookout.LinesAnchor
---@param body string
---@return lookout.LineDraftOne | lookout.LineDraftRange
local function comment_on(d, a, body)
  if a.range.first == a.range.last then
    return { kind = "line", id = d.id, path = d.path, side = d.side, commit = d.commit, line = a.range.first, snapshot = a.snapshot, body = body }
  end
  return { kind = "range", id = d.id, path = d.path, side = d.side, commit = d.commit, range = a.range, snapshot = a.snapshot, body = body }
end

---The draft each request kind starts.
---@type table<string, fun(id: string, req: lookout.ComposeRequest, commit: lookout.Sha, file_lines: string[]): lookout.Draft>
local START = {
  comment = function(id, req, commit, file_lines)
    local at = { id = id, path = req.path, side = req.side, commit = commit }
    return comment_on(at, placement.capture(file_lines, req.range), "")
  end,
  suggestion = function(id, req, commit, file_lines)
    local a = placement.capture(file_lines, req.range)
    return {
      kind = "suggestion",
      id = id,
      path = req.path,
      side = "RIGHT",
      commit = commit,
      range = a.range,
      snapshot = a.snapshot,
      replacement = vim.list_slice(a.snapshot),
      body = "",
    }
  end,
  file = function(id, req, commit)
    return { kind = "file", id = id, path = req.path, side = req.side, commit = commit, body = "" }
  end,
}

---A fresh draft of req's kind, its snapshot taken from file_lines (the req.side file at commit).
---@param id string
---@param req lookout.ComposeRequest
---@param commit lookout.Sha
---@param file_lines string[]
---@return lookout.Draft
function M.start(id, req, commit, file_lines)
  local build = assert(START[req.kind], "start needs a comment, suggestion or file request")
  return build(id, req, commit, file_lines)
end

-- The composer's text -------------------------------------------------------------------------------------

---The body the composer's lines hold: joined by "\n", trailing blank lines dropped.
---@param lines string[]
---@return string
local function body_of(lines)
  local last = #lines
  while last > 0 and lines[last]:match("^%s*$") do
    last = last - 1
  end
  return table.concat(lines, "\n", 1, last)
end

---The last suggestion block in the composer's lines, read top down as markdown reads fences: a line
---opening one (a backtick fence followed by `suggestion`) runs to the first fence at least as long after
---it, or to the end of the text when it is never closed, and a line inside a block is its code, never a
---new block. composer_model writes the block after the body, fenced longer than any backtick run in the
---replacement, so a replacement holding a suggestion opener stays the replacement. nil when no line
---opens one.
---@param lines string[]
---@return integer? open
---@return integer? close  the closing fence's line, #lines + 1 when unclosed
local function suggestion_block(lines)
  local open, close
  local i = 1
  while i <= #lines do
    local fence = lines[i]:match("^(```+)suggestion%s*$")
    if fence then
      local j = i + 1
      while j <= #lines and #(lines[j]:match("^(```+)%s*$") or "") < #fence do
        j = j + 1
      end
      open, close, i = i, j, j + 1
    else
      i = i + 1
    end
  end
  return open, close
end

---The composer's text back into the draft: the body, and a suggestion's block as its replacement. A
---suggestion whose block was deleted becomes a comment on the same lines (RIGHT): it proposes no change,
---so sending it as a suggestion would propose one the user removed.
---@param d lookout.Draft
---@param lines string[]
---@return lookout.Draft
function M.with_text(d, lines)
  if d.kind ~= "suggestion" then
    return vim.tbl_extend("force", d, { body = body_of(lines) })
  end
  local open, close = suggestion_block(lines)
  if not open then
    return comment_on(d, { range = d.range, snapshot = d.snapshot }, body_of(lines))
  end
  local outside = vim.list_extend(vim.list_slice(lines, 1, open - 1), vim.list_slice(lines, close + 1))
  return vim.tbl_extend("force", d, { body = body_of(outside), replacement = vim.list_slice(lines, open + 1, close - 1) })
end

---Whether `d` says nothing: a comment without text, or a suggestion without text that proposes the code as it
---is. Nothing is kept of one: GitHub refuses a whole review for an empty comment in it.
---@param d lookout.Draft
---@return boolean
function M.is_blank(d)
  return d.body == "" and (d.kind ~= "suggestion" or vim.deep_equal(d.replacement, d.snapshot))
end

---What the composer draws for `d`: its title, up to CODE_MAX lines of its code, and its text (for a
---suggestion the body's lines, then its replacement in a suggestion block fenced longer than any
---backtick run inside it).
---@param d lookout.Draft
---@return lookout.ComposerModel
function M.composer_model(d)
  local lines = vim.split(d.body, "\n", { plain = true })
  if d.kind == "file" then
    return { draft = d, title = d.path .. " (file)", code = {}, lines = lines }
  end
  if d.kind == "suggestion" then
    -- An empty body puts nothing above the block: the buffer holds only what the user writes.
    local fence = text.fence_for(table.concat(d.replacement, "\n"))
    lines = d.body == "" and {} or lines
    lines[#lines + 1] = fence .. "suggestion"
    vim.list_extend(lines, d.replacement)
    lines[#lines + 1] = fence
  end
  return {
    draft = d,
    title = ("%s:%s (%s)"):format(d.path, span(range_of(d)), d.side),
    code = vim.list_slice(d.snapshot, 1, M.CODE_MAX),
    lines = lines,
  }
end

-- Resuming ------------------------------------------------------------------------------------------------

---Whether a draft on req's path is the one req would edit, per request kind.
---@type table<string, fun(p: lookout.PlacedDraft, req: lookout.ComposeRequest): boolean>
local EDITS = {
  comment = function(p, req)
    local d = p.draft
    return (d.kind == "line" or d.kind == "range") and d.side == req.side and placement.stands_on(p.relocation, req.range)
  end,
  suggestion = function(p, req)
    return p.draft.kind == "suggestion" and placement.stands_on(p.relocation, req.range)
  end,
  file = function(p)
    return p.kind == "file"
  end,
}

---The draft req would edit: a comment on the same path and side that now stands on req's lines; a
---suggestion on the same path that does; for a file request, the path's file draft (whichever side it was
---written on). nil when there is none. The line numbers a draft was written with decide nothing: they count
---the file at its own commit, and may name other code here. The draft comes back as stored, its commit and
---code its own.
---@param placed lookout.PlacedDraft[]  where the drafts stand on the content req's lines count
---@param req lookout.ComposeRequest
---@return lookout.Draft?
function M.resume(placed, req)
  local edits = assert(EDITS[req.kind], "resume needs a comment, suggestion or file request")
  for _, p in ipairs(placed) do
    if p.draft.path == req.path and edits(p, req) then
      return p.draft
    end
  end
  return nil
end

-- Submitting ----------------------------------------------------------------------------------------------

---`doc` with each live line draft that stands on lines of `head` counted there: at its lines now, `head` its
---commit, its code and revision as they are. What submit.plan and submit.replacement read, so that a comment
---written before a push goes on its line; one outdated keeps the lines and code it was written on. Nothing of
---it is stored.
---@param doc lookout.ReviewDoc
---@param placed lookout.PlacedDraft[]  where the drafts stand on `head`
---@param head lookout.Sha
---@return lookout.ReviewDoc
function M.follow(doc, placed, head)
  local drafts = vim.tbl_extend("force", {}, doc.drafts)
  for _, p in ipairs(placed) do
    local at = p.kind == "lines" and p.relocation or nil
    local item = drafts[p.draft.id]
    -- the draft may have been edited or deleted since it was placed: only the one placed is moved
    if at and at.kind ~= "outdated" and item and not item.deleted and vim.deep_equal(item.value, p.draft) then
      local lines = p.draft.kind == "line" and { line = at.range.first } or { range = at.range }
      drafts[p.draft.id] = vim.tbl_extend("force", item, { value = vim.tbl_extend("force", p.draft, lines, { commit = head }) })
    end
  end
  return vim.tbl_extend("force", doc, { drafts = drafts })
end

-- Outdated ------------------------------------------------------------------------------------------------

---`lines` in a fence no backtick run inside them closes.
---@param lines string[]
---@return string
local function fenced(lines)
  local code = table.concat(lines, "\n")
  local fence = text.fence_for(code)
  return table.concat({ fence, code, fence }, "\n")
end

---The file-level draft an outdated draft becomes (AS-046): same id and path, RIGHT side, written at
---`head`, its text, then the code it was written on, fenced, then for a suggestion the lines it proposed;
---each a blank line apart, an empty text left out (FR-053, FR-105).
---@param d lookout.LineDraft
---@param head lookout.Sha
---@return lookout.FileDraft
function M.to_file(d, head)
  local parts = { fenced(assert(d.snapshot, "to_file needs a line draft")) }
  if d.body ~= "" then
    table.insert(parts, 1, d.body)
  end
  if d.kind == "suggestion" then
    parts[#parts + 1] = "suggested change:\n" .. fenced(d.replacement)
  end
  return {
    kind = "file",
    id = d.id,
    path = d.path,
    side = "RIGHT",
    commit = head,
    body = table.concat(parts, "\n\n"),
  }
end

return M
