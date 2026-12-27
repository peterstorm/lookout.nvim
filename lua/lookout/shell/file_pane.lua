-- The review tab's file pane (FR-033, AS-025, AS-026, FR-037, AS-038): one changed file, drawn in the
-- pane window shell/tab keeps right of the panel. It draws only; what to show comes from Review
-- (core/inline's InlineRender) and Comments (core/threads' ThreadSigns).
--
--   * inline: the head's own lines, nothing added to the buffer. Deleted base lines are virtual lines
--     through safe_buf.virt_lines (AD-8) in DiffDelete, added lines a DiffAdd line highlight, changed
--     words DiffText, unchanged runs closed manual folds.
--   * split: the base in a read-only safe_buf buffer left of the head, both in diff mode; the head keeps
--     the render's manual folds. Switching layout, or showing the same path again, carries the cursor
--     line and which of the render's folds were open; at another version of the file (another commit's, a
--     pushed head's) the cursor goes to the line that has the same code.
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
-- signs are extmarks, so on an editable worktree file the jumps follow the user's edits as the marks do.
--
-- A buffer the pane stops showing, for another file or because the review ended (`release`), is left as the
-- user would have it: it loses every mark the pane drew on it, and its unsaved edits stay. Neovim also keeps a
-- buffer's last window options and folds, and gives them to the next window that shows it, so the head's window
-- gets back the options it had, without the pane's folds, before it lets a buffer go, also when the user closes
-- it. When the user opened another file in that window, the buffer went with the pane's look: it is shown once
-- more to give it its own, in the pane as its next file is shown, or in a window opened for that alone as the
-- review ends.
--
-- The pane is one window, the one its file was last shown in. Neovim gives a window opened on a buffer the look of
-- one that shows it: a window the user splits off the pane, or opens on its file in any tab (gF, :tabedit), would
-- have the pane's folds and options, for good. It is the user's own, so it gets their look as it opens (undress).
--
-- Marks are the buffer's, not a tab's, and two review tabs, of any two Sessions, may show the same buffer: what
-- each shows is kept once for all panes (`shown`). Of tabs only one is on screen, so the marks are that one's: it
-- draws its own as it is entered, and a tab behind it draws none over them.

local content = require("lookout.core.content")
local inline = require("lookout.core.inline")
local object_buf = require("lookout.shell.object_buf")
local safe_buf = require("lookout.shell.safe_buf")
local tab = require("lookout.shell.tab")
local windows = require("lookout.shell.windows")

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

---The base window's in a split: the render's folds there too, in place of diff mode's own, which keep more
---lines open.
local BASE_OPTIONS = { foldmethod = "manual", foldenable = true, foldlevel = 0 }

---What a tab's pane shows: the file, its render as drawn, the buffer holding its head and, in split mode
---only, the base's window and buffer.
---`win` is the pane, the window it was shown in; `own` what that had in place of PANE_OPTIONS when it began to show
---that buffer.
---@alias lookout.file_pane.Shown
---| { layout: "inline", file: lookout.PaneFile, drawn: lookout.InlineRender, head: integer, win: integer, own: table<string, any> }
---| { layout: "split", file: lookout.PaneFile, drawn: lookout.InlineRender, head: integer, win: integer, own: table<string, any>, base: { win: integer, buf: integer } }

---The cursor line and the render's open folds (by range) of a path shown before.
---@class lookout.file_pane.Carry
---@field line integer
---@field open table<string, true>

---Where an object buffer's name and fugitive's object root come from (shell/object_buf).
---@class lookout.file_pane.Objects
---@field repo_key string
---@field common_dir string

-- Both by tabpage: a tab has one pane, and a handle is never used again.
local shown = {} ---@type table<integer, lookout.file_pane.Shown>
local signs_of = {} ---@type table<integer, table<lookout.RepoPath, lookout.ThreadSign[]>>  by path

---@class lookout.FilePane
---@field private objects lookout.file_pane.Objects
local FilePane = {}
FilePane.__index = FilePane

