-- core/drafts: review comments not yet submitted (FR-052, FR-053, FR-105, AD-6, AD-27). Pure: ids, file
-- lines and drifts arrive as parameters. A draft is created per kind (line, range, suggestion, file),
-- resumed by the request that would edit it, and placed on the loaded head through core/anchor, which
-- translates through core/drift. Placement is computed, never stored, and takes a lookout.DraftDrift
-- (types/comments.lua): written at the loaded head, a drift, or a drift that could not be read. A line
-- draft with any changed or deleted line, or whose drift could not be read, is outdated, never placed on
-- different code or left at its stored lines.

local anchor = require("lookout.core.anchor")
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
    return comment_on(at, anchor.capture(file_lines, req.range), "")
  end,
  suggestion = function(id, req, commit, file_lines)
    local a = anchor.capture(file_lines, req.range)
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

---@param a lookout.LineRange
---@param b lookout.LineRange
---@return boolean
local function same_range(a, b)
  return a.first == b.first and a.last == b.last
end

---Whether a draft on req's path is the one req would edit, per request kind.
---@type table<string, fun(d: lookout.Draft, req: lookout.ComposeRequest): boolean>
local EDITS = {
  comment = function(d, req)
    return (d.kind == "line" or d.kind == "range") and d.side == req.side and same_range(range_of(d), req.range)
  end,
  suggestion = function(d, req)
    return d.kind == "suggestion" and same_range(d.range, req.range)
  end,
  file = function(d)
    return d.kind == "file"
  end,
}

---The draft req would edit: a comment on the same path, side and lines; a suggestion on the same path
---and lines; for a file request, the path's file draft (whichever side it was written on). nil when
---there is none.
---@param drafts lookout.Draft[]
---@param req lookout.ComposeRequest
---@return lookout.Draft?
function M.resume(drafts, req)
  local edits = assert(EDITS[req.kind], "resume needs a comment, suggestion or file request")
  for _, d in ipairs(drafts) do
    if d.path == req.path and edits(d, req) then
      return d
    end
  end
  return nil
end

-- Placement (AD-6): computed, never stored ----------------------------------------------------------------

---Where an anchor stored against one file is on the file the tab loaded, as `at` says (AD-6): written on
---the loaded file, its own lines; through a drift whose old side holds its lines, wherever
---anchor.relocate puts them; through a drift whose old side lacks them, or one that could not be read,
---outdated. The one rule every stored draft and note is placed by: notes.place answers through it too.
---@param a lookout.LinesAnchor
---@param at lookout.DraftDrift
---@return lookout.Relocation
function M.relocation(a, at)
  local kind = type(at) == "table" and at.kind
  if kind == "head" then
    return { kind = "anchored", range = { first = a.range.first, last = a.range.last } }
  elseif kind == "drift" then
    return a.range.last <= at.drift.old_len and anchor.relocate(a, at.drift) or { kind = "outdated" }
  end
  assert(kind == "unreadable", "place needs a DraftDrift: head, drift or unreadable")
  return { kind = "outdated" }
end

---Where `d` is on the file the tab loaded. `at` runs from d's side file at d.commit to the same side's
---file loaded (lookout.DraftDrift): head when d.commit is the loaded head, unreadable when that drift
---could not be read, so a line draft goes outdated instead of standing at its stored lines. A file draft
---ignores `at`.
---@param d lookout.Draft
---@param at lookout.DraftDrift
---@return lookout.PlacedDraft
function M.place(d, at)
  if d.kind == "file" then
    return { kind = "file", draft = d }
  end
  -- The anchor d was started on (anchor.capture); store_parse re-checks that the snapshot covers it.
  return { kind = "lines", draft = d, relocation = M.relocation({ range = range_of(d), snapshot = d.snapshot }, at) }
end

---Every draft placed, in order; each line draft through drift_of(d.side, d.commit, d.path), so a LEFT
---draft only ever meets its base file's drift. A file draft asks for none.
---@param drafts lookout.Draft[]
---@param drift_of fun(side: lookout.Side, commit: lookout.Sha, path: lookout.RepoPath): lookout.DraftDrift
---@return lookout.PlacedDraft[]
function M.place_all(drafts, drift_of)
  local placed = {}
  for i, d in ipairs(drafts) do
    placed[i] = d.kind == "file" and M.place(d) or M.place(d, drift_of(d.side, d.commit, d.path))
  end
  return placed
end

---The file-level draft an outdated draft becomes (AS-046): same id and path, RIGHT side, written at
---`head`, its body then a blank line then the code it was written on, fenced; just the fenced code
---when the body is empty (FR-053, FR-105).
---@param d lookout.LineDraft
---@param head lookout.Sha
---@return lookout.FileDraft
function M.to_file(d, head)
  local code = table.concat(assert(d.snapshot, "to_file needs a line draft"), "\n")
  local fence = text.fence_for(code)
  local quoted = table.concat({ fence, code, fence }, "\n")
  return {
    kind = "file",
    id = d.id,
    path = d.path,
    side = "RIGHT",
    commit = head,
    body = d.body == "" and quoted or d.body .. "\n\n" .. quoted,
  }
end

return M
