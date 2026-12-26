-- The review tab's file pane (FR-033, AS-025, AS-026, FR-037, AS-038): one changed file, drawn in the
-- pane window shell/tab keeps right of the panel. It draws only; what to show comes from Review
-- (core/inline's InlineRender) and Comments (core/threads' ThreadSigns).
--
--   * inline: the head's own lines, nothing added to the buffer. Deleted base lines are virtual lines
--     through safe_buf.virt_lines (AD-8) in DiffDelete, added lines a DiffAdd line highlight, changed
--     words DiffText, unchanged runs closed manual folds.
--   * split: the base in a read-only safe_buf buffer left of the head, both in diff mode; the head keeps
--     the render's manual folds. Switching layout, or showing the same path again, carries the cursor
--     line and which of the render's folds were open.
--   * ]c / [c: the render's hunks, one stop per hunk in either layout; in the split's base window, each
--     hunk's base side (its first deleted line, or the line after an insertion). Vim's own diff motions
--     would stop on every changed line of one hunk wherever linematch splits it.
--   * signs: one per thread or draft, kept per (tab, path) by the version's lines and drawn whenever that
--     path is shown; ]t / [t visit the signed lines.
-- The head is an object buffer (shell/object_buf) or a worktree's real file, loaded through
-- safe_buf.load_file as the user's own buffer: its modelines follow the user's 'modeline' (AD-8 covers
-- buffers lookout creates, not real files in private worktrees). A real file may have moved on from the
-- version reviewed (local commits, unsaved edits): each time it is shown, the render is drawn translated to
-- the lines it holds (core/inline.translate), and the signs and the line asked for go with it (line_map). A
-- sign whose line it changed or deleted is drawn where that line was: no thread goes unseen. Hunk starts and
-- signs are extmarks, so on an editable worktree file the jumps follow the user's edits as the marks do. A buffer
-- the pane stops showing loses every mark the pane drew on it; its unsaved edits stay.

local content = require("lookout.core.content")
local inline = require("lookout.core.inline")
local object_buf = require("lookout.shell.object_buf")
local safe_buf = require("lookout.shell.safe_buf")
local tab = require("lookout.shell.tab")

local M = {}

local INLINE = vim.api.nvim_create_namespace("lookout.pane")
local HUNKS = vim.api.nvim_create_namespace("lookout.pane.hunks")
local SIGNS = vim.api.nvim_create_namespace("lookout.pane.signs")

local DELETED_HL, ADDED_HL, WORD_HL = "DiffDelete", "DiffAdd", "DiffText"

---Each sign state's glyph and lookout.ThreadSignHl: the glyphs differ, so the states read apart without
---colour too.
---@type table<lookout.ThreadSignState, { text: string, hl: lookout.ThreadSignHl }>
local SIGN = {
  open = { text = "●", hl = "LookoutThreadOpen" },
  resolved = { text = "✓", hl = "LookoutThreadResolved" },
  pending = { text = "✎", hl = "LookoutThreadPending" },
}

---The head window's own options in both layouts: the render's folds are manual, and the sign column
---stays open so signs coming and going do not shift the text.
local PANE_OPTIONS = { foldmethod = "manual", foldenable = true, foldlevel = 0, signcolumn = "yes" }

---What a tab's pane shows: the file, its render as drawn, the buffer holding its head and, in split mode
---only, the base's window and buffer.
---@alias lookout.file_pane.Shown
---| { layout: "inline", file: lookout.PaneFile, drawn: lookout.InlineRender, head: integer }
---| { layout: "split", file: lookout.PaneFile, drawn: lookout.InlineRender, head: integer, base: { win: integer, buf: integer } }

---The cursor line and the render's open folds (by range) of a path shown before.
---@class lookout.file_pane.Carry
---@field line integer
---@field open table<string, true>

---Where an object buffer's name and fugitive's object root come from (shell/object_buf).
---@class lookout.file_pane.Objects
---@field repo_key string
---@field common_dir string

---@class lookout.FilePane
---@field private objects lookout.file_pane.Objects
---@field private shown table<integer, lookout.file_pane.Shown>                         tabpage -> its pane
---@field private signs table<integer, table<lookout.RepoPath, lookout.ThreadSign[]>>    tabpage -> path -> signs
local FilePane = {}
FilePane.__index = FilePane

---@param objects lookout.file_pane.Objects
---@return lookout.FilePane
function M.new(objects)
  return setmetatable({ objects = objects, shown = {}, signs = {} }, FilePane)
end

-- Windows and buffers ---------------------------------------------------------------------------------------

---@param fold lookout.LineRange
---@return string
local function fold_key(fold)
  return fold.first .. ":" .. fold.last
end

---The window of `page` showing `shown`'s head (never the base window), or nil when the user closed it.
---@param page integer
---@param shown lookout.file_pane.Shown
---@return integer?
local function head_window(page, shown)
  if not tab.is_open(page) then
    return nil
  end
  local base = shown.layout == "split" and shown.base.win or nil
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(page)) do
    if win ~= base and vim.api.nvim_win_get_buf(win) == shown.head then
      return win
    end
  end
  return nil