---@param objects lookout.file_pane.Objects
---@return lookout.FilePane
function M.new(objects)
  return setmetatable({ objects = objects }, FilePane)
end

-- Windows and buffers ---------------------------------------------------------------------------------------

---@param fold lookout.LineRange
---@return string
local function fold_key(fold)
  return fold.first .. ":" .. fold.last
end

---The window of `page` showing `s`'s head: the pane, or when the user closed it or went to another file there,
---another of theirs that does; nil for none.
---@param page integer
---@param s lookout.file_pane.Shown
---@return integer?
local function head_window(page, s)
  if not tab.is_open(page) then
    return nil
  end
  local on_head = vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_buf(win) == s.head
  end, vim.api.nvim_tabpage_list_wins(page))
  return vim.list_contains(on_head, s.win) and s.win or on_head[1]
end

---@param win integer
---@param options table<string, any>
local function set_local(win, options)
  for name, value in pairs(options) do
    vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
end

---What `win` has in place of the pane's options.
---@param win integer
---@return table<string, any>
local function own_options(win)
  local own = {}
  for name in pairs(PANE_OPTIONS) do
    own[name] = vim.api.nvim_get_option_value(name, { win = win })
  end
  return own
end

---Gives `win`, the head's, back to its buffer: out of diff mode, the pane's folds gone, its own options set.
---@param win integer
---@param own table<string, any>
local function restore(win, own)
  windows.diff(win, false)
  vim.api.nvim_win_call(win, function()
    if vim.wo.foldmethod == "manual" then
      vim.cmd("normal! zE")
    end
  end)
  set_local(win, own)
end

---Gives `win` the user's look, when it is not a pane and has the look of one on its buffer.
---@param win integer
local function undress(win)
  local buf, own = vim.api.nvim_win_get_buf(win), nil
  for page, s in pairs(shown) do
    if s.head == buf then
      if head_window(page, s) == win then
        return
      end
      own = s.own
    end
  end
  if own and vim.deep_equal(own_options(win), PANE_OPTIONS) then
    restore(win, own)
  end
end

---Runs `body` on a window showing `buf`, opened for it alone and closed after it: no autocommand runs, nothing is
---drawn, and a buffer that was not loaded is not left loaded.
---@param buf integer
---@param body fun(win: integer)
local function in_passing(buf, body)
  local loaded, ignored, short = vim.api.nvim_buf_is_loaded(buf), vim.o.eventignore, vim.o.shortmess
  vim.o.eventignore = "all"
  vim.o.shortmess = short .. "A" -- loading it asks nothing about a swap file
  local ok, err = pcall(function()
    local win = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 0, col = 0, width = 1, height = 1, focusable = false })
    local done, raised = pcall(body, win)
    vim.api.nvim_win_close(win, true)
    if not loaded and vim.api.nvim_buf_is_loaded(buf) then
      vim.api.nvim_buf_delete(buf, { unload = true })
    end
    assert(done, raised)
  end)
  vim.o.eventignore, vim.o.shortmess = ignored, short
  if not ok then
    error(err, 0)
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
  windows.close(base.win)
  windows.wipe(base.buf)
end

---Undoes the split of `s`, if any: the base window closed, its buffer wiped, the head out of diff mode.
---@param page integer
---@param s lookout.file_pane.Shown
local function unsplit(page, s)
  if s.layout ~= "split" then
    return
  end
  close_base(s.base)
  local win = head_window(page, s)
  if win then
    windows.diff(win, false)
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

---The changes of `render`, top down: the head line each starts at (its first added line, or the line its
---deleted lines show above) and how many base lines more than head lines it has. A head line is in the base at
---itself plus the `shift` of every change above it. Pure.
---@param render lookout.InlineRender
---@return { at: integer, shift: integer }[]
local function changes_of(render)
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
  return vim.tbl_map(function(at)
    return { at = at, shift = size[at].deleted - size[at].added }
  end, starts)
end

