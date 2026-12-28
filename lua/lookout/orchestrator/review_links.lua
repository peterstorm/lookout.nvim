-- orchestrator/review_links: the ways out of a review tab from the line a key was pressed on: its page on GitHub (gx)
-- and its line in the user's working tree (gF). Review calls these in its own flows, with the tab as it is when the key
-- is pressed; what cannot be opened is said here, in one line.
--
--   page(at, ctx, base_line)     the page of the pane's or the panel's line (core/review_pages). The pane's file goes by
--                                its own span: the view just entered may still be reading its own.
--   worktree(at, path, line, kind)  the line translated through drift from the head the file's lines were read at.
--   buffer_line(shown, line)     the line of the pane's head buffer that a line of the version it shows is.
--   open_url(url)                when the system has nothing to open it with, says so with the URL, so it can be copied.

local async = require("lookout.async")
local content = require("lookout.core.content")
local inline = require("lookout.core.inline")
local need = require("lookout.core.object_need")
local review_core = require("lookout.core.review")
local review_files = require("lookout.core.review_files")
local review_pages = require("lookout.core.review_pages")
local target_core = require("lookout.core.target")
local text = require("lookout.core.text")

local M = {}

local ERROR, WARN = vim.log.levels.ERROR, vim.log.levels.WARN

---@class lookout.review_links.Deps
---@field objects lookout.ObjectStore
---@field session lookout.Session
---@field lines fun(span: lookout.ReviewSpan, entry: lookout.FileEntry, content_of: fun(path: lookout.RepoPath): string[]?): lookout.Result<{ base: string[], head: string[] }>
---@field snapshot fun(root: string, bufnr: integer): lookout.BufferSnapshot?
---@field goto_worktree fun(abs: string, line: integer): boolean
---@field open_url fun(url: string): any, string?
---@field notify lookout.NotifyFn
---@field report fun(e: lookout.Error)

---The tab when the key was pressed.
---@class lookout.review_links.At
---@field target lookout.ReviewTarget
---@field files lookout.FileEntry[]
---@field loaded lookout.review_loaded.Loaded
---@field shown lookout.review.Shown?
---@field threads lookout.Thread[]

---@class lookout.review_links.Links
---@field page fun(at: lookout.review_links.At, ctx: lookout.ReviewKeyCtx, base_line: integer?)   `base_line`: the line pressed on in the split's base window
---@field worktree fun(at: lookout.review_links.At, path: lookout.RepoPath, line: integer, kind: lookout.ReviewBufKind)   `kind`: of the buffer gF was pressed in
---@field buffer_line fun(shown: lookout.review.Shown, line: integer): integer
---@field open_url fun(url: string)

---@param path lookout.RepoPath
---@return string
local function shown_path(path)
  return text.single_line(text.sanitize(path))
end

