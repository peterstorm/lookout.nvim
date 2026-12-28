-- core/review_pages: the GitHub page gx opens in a review tab. Pure. Links are core/urls'.
--
--   of_pane     the line under the cursor in the pane: at the commit its file was read at; in a real file at the
--               line of that commit the cursor's is, wherever local commits and unsaved edits moved it. The base's
--               page in the split's base window, and for a file the head lacks.
--   of_panel    what a panel line stands for: a commit, a file or hunk at the view's head, a thread; the target's
--               own page for any other line but a draft's, which GitHub has no page for.
--   at_tip, at_tip_line   GitHub has no page of a working tree, so a branch review's file is shown at the branch's
--               last commit (`committed`), which has to be read: what to read, then the page.

local content = require("lookout.core.content")
local inline = require("lookout.core.inline")
local target_core = require("lookout.core.target")
local threads_core = require("lookout.core.threads")
local urls = require("lookout.core.urls")

local M = {}

---A page, or the working tree's file whose page at the last commit is to be found: its lines as I have them and
---the line asked for.
---@alias lookout.review_pages.Page
---| { kind: "url", url: string }
---| { kind: "committed", path: lookout.RepoPath, lines: string[], line: integer }

---@param url string?
---@return lookout.review_pages.Page?
local function page(url)
  return url and { kind = "url", url = url } or nil
end

---@param r lookout.GitHubRepo
---@param target lookout.ReviewTarget
---@return string
function M.of_target(r, target)
  if target.pr then
    return urls.pr(r, target.pr.number)
  elseif target.kind == "commit" then
    return urls.commit(r, target.sha)
  elseif target.kind == "since_last_look" then
    return urls.compare(r, target.from, target.to)
  elseif target.head.kind == "branch" then
    return urls.compare(r, target.base_branch, target.head.name)
  end
  return urls.commit(r, target_core.tip(target))
end

---Where gx was pressed in the pane.
---@class lookout.review_pages.PaneAt
---@field kind lookout.ReviewBufKind
---@field line integer
---@field base_line integer?   the base's line, when it was in the split's base window
---@field now string[]?        what the head's buffer holds, when it is a real file

---@param r lookout.GitHubRepo
---@param file lookout.PaneFile
---@param span lookout.ReviewSpan   the one its lines were read over
---@param at lookout.review_pages.PaneAt
---@return lookout.review_pages.Page
function M.of_pane(r, file, span, at)
  if at.base_line or file.deleted then
    return { kind = "url", url = urls.blob(r, file.base, file.base_path, at.base_line) }
  elseif span.kind == "worktree" then
    return { kind = "committed", path = file.path, lines = at.now or file.lines, line = at.line }
  end
  local line = at.line
  if at.kind == "worktree" and at.now then
    line = inline.line_in(content.of_buffer(at.now, file.lines), file.lines, line)
  end
  return { kind = "url", url = urls.blob(r, span.head, file.path, line) }
end

---What the panel shows, as far as a page depends on it; `span` is nil and `files` empty when its files could not
---be read, and `contents` is a working tree's.
---@class lookout.review_pages.Panel
---@field target lookout.ReviewTarget
---@field files lookout.FileEntry[]
---@field span lookout.ReviewSpan?
---@field contents table<lookout.RepoPath, string[]>
---@field threads lookout.Thread[]

---@param r lookout.GitHubRepo
---@param panel lookout.review_pages.Panel
---@param path lookout.RepoPath
---@param line integer?
---@return lookout.review_pages.Page?
local function of_listed(r, panel, path, line)
  local span = panel.span
  local entry = vim.iter(panel.files):find(function(f)
    return f.path == path
  end)
  if not (entry and span) then
    return nil -- a line of a panel whose files are gone
  elseif entry.status == "D" then
    return page(urls.blob(r, span.base, path))
  elseif span.kind == "worktree" then
    return { kind = "committed", path = path, lines = panel.contents[path] or {}, line = line or 1 }
  end
  return page(urls.blob(r, span.head, path, line))
end

---@param r lookout.GitHubRepo
---@param panel lookout.review_pages.Panel
---@param action lookout.PanelAction?   the line's
---@return lookout.review_pages.Page?
function M.of_panel(r, panel, action)
  if action == nil or action.kind == "draft" then
    return nil
  elseif action.kind == "commit" then
    return page(urls.commit(r, action.sha))
  elseif action.kind == "file" then
    return of_listed(r, panel, action.path)
  elseif action.kind == "hunk" then
    return of_listed(r, panel, action.path, action.line)
  elseif action.kind == "thread" then
    local thread = threads_core.find(panel.threads, action.id)
    return thread and page(urls.thread(r, thread.comments[1].url))
  end
  return page(M.of_target(r, panel.target))
end

---What the page of a working tree's file at the last commit takes: nothing more, its lines there read first, or
---there is none, for that commit does not have the file.
---@alias lookout.review_pages.AtTip
---| { kind: "url", url: string }
---| { kind: "read", path: lookout.RepoPath }
---| { kind: "in_no_commit" }

---@param r lookout.GitHubRepo
---@param tip lookout.Sha
---@param path lookout.RepoPath
---@param changed lookout.FileDiff?   how the working tree's differs from the commit's; nil: not at all
---@return lookout.review_pages.AtTip
function M.at_tip(r, tip, path, changed)
  if changed and changed.status == "A" then
    return { kind = "in_no_commit" }
  end
  local there = changed and changed.old_path or path
  if changed and changed.binary then
    return { kind = "url", url = urls.blob(r, tip, there) }
  end
  return { kind = "read", path = there }
end

---@param r lookout.GitHubRepo
---@param tip lookout.Sha
---@param there lookout.RepoPath   the file's path at `tip`
---@param committed string[]       its lines there
---@param asked { lines: string[], line: integer }   my lines, and the one of them asked for
---@return string
function M.at_tip_line(r, tip, there, committed, asked)
  return urls.blob(r, tip, there, inline.line_in(content.of_buffer(asked.lines, committed), committed, asked.line))
end

return M