---The base lines ]c / [c land on in the split's base window, strictly ascending, one per base side of a
---change in `render`: its first deleted base line, or for an insertion the base line after it, clamped to
---1 .. max(1, `base_count`); changes whose sides clamp to one line (an insertion ending the file after a
---change on the base's last line) share one stop. Pure.
---@param render lookout.InlineRender
---@param base_count integer
---@return integer[]
function M.base_hunks(render, base_count)
  local hunks, shift = {}, 0
  for _, c in ipairs(changes_of(render)) do
    local line = math.max(1, math.min(c.at + shift, base_count))
    if line ~= hunks[#hunks] then
      hunks[#hunks + 1] = line
    end
    shift = shift + c.shift
  end
  return hunks
end

---The base's lines of each of `render`'s folds, in order: both windows of a split fold the same code, so they
---stay level. Pure.
---@param render lookout.InlineRender
---@return lookout.LineRange[]
function M.base_folds(render)
  local changes, next_change, shift = changes_of(render), 1, 0
  return vim.tbl_map(function(f)
    while changes[next_change] and changes[next_change].at <= f.first do
      shift = shift + changes[next_change].shift
      next_change = next_change + 1
    end
    return { first = f.first + shift, last = f.last + shift }
  end, render.folds)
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
    return windows.open(buf, { split = "left", win = win })
  end)
  if not ok then
    windows.wipe(buf)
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

---Gives the pane showing `s` its look: diff mode in a split, its options, its folds with those `open` names open.
---@param s lookout.file_pane.Shown
---@param open table<string, true>
local function dress(s, open)
  if s.layout == "split" then
    windows.diff(s.win, true)
  end
  set_local(s.win, PANE_OPTIONS)
  fold(s.win, s.drawn.folds, open)
end

---Gives the base window of `s`, a split, its look: that of the pane, over the base's lines of the same folds.
---@param s lookout.file_pane.Shown
---@param open table<string, true>
local function dress_base(s, open)
  local folds, base_open = M.base_folds(s.file.render), {}
  for i, f in ipairs(s.file.render.folds) do
    base_open[fold_key(folds[i])] = open[fold_key(f)]
  end
  windows.diff(s.base.win, true)
  set_local(s.base.win, BASE_OPTIONS)
  fold(s.base.win, folds, base_open)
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

---The review tabs with `buf` in a window as their pane's head, the current one first.
---@param buf integer
---@return integer[]
local function tabs_showing(buf)
  local current = vim.api.nvim_get_current_tabpage()
  local pages = vim.tbl_filter(function(page)
    return shown[page].head == buf and head_window(page, shown[page]) ~= nil
  end, vim.tbl_keys(shown))
  table.sort(pages, function(a, b)
    if (a == current) ~= (b == current) then
      return a == current
    end
    return a < b
  end)
  return pages
end

---Whether the marks on the head of what `page` shows are its to draw: not while the tab on screen shows it too.
---@param page integer
---@return boolean
local function draws(page)
  local first = tabs_showing(shown[page].head)[1]
  return first == nil or first == page or first ~= vim.api.nvim_get_current_tabpage()
end

---Replaces every mark on the head of what `page` shows with this tab's, over the lines it holds now, if they are
---its to draw. Answers the stops of its render there and the lines' places.
---@param page integer
---@return lookout.PaneStop[] stops
---@return fun(line: integer): integer place
local function draw(page)
  local s = shown[page]
  local drawn, stops = inline.translate(s.file.render, s.file.lines, lines_now(s.file, s.head))
  local place = in_buffer(s.file, s.head)
  s.drawn = drawn
  if draws(page) then
    clear_marks(s.head)
    draw_hunks(s.head, drawn.hunks)
    if s.layout == "inline" then
      draw_inline(s.head, drawn)
    end
    draw_signs(s.head, (signs_of[page] or {})[s.file.path] or {}, place)
  end
  return stops, place
end

---After a pane stopped showing `buf`: its marks go, or are drawn for a tab whose pane still shows it.
---@param buf integer
local function let_go(buf)
  clear_marks(buf)
  local page = tabs_showing(buf)[1]
  if page then
    draw(page)
  end
end

-- The pane ------------------------------------------------------------------------------------------------

---Forgets what `page` shows: the head loses this pane's marks and gets back the options its window had, whether
---that window still shows it or not. Answers the window, nil when it shows another buffer or is gone.
---@param page integer
---@param s lookout.file_pane.Shown   the page's
---@return integer?
local function drop(page, s)
  shown[page] = nil
  let_go(s.head)
  local win = head_window(page, s)
  if win then
    restore(win, s.own)
  elseif vim.api.nvim_buf_is_valid(s.head) then
    in_passing(s.head, function(w)
      restore(w, s.own)
    end)
  end
  return win
end

---Ends what is kept for `page`, as the review in it ended (drop). Call it before the tab closes, and once it
---has (`:tabclose`). Does nothing for a tab that shows nothing.
---@param page integer
function M.release(page)
  local s = shown[page]
  signs_of[page] = nil
  if s then
    drop(page, s)
  end
end

---Ends what is kept for tabs that are gone.
local function forget_closed()
  for _, kept in ipairs({ shown, signs_of }) do
    for _, page in ipairs(vim.tbl_keys(kept)) do
      if not tab.is_open(page) then
        M.release(page)
      end
    end
  end
end

local group = vim.api.nvim_create_augroup("lookout.file_pane", { clear = true })

-- WinNew: a split, and :tabedit of the same file, enter no buffer.
vim.api.nvim_create_autocmd({ "WinNew", "BufWinEnter" }, {
  group = group,
  desc = "lookout: a window of the user's on the pane's file has the user's look",
  callback = function()
    undress(vim.api.nvim_get_current_win())
  end,
})

vim.api.nvim_create_autocmd("TabEnter", {
  group = group,
  desc = "lookout: a file two review tabs show has the marks of the one on screen",
  callback = function()
    local page = vim.api.nvim_get_current_tabpage()
    local s = shown[page]
    local pages = s and tabs_showing(s.head) or {}
    if pages[1] == page and #pages > 1 then
      draw(page)
    end
  end,
})

-- A window the user closes (`:q`, `:tabclose`) hands its options and folds to its buffer as it goes.
vim.api.nvim_create_autocmd("WinClosed", {
  group = group,
  desc = "lookout: a closed pane window leaves its file no pane options",
  callback = function(ev)
    local win = tonumber(ev.match) --[[@as integer]]
    for page, s in pairs(shown) do
      if head_window(page, s) == win then
        restore(win, s.own)
      end
    end
  end,
})

---Shows `file` in `page`'s pane, inline or split (ReviewViewPort.show_file). The cursor goes to `line` of
---the version reviewed, wherever a real file has it now; without one, showing the path the pane already
---shows keeps its cursor line (in another version of the file, the line with the same code) and the folds the
---user opened, in either layout, and another path starts at line 1 with every fold closed. The path's signs are
---drawn. The cursor stays in the pane when it was there (in either split window). Answers what the pane shows now,
---its cursor line and stops in the buffer's lines, or nil, doing nothing, for a tab that is gone or not a review
---tab.
---Raises when object_buf or Neovim refuses: the pane, its marks and what it keeps are then as they were, and no
---buffer or window this call made is left. An autocommand that raises is no refusal (shell/windows), but for one
---that does while the file is read: what it left of the file cannot be known (safe_buf.load_file).
---@param page integer
---@param file lookout.PaneFile
---@param layout "inline"|"split"
---@param line integer?
---@return lookout.PaneShown?
function FilePane:show_file(page, file, layout, line)
  forget_closed()
  local current = vim.api.nvim_get_current_win()
  local prev = shown[page]
  local prev_win = prev and head_window(page, prev)
  local win = prev_win or tab.pane(page)
  if win and prev and prev.layout == "split" and win == prev.base.win then
    close_base(prev.base) -- the user closed the head's window: what is left of the split is no pane
    win = tab.pane(page)
  end
  if not win then
    return nil
  end
  local in_pane = prev ~= nil and (current == prev_win or (prev.layout == "split" and current == prev.base.win))
  local was = prev and prev_win and capture(prev_win, prev.drawn)

  -- What may be refused comes first, beside what is shown: the new base window, the head's buffer, and that buffer
  -- in the pane. A refusal undoes it all, leaving `prev` on screen and in the record.
  local known = vim.api.nvim_list_bufs()
  local base, head ---@type { win: integer, buf: integer }?, integer?
  local stays, undressed = false, false
  local ok, refusal = pcall(function()
    base = layout == "split" and open_base(win, file) or nil
    head = load_head(self.objects, file)
    if prev and vim.api.nvim_buf_is_valid(prev.head) then
      windows.show(win, prev.head) -- the pane went to another file: `prev` comes back, to be let go as any other
      stays = prev.head == head
      if not stays then
        restore(win, prev.own)
        undressed = true
      end
    end
    windows.show(win, head)
  end)
  if not ok then
    if base then
      close_base(base)
    end
    if head and not vim.list_contains(known, head) then
      windows.wipe(head)
    end
    if prev and undressed then
      prev.win = win
      dress(prev, was and was.open or {})
    end
    error(refusal, 0)
  end
  head = assert(head)

  if prev then
    unsplit(page, prev)
  end
  if not stays then
    undress(win) -- the look of another tab's pane, when that shows the file too
  end
  local own = stays and prev and prev.own or own_options(win)
  shown[page] = base and { layout = "split", file = file, drawn = file.render, head = head, win = win, own = own, base = base }
    or { layout = "inline", file = file, drawn = file.render, head = head, win = win, own = own }
  local carry = was and prev and prev.file.path == file.path and was or nil
  if prev and not stays then
    if carry then
      carry.line = inline.line_in(lines_now(prev.file, prev.head), lines_now(file, head), carry.line)
    end
    let_go(prev.head)
  end
  local stops, place = draw(page)
  local open = carry and carry.open or {}
  dress(shown[page], open)
  if base then
    dress_base(shown[page], open)
  end
  local count = vim.api.nvim_buf_line_count(head)
  local at = line and place(line) or carry and carry.line or 1
  at = math.max(1, math.min(at, count))
  vim.api.nvim_win_set_cursor(win, { at, 0 })
  if in_pane then
    windows.enter(win)
  end
  return { head = head, base = base and base.buf, line = at, stops = stops }
end

---Shows no file in `page`'s pane (ReviewViewPort.clear_pane): the one it showed is let go as when another is
---shown, a split's base window closed, and an empty buffer is in the pane. A window the user opened another file in
---keeps that. The signs of every path stay kept. Does nothing for a tab that shows nothing.
---@param page integer
function FilePane:clear(page)
  forget_closed()
  local s = shown[page]
  if not s then
    return
  end
  unsplit(page, s)
  local win = drop(page, s)
  if win then
    tab.empty(win)
  end
end

---Keeps `signs` as `path`'s signs in `page` (SignsView.set), replacing earlier ones, and draws them now
---when the pane shows `path`, each where the buffer has its line now. A tab that is gone keeps nothing.
---@param page integer
---@param path lookout.RepoPath
---@param signs lookout.ThreadSign[]
function FilePane:set_signs(page, path, signs)
  forget_closed()
  if not tab.is_open(page) then
    return
  end
  signs_of[page] = signs_of[page] or {}
  signs_of[page][path] = signs
  local s = shown[page]
  if s and s.file.path == path and vim.api.nvim_buf_is_valid(s.head) and draws(page) then
    draw_signs(s.head, signs, in_buffer(s.file, s.head))
  end
end

---Where a line of the version `page`'s pane shows is in its head buffer now, as its signs are placed; nil when
---the pane shows no file.
---@param page integer
---@return (fun(line: integer): integer)?
function FilePane:line_map(page)
  local s = shown[page]
  if not (s and vim.api.nvim_buf_is_valid(s.head)) then
    return nil
  end
  return in_buffer(s.file, s.head)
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
  local s = shown[page]
  local win = s and head_window(page, s)
  if not win then
    return nil
  end
  local current = vim.api.nvim_get_current_win()
  if s.layout == "split" and current == s.base.win then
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
  local s = shown[page]
  local win = s and head_window(page, s)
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