---@param deps lookout.review_links.Deps
---@return lookout.review_links.Links
function M.new(deps)
  local objects, session, notify, report = deps.objects, deps.session, deps.notify, deps.report

  ---What the head buffer of the pane holds now: a real file may have moved on from the version it shows.
  ---@param shown lookout.review.Shown
  ---@return string[]
  local function lines_now(shown)
    local snap, version = deps.snapshot(session:facts().toplevel, shown.head), shown.file.lines
    return snap and content.of_buffer(snap.lines, version) or version
  end

  ---The page of a working-tree file of a branch review at the branch's last commit. Nil when it cannot be told,
  ---which is said: a read that failed, or a file that commit does not have.
  ---@param at lookout.review_links.At
  ---@param asked { path: lookout.RepoPath, lines: string[], line: integer }
  ---@return string?
  local function committed_url(at, asked)
    local r, tip, path = session:facts().github.repo, target_core.tip(at.target), asked.path
    local entry = review_files.find(at.loaded.whole.files, path)
    local wanted = need.oids({ tip })
    if not wanted.ok then
      return report(wanted.error)
    end
    local reads = objects:reads(wanted.value)
    local diff = async.await(function(cb)
      reads.diff(tip, nil, { path, entry and entry.old_path }, 0, cb) -- both paths, or git shows a rename as added
    end)
    if not diff.ok then
      return report(diff.error)
    end
    local there = review_pages.at_tip(r, tip, path, review_files.by_path(diff.value)[path])
    if there.kind == "url" then
      return there.url
    elseif there.kind == "in_no_commit" then
      return notify(("lookout: %s is in no commit yet, so GitHub has no page for it"):format(shown_path(path)), WARN)
    end
    local lines = async.await(function(cb)
      reads.show(tip, there.path, cb)
    end)
    if not lines.ok then
      return report(lines.error)
    end
    return review_pages.at_tip_line(r, tip, there.path, lines.value, asked)
  end

  local links = {}

  function links.open_url(url)
    local _, why = deps.open_url(url)
    if why then
      notify(("lookout: could not open %s: %s"):format(url, text.single_line(text.sanitize(why))), ERROR)
    end
  end

  function links.buffer_line(shown, line)
    return shown.file.kind == "worktree" and inline.line_in(shown.file.lines, lines_now(shown), line) or line
  end

  function links.page(at, ctx, base_line)
    local r, shown, loaded = session:facts().github.repo, at.shown, at.loaded
    local page ---@type lookout.review_pages.Page?
    if ctx.buf_kind == "panel" then
      page = review_pages.of_panel(r, {
        target = at.target,
        files = at.files,
        span = loaded.view and loaded.view.span,
        contents = loaded.whole and loaded.whole.contents or {},
        threads = at.threads,
      }, ctx.action)
    elseif shown then
      local span = shown.span
      local snap = deps.snapshot(span.kind == "worktree" and span.root or session:facts().toplevel, shown.head)
      page = review_pages.of_pane(r, shown.file, span, {
        kind = ctx.buf_kind,
        line = ctx.line,
        base_line = base_line,
        now = snap and snap.lines,
      })
    end
    local url ---@type string?
    if page and page.kind == "committed" then
      ---@cast page { kind: "committed", path: lookout.RepoPath, lines: string[], line: integer }
      url = committed_url(at, page)
    elseif page then
      url = page.url
    end
    if url then
      links.open_url(url)
    end
  end

  ---From the shown file's own span (the view just entered may still be reading its own), else the view's.
  ---Pressed in a real file, `line` is that file's own, which may have moved on from the head: it is the answer
  ---when gF opens that very file, and is taken back to the head's line first when it opens another checkout's.
  function links.worktree(at, path, line, kind)
    local target = at.target
    local root = target.kind == "branch" and target.root or session:facts().toplevel
    local abs = root .. "/" .. path
    local shown = at.shown and at.shown.file.path == path and at.shown or nil
    local span = shown and shown.span or at.loaded.view.span
    local function absent()
      notify(("lookout: %s is not in the working tree"):format(shown_path(path)), WARN)
    end
    ---@param to integer
    local function go(to)
      if not deps.goto_worktree(abs, to) then
        absent()
      end
    end
    if span.kind == "worktree" then
      return go(line)
    end
    local lines = shown and shown.file.lines
    local own ---@type integer?  the line, when gF opens the file it was pressed in
    if shown and kind == "worktree" then
      if shown.file.abs == abs then
        own = line
      else
        line = inline.line_in(lines_now(shown), shown.file.lines, line)
      end
    end
    if not lines then
      local entry = assert(review_files.find(at.files, path), "review_links: gF is of a file the view lists")
      local read = deps.lines(span, entry, function() end)
      if not read.ok then
        return report(read.error)
      end
      local both = read.value ---@type { base: string[], head: string[] }
      lines = both.head
    end
    local diff = async.await(function(cb)
      objects:reads(span.need).diff(span.head, nil, { path }, 0, cb)
    end)
    if not diff.ok then
      return report(diff.error)
    end
    local changed = diff.value[1]
    if changed and changed.status == "D" then
      return absent()
    end
    go(own or inline.line_in(lines, review_core.apply_diff(lines, changed), line))
  end

  return links
end

return M
