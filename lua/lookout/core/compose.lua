-- core/compose: what a comment key (c, S, C) asks for, before any draft or note is found or started for it
-- (FR-039, FR-058, FR-107). Pure: the target, the buffer's lines and the file's lines arrive as parameters.
--
--   origin       where a target's new comments go: drafts at a PR's pushed head, or local notes
--   refusal      why a request cannot be taken at that origin at all, or nil
--   on_file      the request on the lines of the file a draft or note counts, translated from the buffer the
--                key was pressed in; nil when those lines are not in that file
--   unanchored   what the user is told then
--
-- Whether the request resumes a stored item is core/drafts' and core/notes' to say, from where it stands.

local drift = require("lookout.core.drift")
local text = require("lookout.core.text")

local M = {}

---@param target lookout.PrTarget
---@return lookout.CommentOrigin
local function pr_origin(target)
  return { kind = "draft", pr = target.pr }
end

---ReviewTarget kind -> where its comments go (the closed set; a kind outside it is a defect).
---@type table<lookout.ReviewTargetKind, fun(target: lookout.ReviewTarget): lookout.CommentOrigin>
local ORIGIN = {
  open_pr = pr_origin,
  merged_pr = pr_origin,
  closed_pr = pr_origin,
  commit = function(target)
    return { kind = "note", rev = { kind = "commit", sha = target.sha } }
  end,
  since_last_look = function(target)
    return { kind = "note", rev = { kind = "commit", sha = target.to } }
  end,
  branch = function()
    return { kind = "note", rev = { kind = "worktree" } }
  end,
}

---Where a target's new comments go: a PR's are drafts at its pushed head (FR-039); a commit's and a
---catch-up's are local notes on the commit reviewed (a catch-up's last); a branch review's are notes on
---the working tree (FR-058, FR-107).
---@param target lookout.ReviewTarget
---@return lookout.CommentOrigin
function M.origin(target)
  return assert(ORIGIN[target.kind], "ReviewTarget kind outside the closed set")(target)
end

---Why no comment can be made of `req` at `origin`, as the line the user is shown; nil when one can. A note
---of a branch review is on the working tree, whose lines the base's side does not count.
---@param origin lookout.CommentOrigin
---@param req lookout.ComposeRequest
---@return string?
function M.refusal(origin, req)
  if origin.kind == "note" and origin.rev.kind == "worktree" and req.kind == "comment" and req.side == "LEFT" then
    return "lookout: a branch review's note is on the working tree's lines: press c on the head's side"
  end
  return nil
end

---The request on `file`, the lines a draft or note counts, instead of `shown`, the buffer it was made in
---(nil: that buffer is the file): the same request when the two agree, else its lines translated through
---their drift (FR-039: a checked-out branch that differs from the pushed head). nil when `file` lacks or
---changed one of its lines, so nothing anchors there. Both are compared sanitized: an object buffer shows
---git's lines through shell/safe_buf, so a line holding an escape or a form feed is the same line there.
---@param req lookout.ComposeRequest
---@param shown string[]?
---@param file string[]
---@return lookout.ComposeRequest?
function M.on_file(req, shown, file)
  if req.kind == "file" then
    return req
  end
  local r = req.range
  local seen, read = shown and vim.tbl_map(text.sanitize, shown), vim.tbl_map(text.sanitize, file)
  if seen == nil or vim.deep_equal(seen, read) then
    return (r.first >= 1 and r.last <= #file) and req or nil
  end
  if r.first < 1 or r.last > #seen then
    return nil
  end
  local t = drift.translate_range(drift.compute(seen, read), r)
  if t.kind ~= "same" and t.kind ~= "moved" then
    return nil
  end
  return vim.tbl_extend("force", req, { range = t.range })
end

---What the lines a comment counts are, for the message refusing lines they lack.
---@param origin lookout.CommentOrigin
---@return string
local function file_name(origin)
  if origin.kind == "draft" then
    return "the PR's pushed head " .. origin.pr.head_oid:sub(1, 7)
  end
  return origin.rev.kind == "commit" and ("commit " .. origin.rev.sha:sub(1, 7)) or "the working tree"
end

---The line shown for a request on lines that on_file found no place for.
---@param origin lookout.CommentOrigin
---@param req lookout.ComposeRequest  a comment or a suggestion
---@return string
function M.unanchored(origin, req)
  local r = req.range
  local lines = r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
  return ("lookout: lines %s of %s are not in %s, so a comment cannot be anchored there"):format(lines, req.path, file_name(origin))
end

return M