end

---@param win integer
---@param options table<string, any>
local function set_local(win, options)
  for name, value in pairs(options) do
    vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
end

---@param buf integer
local function clear_marks(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    for _, ns in ipairs({ INLINE, HUNKS, SIGNS }) do
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
  end
end

---@param buf integer
local function wipe(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

---The cursor line and which of `render`'s folds are open in `win`.
---@param win integer
---@param render lookout.InlineRender
---@return lookout.file_pane.Carry
local function capture(win, render)
  local open = {}
  vim.api.nvim_win_call(win, function()
    for _, fold in ipairs(render.folds) do
      if vim.fn.foldclosed(fold.first) == -1 then
        open[fold_key(fold)] = true
      end
    end
  end)
  return { line = vim.api.nvim_win_get_cursor(win)[1], open = open }
end

---Closes a base window and wipes its buffer (bufhidden=wipe already did, unless another window still
---showed it).
---@param base { win: integer, buf: integer }
local function close_base(base)
  if vim.api.nvim_win_is_valid(base.win) then
    vim.api.nvim_win_close(base.win, true)
  end
  wipe(base.buf)
end

---Undoes the split of `shown`, if any: the base window closed, its buffer wiped, the head out of diff mode.
---@param page integer
---@param shown lookout.file_pane.Shown
local function unsplit(page, shown)
  if shown.layout ~= "split" then
    return
  end
  close_base(shown.base)
  local win = head_window(page, shown)
  if win and vim.wo[win].diff then
    vim.api.nvim_win_call(win, function()
      vim.cmd("diffoff")
    end)
  end
end

---Anchors ]c / [c on `buf`: a mark on each of `lines`.
---@param buf integer
---@param lines integer[]
local function draw_hunks(buf, lines)
  for _, line in ipairs(lines) do
    vim.api.nvim_buf_set_extmark(buf, HUNKS, line - 1, 0, {})
  end
end

---The base lines ]c / [c land on in the split's base window, strictly ascending, one per base side of a
---change in `render`: its first deleted base line, or for an insertion the base line after it, clamped to
---1 .. max(1, `base_count`); changes whose sides clamp to one line (an insertion ending the file after a
---change on the base's last line) share one stop. Pure. A change starting at head line `at` (its first
---added line, or the line its deleted lines show above) starts in the base at `at` plus what the changes
---above it deleted minus what they added.
---@param render lookout.InlineRender
---@param base_count integer
---@return integer[]
function M.base_hunks(render, base_count)
  local size = {} -- head line a change starts at -> { deleted, added }
  local function change(at)
    size[at] = size[at] or { deleted = 0, added = 0 }
    return size[at]
  end
  for _, v in ipairs(render.virt_lines) do
    change(v.above).deleted = #v.lines
  end
  local run, prev -- a change's added lines are one run of consecutive lines
  for _, line in ipairs(render.added) do
    run = line == (prev or -1) + 1 and run or line
    change(run).added = change(run).added + 1
    prev = line
  end
  local starts = vim.tbl_keys(size)
  table.sort(starts)
  local hunks, shift = {}, 0
  for _, at in ipairs(starts) do
    local line = math.max(1, math.min(at + shift, base_count))
    if line ~= hunks[#hunks] then
      hunks[#hunks + 1] = line
    end
    shift = shift + size[at].deleted - size[at].added
  end
  return hunks
end

---Opens a window left of `win` on a new read-only safe_buf buffer holding `file`'s base, its hunks
---anchored for ]c / [c, highlighted as the path is, not yet in diff mode; nothing else on screen changes.
---Raises if Neovim refuses the split, wiping the unshown buffer.
---@param win integer
---@param file lookout.PaneFile
---@return { win: integer, buf: integer }
local function open_base(win, file)
  local filetype = vim.filetype.match({ filename = file.path, contents = file.base_lines })
  local buf = safe_buf.create({ kind = "scratch", filetype = filetype }).bufnr
  local ok, opened = pcall(function()
    safe_buf.set_lines(buf, 0, -1, file.base_lines)
    vim.bo[buf].modifiable = false
    draw_hunks(buf, M.base_hunks(file.render, #file.base_lines))
    return vim.api.nvim_open_win(buf, false, { split = "left", win = win })
  end)
  if not ok then
    wipe(buf)
    error(opened, 0)
  end
  return { win = opened, buf = buf }
end

---The loaded buffer holding `file`'s head, shown in no new window: the object buffer (shell/object_buf),
---or the real file of a worktree through safe_buf.load_file, a listed buffer that is the user's own
---(its modelines follow the user's 'modeline'). A worktree buffer already loaded is answered as it is,
---edits included. Raises when object_buf or the file's load refuses, leaving no buffer this call added.
---@param objects lookout.file_pane.Objects
---@param file lookout.PaneFile
---@return integer
local function load_head(objects, file)
  if file.kind == "object" then
    return object_buf.open({
      repo_key = objects.repo_key,
      common_dir = objects.common_dir,
      sha = file.sha,
      path = file.path,
      lines = file.lines,
      deleted = file.deleted,
    })
  end
  return safe_buf.load_file(file.abs)
end

---Shows `buf` in `win`. The buffer the window showed before is hidden, never abandoned with unsaved
---changes.
---@param win integer
---@param buf integer
local function show(win, buf)
  if vim.api.nvim_win_get_buf(win) ~= buf then
    vim.api.nvim_win_call(win, function()
      vim.cmd(("hide buffer %d"):format(buf))
    end)
  end
end

-- Drawing ------------------------------------------------------------------------------------------------

---The lines `head` holds: a real file's as they are now, unsaved edits included, else the version's own.
---@param file lookout.PaneFile
---@param head integer
---@return string[]
local function lines_now(file, head)
  if file.kind == "object" then
    return file.lines
  end
  return content.of_buffer(vim.api.nvim_buf_get_lines(head, 0, -1, true), file.lines)
end

---Where a line of `file`'s version is in `head` now.
---@param file lookout.PaneFile
---@param head integer
---@return fun(line: integer): integer
local function in_buffer(file, head)
  return inline.line_map(file.lines, lines_now(file, head))
end

---Draws `render` inline on `buf`: deleted lines, added lines and changed words.
---@param buf integer
---@param render lookout.InlineRender
local function draw_inline(buf, render)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, true)
  local count = #lines
  for _, v in ipairs(render.virt_lines) do
    local below = v.above > count -- a deletion ending the file shows under its last line
    vim.api.nvim_buf_set_extmark(buf, INLINE, (below and count or v.above) - 1, 0, {
      virt_lines = safe_buf.virt_lines(v.lines, DELETED_HL),
      virt_lines_above = not below,
    })
  end
  for _, line in ipairs(render.added) do
    vim.api.nvim_buf_set_extmark(buf, INLINE, line - 1, 0, { line_hl_group = ADDED_HL })
  end
  for _, w in ipairs(render.words) do
    local len = #(lines[w.line] or "")
    local col, end_col = math.min(w.col, len), math.min(w.end_col, len)
    if end_col > col then
      vim.api.nvim_buf_set_extmark(buf, INLINE, w.line - 1, col, { end_col = end_col, hl_group = WORD_HL })
    end
  end
end

---Replaces `buf`'s signs with `signs`, each on the line `place` answers for its own. The buffer has that line
---(line_map keeps inside it), so no thread or draft goes unseen and ]t reaches it.
---@param buf integer
---@param signs lookout.ThreadSign[]
---@param place fun(line: integer): integer
local function draw_signs(buf, signs, place)
  vim.api.nvim_buf_clear_namespace(buf, SIGNS, 0, -1)
  for _, s in ipairs(signs) do
    local look = SIGN[s.state]
    vim.api.nvim_buf_set_extmark(buf, SIGNS, place(s.line) - 1, 0, { sign_text = look.text, sign_hl_group = look.hl })
  end
end

---Folds `folds` in `win` (manual folds, closed), every earlier fold removed, opening those `open` names.
---@param win integer
---@param folds lookout.LineRange[]
---@param open table<string, true>
local function fold(win, folds, open)
  local count = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win))
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! zE")
    for _, f in ipairs(folds) do
      if f.first <= count then
        vim.cmd(("%d,%dfold"):format(f.first, math.min(f.last, count)))
        if open[fold_key(f)] then
          vim.cmd(("%dfoldopen"):format(f.first))
        end
      end
    end
  end)
end

---Moves `win`'s cursor to the `count`-th (default 1) distinct row of `ns`'s extmarks past the cursor
---line in direction `dir`, or the farthest when fewer lie that way. Answers the 1-based line, or nil,
---the cursor left where it is, when none does. The move is a normal-mode command in `win`, as a motion
---typed there, so a split's other diff window follows it (scrollbind, cursorbind); the jumplist is kept.
---@param win integer
---@param ns integer
---@param dir 1|-1
---@param count integer?
---@return integer?
local function jump(win, ns, dir, count)
  local row = vim.api.nvim_win_get_cursor(win)[1] - 1
  local marks = vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(win), ns, 0, -1, {})
  local ahead = {} -- distinct rows that way, nearest first
  for i = dir > 0 and 1 or #marks, dir > 0 and #marks or 1, dir do
    local r = marks[i][2]
    if (r - row) * dir > 0 and ahead[#ahead] ~= r then
      ahead[#ahead + 1] = r
    end
  end
  if #ahead == 0 then
    return nil
  end
  local line = ahead[math.min(count or 1, #ahead)] + 1
  vim.api.nvim_win_call(win, function()
    vim.cmd(("keepjumps normal! %dG0"):format(line))
  end)
  return line
end

-- The pane ------------------------------------------------------------------------------------------------

---Drops what is kept for tabs that are gone.
---@private
function FilePane:forget_closed()
  for _, kept in ipairs({ self.shown, self.signs }) do
    for page in pairs(kept) do
      if not tab.is_open(page) then
        kept[page] = nil
      end
    end
  end
end

---Shows `file` in `page`'s pane, inline or split (ReviewViewPort.show_file). The cursor goes to `line` of
---the version reviewed, wherever a real file has it now; without one, showing the path the pane already
---shows keeps its cursor line and the folds the user opened, in either layout, and another path starts at
---line 1 with every fold closed. The path's signs are drawn. The cursor stays in the pane when it was
---there (in either split window). Answers what the pane shows now, its cursor line and stops in the
---buffer's lines, or nil, doing nothing, for a tab that is gone or not a review tab.
---Raises when object_buf or Neovim refuses, before anything shown changes: the pane, its marks and what
---it keeps stay as they were, and no buffer or window this call made is left.
---@param page integer
---@param file lookout.PaneFile
---@param layout "inline"|"split"
---@param line integer?
---@return lookout.PaneShown?
function FilePane:show_file(page, file, layout, line)
  self:forget_closed()
  local current = vim.api.nvim_get_current_win()
  local win = tab.pane(page)
  if not win then
    return nil
  end
  local prev, carry, in_pane = self.shown[page], nil, false
  if prev then
    local prev_win = head_window(page, prev)
    in_pane = current == prev_win or (prev.layout == "split" and current == prev.base.win)
    if prev_win and prev.file.path == file.path then
      carry = capture(prev_win, prev.drawn)
    end
  end

  -- What Neovim or object_buf may refuse comes first, beside what is shown: the new base window and
  -- the head's buffer. A refusal undoes it, leaving `prev` on screen and in the record.
  local base = layout == "split" and open_base(win, file) or nil
  local ok, head = pcall(load_head, self.objects, file)
  if not ok then
    if base then
      close_base(base)
    end
    error(head, 0)
  end

  -- The swap: `prev` off the screen, `file` on, the record with it.
  if prev then
    unsplit(page, prev)
    if prev.head ~= head then
      clear_marks(prev.head)
    end
  end
  show(win, head)
  local drawn, stops = inline.translate(file.render, file.lines, lines_now(file, head))
  local place = in_buffer(file, head)
  self.shown[page] = base and { layout = "split", file = file, drawn = drawn, head = head, base = base }
    or { layout = "inline", file = file, drawn = drawn, head = head }

  vim.api.nvim_buf_clear_namespace(head, INLINE, 0, -1)
  vim.api.nvim_buf_clear_namespace(head, HUNKS, 0, -1)
  draw_hunks(head, drawn.hunks)
  if base then
    for _, w in ipairs({ base.win, win }) do
      vim.api.nvim_win_call(w, function()
        vim.cmd("diffthis")
      end)
    end
  else
    draw_inline(head, drawn)
  end
  set_local(win, PANE_OPTIONS)
  fold(win, drawn.folds, carry and carry.open or {})
  local count = vim.api.nvim_buf_line_count(head)
  local at = line and place(line) or carry and carry.line or 1
  at = math.max(1, math.min(at, count))
  vim.api.nvim_win_set_cursor(win, { at, 0 })
  draw_signs(head, (self.signs[page] or {})[file.path] or {}, place)
  if in_pane then
    vim.api.nvim_set_current_win(win)
  end
  return { head = head, base = base and base.buf, line = at, stops = stops }
end

---Keeps `signs` as `path`'s signs in `page` (SignsView.set), replacing earlier ones, and draws them now
---when the pane shows `path`, each where the buffer has its line now. A tab that is gone keeps nothing.
---@param page integer
---@param path lookout.RepoPath
---@param signs lookout.ThreadSign[]
function FilePane:set_signs(page, path, signs)
  self:forget_closed()
  if not tab.is_open(page) then
    return
  end
  self.signs[page] = self.signs[page] or {}
  self.signs[page][path] = signs
  local shown = self.shown[page]
  if shown and shown.file.path == path and vim.api.nvim_buf_is_valid(shown.head) then
    draw_signs(shown.head, signs, in_buffer(shown.file, shown.head))
  end
end

---Where a line of the version `page`'s pane shows is in its head buffer now, as its signs are placed; nil when
---the pane shows no file.
---@param page integer
---@return (fun(line: integer): integer)?
function FilePane:line_map(page)
  local shown = self.shown[page]
  if not (shown and vim.api.nvim_buf_is_valid(shown.head)) then
    return nil
  end
  return in_buffer(shown.file, shown.head)
end

---]c (dir 1) / [c (dir -1), `count` times (default 1): moves the cursor to the next or previous hunk, in
---the pane's head window, or in the split's base window when the cursor is there (onto each hunk's base
---side). The focus does not move. Answers the line moved to, or nil when there is none that way or the
---tab shows no file.
---@param page integer
---@param dir 1|-1
---@param count integer?
---@return integer?
function FilePane:jump_hunk(page, dir, count)
  local shown = self.shown[page]
  local win = shown and head_window(page, shown)
  if not win then
    return nil
  end
  local current = vim.api.nvim_get_current_win()
  if shown.layout == "split" and current == shown.base.win then
    win = current
  end
  return jump(win, HUNKS, dir, count)
end

---]t (dir 1) / [t (dir -1), `count` times (default 1): moves the pane's cursor to the next or previous
---line carrying a thread or draft sign. Answers the line, or nil when there is none that way or the tab
---shows no file.
---@param page integer
---@param dir 1|-1
---@param count integer?
---@return integer?
function FilePane:jump_sign(page, dir, count)
  local shown = self.shown[page]
  local win = shown and head_window(page, shown)
  if not win then
    return nil
  end
  return jump(win, SIGNS, dir, count)
end

-- Highlights ----------------------------------------------------------------------------------------------

---AS-038's colours, pairwise distinct: open amber (waiting on someone), resolved grey (settled), pending
---blue (my draft).
---@type table<lookout.ThreadSignHl, { fg: integer, ctermfg: integer }>
local SIGN_COLORS = {
  LookoutThreadOpen = { fg = 0xe5c07b, ctermfg = 180 },
  LookoutThreadResolved = { fg = 0x7f848e, ctermfg = 245 },
  LookoutThreadPending = { fg = 0x61afef, ctermfg = 75 },
}

---Defines the three lookout.ThreadSignHl groups as defaults: a group the user or a colorscheme already
---defines keeps its definition. Idempotent, so it can run again after `:colorscheme` cleared them.
function M.define_highlights()
  for group, color in pairs(SIGN_COLORS) do
    vim.api.nvim_set_hl(0, group, { fg = color.fg, ctermfg = color.ctermfg, default = true })
  end
end

return M
