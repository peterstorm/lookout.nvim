-- shell/file_pane: the review tab's file pane on real tabs, windows, buffers, extmarks and folds. Inline:
-- the head's lines with the base's deleted lines as virtual lines (through safe_buf), added lines and
-- changed words highlighted, unchanged runs folded, ]c / [c on the render's hunks (following edits).
-- Split: base left, head right, both in diff mode, the cursor line and the open/closed folds carried
-- both ways, ]c / [c on the render's hunks in the head window and on each hunk's base side in the base
-- window: one stop per hunk, as inline, where Vim's linematch would stop on every changed line of one;
-- base_hunks, the base window's stops, on plain renders (clamped to the base, one per base side).
-- Thread and draft signs per (tab, path), drawn whenever the path is shown, and ]t / [t onto the signed
-- lines; of two tabs on one buffer the marks are those of the one on screen. The user's own windows on the
-- pane's file, which have the user's look. Autocommands of the user's that raise, and what Neovim refuses.
-- Highlight groups for the three sign states. A worktree file that moved on from the version
-- reviewed: the marks on the lines both have, the line asked for and the stops answered in its own lines.

local inline = require("lookout.core.inline")
local tab = require("lookout.shell.tab")

---The module, asked for in each case: another spec in the same run unloads lookout, and only the copy loaded
---last hears autocommands.
local function file_pane()
  return require("lookout.shell.file_pane")
end

local SHA = ("a"):rep(40)
local OBJECTS = { repo_key = "github.com/o/r", common_dir = "/tmp/lookout-file-pane-git" }

-- base: "line 1" .. "line 30"; head: line 2 changed to "line TWO", base 14-15 deleted, "new a" and
-- "new b" inserted after base 25, base 30 (the last line) deleted. 29 head lines; inline.render gives
-- virt_lines above 2 {line 2}, above 14 {line 14, line 15}, above 30 {line 30}; added {2, 24, 25};
-- words line 2 [5, 8); folds 6-10 and 17-20; hunks {2, 14, 24, 29}.
local BASE, HEAD = {}, { "line 1", "line TWO" }
for i = 1, 30 do
  BASE[i] = "line " .. i
end
for i = 3, 13 do
  HEAD[#HEAD + 1] = "line " .. i
end
for i = 16, 25 do
  HEAD[#HEAD + 1] = "line " .. i
end
vim.list_extend(HEAD, { "new a", "new b" })
for i = 26, 29 do
  HEAD[#HEAD + 1] = "line " .. i
end

-- review_world's src/auth.lua in small: base "local vN = N" for 1..20 but 5 `local secure = false` and
-- 6 `local legacy = 1`; head: 5 changed to `local secure = true`, 6 deleted, `local samesite = "strict"`
-- added after base 15. 20 head lines; inline.render's hunks {5, 15}; the base's hunks {5, 16} (16: the
-- line after the insertion). Vim's linematch splits the first hunk in two: line 5's change and line 6's
-- deletion, a filler line under head line 5.
local AUTH_BASE, AUTH_HEAD = {}, {}
for i = 1, 20 do
  AUTH_BASE[i] = ("local v%d = %d"):format(i, i)
end
AUTH_BASE[5], AUTH_BASE[6] = "local secure = false", "local legacy = 1"
for i, line in ipairs(AUTH_BASE) do
  if i == 5 then
    AUTH_HEAD[#AUTH_HEAD + 1] = "local secure = true"
  elseif i ~= 6 then
    AUTH_HEAD[#AUTH_HEAD + 1] = line
  end
  if i == 15 then
    AUTH_HEAD[#AUTH_HEAD + 1] = 'local samesite = "strict"'
  end
end

local patch = require("support.patch")

---Runs `body` with 'diffopt' as Neovim's default has it (linematch on), restoring it after.
---@param body fun()
local function with_linematch(body)
  patch.with_patched(patch.field(vim.o, "diffopt", "internal,filler,closeoff,linematch:40"), body)
end

local temp_files = {}

after_each_check(function()
  vim.cmd("tabnew")
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  local fresh = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(0, fresh)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= fresh then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  for _, f in ipairs(temp_files) do
    os.remove(f)
  end
  temp_files = {}
end)

-- Fixtures -----------------------------------------------------------------------------------------------

---@param path string
---@param base string[]?
---@param head string[]?
---@return lookout.PaneFile
local function object(path, base, head)
  base, head = base or BASE, head or HEAD
  return { kind = "object", path = path, sha = SHA, lines = head, base_lines = base, render = inline.render(base, head) }
end

---A worktree file on disk holding `disk`, `head` by default: the version its render is of.
---@param path string
---@param base string[]?
---@param head string[]?
---@param disk string[]?
---@return lookout.PaneFile
local function worktree(path, base, head, disk)
  base, head = base or BASE, head or HEAD
  local abs = vim.fn.tempname() .. "_" .. vim.fs.basename(path)
  vim.fn.writefile(disk or head, abs)
  temp_files[#temp_files + 1] = abs
  return { kind = "worktree", path = path, abs = abs, lines = head, base_lines = base, render = inline.render(base, head) }
end

---A review tab and a pane drawing into it.
---@return integer page
---@return table pane
local function fresh()
  return tab.open(), file_pane().new(OBJECTS)
end

-- Observing ----------------------------------------------------------------------------------------------

---The tab's non-floating windows, left to right.
---@param page integer
---@return integer[]
local function windows(page)
  local wins = vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative == ""
  end, vim.api.nvim_tabpage_list_wins(page))
  table.sort(wins, function(a, b)
    return vim.api.nvim_win_get_position(a)[2] < vim.api.nvim_win_get_position(b)[2]
  end)
  return wins
end

---Every extmark of lookout's namespaces in `buf`: { row (0-based), col, details }.
---@param buf integer
---@return { row: integer, col: integer, details: table }[]
local function marks(buf)
  local out = {}
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:find("^lookout") then
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        out[#out + 1] = { row = m[2], col = m[3], details = m[4] }
      end
    end
  end
  table.sort(out, function(a, b)
    if a.row ~= b.row or a.col ~= b.col then
      return a.row < b.row or (a.row == b.row and a.col < b.col)
    end
    return vim.inspect(a.details) < vim.inspect(b.details)
  end)
  return out
end

---The virtual lines drawn: "<row>:<above|below>:<text>|<text>" with each chunk's group checked.
---@param buf integer
---@return string[]
local function virt_lines(buf)
  local out = {}
  for _, m in ipairs(marks(buf)) do
    if m.details.virt_lines then
      local texts = {}
      for i, line in ipairs(m.details.virt_lines) do
        texts[i] = table.concat(vim.tbl_map(function(c)
          return c[1]
        end, line))
        for _, c in ipairs(line) do
          eq("DiffDelete", c[2], "a deleted line is drawn in DiffDelete")
        end
      end
      out[#out + 1] = ("%d:%s:%s"):format(m.row, m.details.virt_lines_above and "above" or "below", table.concat(texts, "|"))
    end
  end
  return out
end

---The 1-based lines carrying a line highlight of `group`.
---@param buf integer
---@param group string
---@return integer[]
local function line_hl(buf, group)
  local out = {}
  for _, m in ipairs(marks(buf)) do
    if m.details.line_hl_group == group then
      out[#out + 1] = m.row + 1
    end
  end
  return out
end

---The spans highlighted with `group`: "<line>:<col>-<end_col>".
---@param buf integer
---@param group string
---@return string[]
local function spans(buf, group)
  local out = {}
  for _, m in ipairs(marks(buf)) do
    if m.details.hl_group == group then
      out[#out + 1] = ("%d:%d-%d"):format(m.row + 1, m.col, m.details.end_col)
    end
  end
  return out
end

---The signs drawn: "<line>:<sign text>:<group>".
---@param buf integer
---@return string[]
local function signs(buf)
  local out = {}
  for _, m in ipairs(marks(buf)) do
    if m.details.sign_hl_group then
      out[#out + 1] = ("%d:%s:%s"):format(m.row + 1, vim.trim(m.details.sign_text or ""), m.details.sign_hl_group)
    end
  end
  return out
end

---@param win integer
---@param line integer
---@return boolean
local function folded(win, line)
  return vim.api.nvim_win_call(win, function()
    return vim.fn.foldclosed(line)
  end) ~= -1
end

---Which of `lines` are folded in `win`: "<line>:folded|open".
---@param win integer
---@param lines integer[]
---@return string[]
local function fold_states(win, lines)
  return vim.tbl_map(function(line)
    return ("%d:%s"):format(line, folded(win, line) and "folded" or "open")
  end, lines)
end

---Opens the fold holding `line` in `win`.
---@param win integer
---@param line integer
local function open_fold(win, line)
  vim.api.nvim_win_call(win, function()
    vim.cmd(("%dfoldopen"):format(line))
  end)
end

---@param win integer
---@return integer
local function cursor(win)
  return vim.api.nvim_win_get_cursor(win)[1]
end

local FOLD_PROBE = { 5, 6, 10, 11, 16, 17, 20, 21 }
local INLINE_FOLDS = { "5:open", "6:folded", "10:folded", "11:open", "16:open", "17:folded", "20:folded", "21:open" }

-- Inline ----------------------------------------------------------------------------------------------------

describe("file_pane inline", function()
  it("shows the head object in the pane, its lines exactly, as a read-only lookout buffer", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    local wins = windows(page)
    eq(2, #wins, "the panel and one pane: no diff windows")
    eq(shown.head, vim.api.nvim_win_get_buf(wins[2]), "the pane shows the head buffer")
    eq(nil, shown.base, "no base buffer inline")
    eq(HEAD, vim.api.nvim_buf_get_lines(shown.head, 0, -1, true), "the buffer holds the head's lines, no more")
    eq(true, vim.b[shown.head].lookout_safe)
    eq(false, vim.bo[shown.head].modifiable)
    eq(false, vim.wo[wins[2]].diff, "not a diff window")
    truthy(vim.endswith(vim.api.nvim_buf_get_name(shown.head), "/src/a.lua"), "named after its path")
  end)

  it("draws the deleted base lines as virtual lines above the line after them, and below the last line at the end", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    eq({ "1:above:line 2", "13:above:line 14|line 15", "28:below:line 30" }, virt_lines(shown.head))
  end)

  it("highlights the added lines with DiffAdd and only those", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    eq({ 2, 24, 25 }, line_hl(shown.head, "DiffAdd"))
  end)

  it("highlights the changed words of a changed line with DiffText", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    eq({ "2:5-8" }, spans(shown.head, "DiffText"))
  end)

  it("folds the unchanged runs beyond the context, closed, and leaves the changes open", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "inline")
    local win = windows(page)[2]
    eq(INLINE_FOLDS, fold_states(win, FOLD_PROBE))
    eq("manual", vim.wo[win].foldmethod)
  end)

  it("puts the cursor on the line asked for, clamped to the file, else on line 1", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "inline", 24)
    local win = windows(page)[2]
    eq(24, cursor(win))
    pane:show_file(page, object("src/b.lua"), "inline", 500)
    eq(29, cursor(win), "clamped to the last line")
    pane:show_file(page, object("src/c.lua"), "inline")
    eq(1, cursor(win), "another file without a line starts at the top")
  end)

  it("sanitizes the deleted lines it draws (AD-8): no control character reaches the screen", function()
    local page, pane = fresh()
    local base = { "keep", "evil \27[31mred\r", "nul\0byte \194\155csi", "keep 2" }
    local head = { "keep", "keep 2" }
    local shown = assert(pane:show_file(page, object("src/evil.lua", base, head), "inline"))
    local drawn = virt_lines(shown.head)
    eq(1, #drawn)
    truthy(not drawn[1]:find("[%z\1-\8\10-\31\127]") and not drawn[1]:find("\194[\128-\159]"), drawn[1])
  end)

  it("draws an empty head's deletion above its one empty line", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/gone.lua", { "a", "b" }, {}), "inline"))
    eq({ "0:above:a|b" }, virt_lines(shown.head))
  end)

  it("re-showing the same file keeps the cursor line and the folds the user opened", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "inline")
    local win = windows(page)[2]
    open_fold(win, 17)
    vim.api.nvim_win_set_cursor(win, { 18, 0 })
    pane:show_file(page, object("src/a.lua"), "inline")
    eq(18, cursor(win))
    eq({ "5:open", "6:folded", "10:folded", "11:open", "16:open", "17:open", "20:open", "21:open" }, fold_states(win, FOLD_PROBE))
  end)

  it("the same file at another version keeps the cursor on the same code, in either layout; the line asked for wins", function()
    for _, layout in ipairs({ "inline", "split" }) do
      local page, pane = fresh()
      pane:show_file(page, object("src/a.lua"), layout)
      local win = assert(tab.pane(page))
      vim.api.nvim_win_set_cursor(win, { 18, 0 })
      local moved = vim.list_extend({ "-- one", "-- two" }, HEAD)
      local other = vim.tbl_extend("force", object("src/a.lua", HEAD, moved), { sha = ("e"):rep(40) })
      eq(20, assert(pane:show_file(page, other, layout)).line, layout)
      eq(20, cursor(assert(tab.pane(page))))
      eq(18, assert(pane:show_file(page, object("src/a.lua"), layout)).line, "and back")
      eq(3, assert(pane:show_file(page, other, layout, 3)).line)
    end
  end)

  it("does nothing for a tab that is not a review tab or is gone", function()
    local pane = file_pane().new(OBJECTS)
    local plain = vim.api.nvim_get_current_tabpage()
    eq(nil, pane:show_file(plain, object("src/a.lua"), "inline"))
    local page = tab.open()
    tab.close(page)
    eq(nil, pane:show_file(page, object("src/a.lua"), "inline"))
    eq(nil, pane:jump_hunk(page, 1))
    eq(nil, pane:jump_sign(page, 1))
  end)
end)

describe("file_pane worktree files", function()
  it("opens the real file in the pane, editable, its review marks on it", function()
    local page, pane = fresh()
    local file = worktree("src/a.lua")
    local shown = assert(pane:show_file(page, file, "inline"))
    eq(vim.uv.fs_realpath(file.abs), vim.uv.fs_realpath(vim.api.nvim_buf_get_name(shown.head)))
    eq("", vim.bo[shown.head].buftype, "a real file buffer")
    eq(true, vim.bo[shown.head].modifiable)
    eq(HEAD, vim.api.nvim_buf_get_lines(shown.head, 0, -1, true))
    eq({ 2, 24, 25 }, line_hl(shown.head, "DiffAdd"))
  end)

  ---HEAD as the user's checkout has it: two lines of theirs on top, and HEAD's line 24 ("new a") rewritten.
  local function moved_on()
    local disk = vim.list_extend({ "-- mine", "-- mine too" }, HEAD)
    disk[26] = "new a, rewritten here"
    return disk
  end

  it("a real file that moved on from the version reviewed has the marks on the lines both share, and none on a line it changed", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, worktree("src/a.lua", BASE, HEAD, moved_on()), "inline"))
    eq({ 4, 27 }, line_hl(shown.head, "DiffAdd"), "line TWO and new b; new a is not what the PR added any more")
    eq({ "4:5-8" }, spans(shown.head, "DiffText"))
    eq({ "3:above:line 2", "15:above:line 14|line 15", "30:below:line 30" }, virt_lines(shown.head))
    local win = windows(page)[2]
    eq({ "7:open", "8:folded", "12:folded", "13:open" }, fold_states(win, { 7, 8, 12, 13 }))
    eq({ 4, 16, 27, 31 }, { pane:jump_hunk(page, 1), pane:jump_hunk(page, 1), pane:jump_hunk(page, 1), pane:jump_hunk(page, 1) })
  end)

  it("group.moved-signs: a real file that moved on has each sign where its line is now, set before the file shows or after", function()
    local page, pane = fresh()
    local at = { { line = 3, state = "open" }, { line = 24, state = "resolved" }, { line = 29, state = "pending" } }
    local want = { "5:●:LookoutThreadOpen", "26:✓:LookoutThreadResolved", "31:✎:LookoutThreadPending" }
    pane:set_signs(page, "src/a.lua", at)
    eq(nil, pane:line_map(page), "no file shown yet")
    local file = worktree("src/a.lua", BASE, HEAD, moved_on())
    local shown = assert(pane:show_file(page, file, "inline", 1))
    eq(want, signs(shown.head), "24 was rewritten: its thread stays in sight, where it was")
    pane:set_signs(page, "src/a.lua", {})
    pane:set_signs(page, "src/a.lua", at)
    eq(want, signs(shown.head))
    eq({ 5, 26, 31 }, { pane:jump_sign(page, 1), pane:jump_sign(page, 1), pane:jump_sign(page, 1) })
    vim.api.nvim_buf_set_lines(shown.head, 0, 1, true, {})
    local now = assert(pane:line_map(page))
    eq({ 4, 25, 30 }, { now(3), now(24), now(29) }, "the map reads the buffer as it is, as the marks moved with it")
    eq({ 4, 25, 30 }, vim.tbl_map(function(s)
      return tonumber(s:match("^%d+"))
    end, signs(shown.head)))
  end)

  it("puts the cursor on the version's line asked for, wherever the real file has it, and answers that line and the stops", function()
    local page, pane = fresh()
    local file = worktree("src/a.lua", BASE, HEAD, moved_on())
    local shown = assert(pane:show_file(page, file, "inline", 14))
    eq(16, cursor(windows(page)[2]))
    eq(16, shown.line)
    eq({ { line = 4, version = 2 }, { line = 16, version = 14 }, { line = 27, version = 25 }, { line = 31, version = 29 } }, shown.stops)
    vim.api.nvim_win_set_cursor(windows(page)[2], { 9, 0 })
    eq(9, assert(pane:show_file(page, file, "inline")).line, "shown again, its cursor stays")
  end)

  it("draws unsaved edits' marks where they moved when the file is shown again", function()
    local page, pane = fresh()
    local file = worktree("src/a.lua")
    local shown = assert(pane:show_file(page, file, "inline"))
    vim.api.nvim_buf_set_lines(shown.head, 0, 0, true, { "-- edited" })
    pane:show_file(page, file, "inline")
    eq({ 3, 25, 26 }, line_hl(shown.head, "DiffAdd"))
  end)

  it("keeps a modified file's changes when another file replaces it, and clears its review marks", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, worktree("src/a.lua"), "inline"))
    pane:set_signs(page, "src/a.lua", { { line = 3, state = "open" } })
    vim.api.nvim_buf_set_lines(shown.head, 0, 0, true, { "-- edited" })
    pane:show_file(page, object("src/b.lua"), "inline")
    truthy(vim.api.nvim_buf_is_loaded(shown.head), "hidden, not unloaded")
    eq(true, vim.bo[shown.head].modified, "the edit kept")
    eq({}, marks(shown.head), "no review mark left on a buffer the pane no longer shows")
  end)

  ---Shows a worktree file carrying modelines at its top and bottom with the user's 'modeline' set to
  ---`modeline`, the global restored after. Answers the head buffer shown.
  ---@param modeline boolean
  ---@return integer head
  ---@return boolean global the user's 'modeline' as show_file left it
  local function show_modelined(modeline)
    local saved = vim.go.modeline
    vim.go.modeline = modeline
    local head = vim.list_extend({ "/* vim: set ts=3: */" }, HEAD)
    table.insert(head, "# vim: set tw=77:")
    local page, pane = fresh()
    local ok, shown = pcall(pane.show_file, pane, page, worktree("src/a.lua", BASE, head), "inline")
    local global = vim.go.modeline
    vim.go.modeline = saved
    assert(ok, shown)
    eq(head, vim.api.nvim_buf_get_lines(shown.head, 0, -1, true), "the file's own lines")
    eq(true, vim.bo[shown.head].modifiable, "edits possible")
    eq(nil, vim.b[shown.head].lookout_safe, "a real file is the user's buffer, not lookout's")
    eq(true, vim.bo[shown.head].buflisted, "listed like a file the user opened")
    eq("manual", vim.wo[windows(page)[2]].foldmethod, "the pane's own window options hold")
    return shown.head, global
  end

  it("loads the file as the user's buffer: its modeline applies when the user's 'modeline' is on", function()
    local head, global = show_modelined(true)
    eq(true, vim.bo[head].modeline, "the user's setting followed")
    eq(3, vim.bo[head].tabstop, "the top modeline applied")
    eq(77, vim.bo[head].textwidth, "the bottom modeline applied")
    eq(true, global, "the global 'modeline' left as the user set it")
  end)

  it("loads the file as the user's buffer: its modeline stays unapplied when the user's 'modeline' is off", function()
    local head, global = show_modelined(false)
    eq(false, vim.bo[head].modeline, "the user's setting followed")
    truthy(vim.bo[head].tabstop ~= 3 and vim.bo[head].textwidth ~= 77, "no modeline applied")
    eq(false, global, "the global 'modeline' left as the user set it")
  end)

  it("a worktree file whose load fails raises, leaving the pane, its record and the buffer list as they were", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    local file = worktree("src/broken.lua")
    local group = vim.api.nvim_create_augroup("file_pane_refuse", { clear = true })
    vim.api.nvim_create_autocmd("BufReadPost", {
      group = group,
      pattern = "*_broken.lua",
      callback = function()
        error("refused to load")
      end,
    })
    local bufs = vim.api.nvim_list_bufs()
    local ok, err = pcall(pane.show_file, pane, page, file, "split")
    vim.api.nvim_del_augroup_by_id(group)
    eq(false, ok)
    truthy(tostring(err):find("refused to load", 1, true), tostring(err))
    eq(bufs, vim.api.nvim_list_bufs(), "neither the file's buffer nor a base buffer left behind")
    local wins = windows(page)
    eq(2, #wins, "no base window left behind")
    eq(shown.head, vim.api.nvim_win_get_buf(wins[2]))
    vim.api.nvim_win_set_cursor(wins[2], { 1, 0 })
    eq(2, pane:jump_hunk(page, 1), "the record still describes the inline file")
  end)

  it("re-showing the file it already shows keeps its unsaved edits", function()
    local page, pane = fresh()
    local file = worktree("src/a.lua")
    local shown = assert(pane:show_file(page, file, "inline"))
    vim.api.nvim_buf_set_lines(shown.head, 0, 0, true, { "-- edited" })
    local again = assert(pane:show_file(page, file, "inline"))
    eq(shown.head, again.head)
    eq("-- edited", vim.api.nvim_buf_get_lines(again.head, 0, 1, true)[1])
  end)
end)

-- ]c / [c -----------------------------------------------------------------------------------------------------

describe("file_pane leaves the user's file as it was", function()
  local LAYOUTS = { "inline", "split" }

  ---What a window has of the options the pane sets, and whether the file is folded in it.
  local function looks(win)
    local o = {}
    for _, name in ipairs({ "foldmethod", "foldenable", "foldlevel", "signcolumn", "scrollbind", "cursorbind", "diff" }) do
      o[name] = vim.wo[win][name]
    end
    return { options = o, folds = fold_states(win, FOLD_PROBE) }
  end

  ---How the user sees `buf` in a window of a new tab.
  local function opened(buf)
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, buf)
    return looks(vim.api.nvim_get_current_win())
  end

  ---How the user sees a file no pane ever showed.
  local function untouched()
    local file = vim.fn.tempname()
    vim.fn.writefile(HEAD, file)
    temp_files[#temp_files + 1] = file
    return opened(vim.fn.bufadd(file))
  end

  local ENDS = {
    ["release, then the tab closed"] = function(page)
      file_pane().release(page)
      tab.close(page)
    end,
    ["the user's :tabclose, then release"] = function(page)
      vim.api.nvim_set_current_tabpage(page)
      vim.cmd("tabclose")
      file_pane().release(page)
    end,
  }

  it("once the review ends: no mark, fold, diff mode or window option of the pane is left, in either layout, however the tab closed", function()
    local want = untouched()
    for _, layout in ipairs(LAYOUTS) do
      for how, finish in pairs(ENDS) do
        local what = layout .. ", " .. how
        local page, pane = fresh()
        local head = assert(pane:show_file(page, worktree("src/a.lua"), layout)).head
        pane:set_signs(page, "src/a.lua", { { line = 3, state = "open" } })
        truthy(#marks(head) > 0, what .. ": drawn while it shows")
        finish(page)
        eq({}, marks(head), what)
        eq(want, opened(head), what)
      end
    end
  end)

  it("once another file takes its place in the pane, while the pane keeps its own look", function()
    local want = untouched()
    for _, layout in ipairs(LAYOUTS) do
      local page, pane = fresh()
      local head = assert(pane:show_file(page, worktree("src/a.lua"), layout)).head
      pane:show_file(page, worktree("src/b.lua"), layout)
      eq({}, marks(head), layout)
      eq("yes", vim.wo[windows(page)[layout == "split" and 3 or 2]].signcolumn, layout .. ": the pane's own")
      eq(want, opened(head), layout)
    end
  end)

  it("once the user closes only the pane's window", function()
    local want = untouched()
    local page, pane = fresh()
    local head = assert(pane:show_file(page, worktree("src/a.lua"), "inline")).head
    vim.api.nvim_win_close(windows(page)[2], false)
    file_pane().release(page)
    eq({}, marks(head))
    eq(want, opened(head))
  end)

  ---Opens another file in the pane's window, as a jump to a definition does.
  local function wander(page, layout)
    local other = vim.fn.tempname()
    vim.fn.writefile({ "elsewhere" }, other)
    temp_files[#temp_files + 1] = other
    vim.api.nvim_win_call(windows(page)[layout == "split" and 3 or 2], function()
      vim.cmd("edit " .. vim.fn.fnameescape(other))
    end)
    return vim.fn.bufnr(other)
  end

  it("once the review ends with another file in the pane's window, 'hidden' set or not; no window, option or loaded buffer is added", function()
    local want = untouched()
    for _, hidden in ipairs({ true, false }) do
      patch.with_patched(patch.field(vim.o, "hidden", hidden), function()
        for _, layout in ipairs(LAYOUTS) do
          for how, finish in pairs(ENDS) do
            local what = ("%s, %s, hidden %s"):format(layout, how, hidden)
            local page, pane = fresh()
            local head = assert(pane:show_file(page, worktree("src/a.lua"), layout)).head
            wander(page, layout)
            eq(hidden, vim.api.nvim_buf_is_loaded(head), what .. ": the file left")
            local ignored, short = vim.o.eventignore, vim.o.shortmess
            finish(page)
            eq({ hidden, ignored, short }, { vim.api.nvim_buf_is_loaded(head), vim.o.eventignore, vim.o.shortmess }, what)
            eq({}, vim.fn.win_findbuf(head), what .. ": no window left on it")
            eq(want, opened(head), what)
            eq({}, marks(head), what)
          end
        end
      end)
    end
  end)

  it("once the pane shows a file again after its window went to another one: the look it gives back is the user's, not its own", function()
    local want = untouched()
    for _, layout in ipairs(LAYOUTS) do
      for _, between in ipairs({ false, true }) do
        local what = layout .. (between and ", another changed file first" or "")
        local page, pane = fresh()
        local file = worktree("src/a.lua")
        local head = assert(pane:show_file(page, file, layout)).head
        local other = wander(page, layout)
        if between then
          pane:show_file(page, worktree("src/b.lua"), layout)
          eq(want, opened(head), what .. ": let go with the pane's next file")
        end
        eq(head, assert(pane:show_file(page, file, layout)).head)
        eq("yes", vim.wo[windows(page)[layout == "split" and 3 or 2]].signcolumn, what .. ": the pane's own look is back")
        eq(true, vim.api.nvim_buf_is_loaded(other), what .. ": the file it went to is only hidden")
        file_pane().release(page)
        tab.close(page)
        eq(want, opened(head), what)
      end
    end
  end)

  it("clear empties the pane, in either layout: the file gets back its marks-free look, its edits stay, and it can be shown again", function()
    for _, layout in ipairs({ "inline", "split" }) do
      local page, pane = fresh()
      local file = worktree("src/clear.lua")
      local head = pane:show_file(page, file, layout).head
      vim.api.nvim_buf_set_lines(head, 0, 1, false, { "edited" })
      local own = vim.wo[tab.pane(page)].signcolumn
      eq("yes", own, "precondition: the pane's look")
      pane:clear(page)
      local wins = windows(page)
      eq(2, #wins, "the panel and the pane: " .. layout)
      eq({ "" }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins[2]), 0, -1, false))
      eq({}, vim.api.nvim_buf_get_extmarks(head, -1, 0, -1, {}))
      eq({ true, "edited" }, { vim.bo[head].modified, vim.api.nvim_buf_get_lines(head, 0, 1, false)[1] })
      eq(nil, pane:line_map(page))
      pane:clear(page)
      eq(head, pane:show_file(page, file, layout).head)
      vim.bo[head].modified = false
    end
  end)

  ---The ways a user opens another window on the pane's file, from the pane; each answers it.
  local OPENS = {
    [":split"] = "split",
    [":vsplit, to the right"] = "rightbelow vsplit",
    [":split, below"] = "rightbelow split",
    [":tab split"] = "tab split",
    [":tabedit"] = "tabedit %",
    [":tabnew, then the buffer"] = "let g:lookout_buf = bufnr() | tabnew | execute 'buffer' g:lookout_buf",
  }

  ---@param page integer
  ---@param how string   an OPENS command
  ---@return integer win
  local function user_window(page, how)
    vim.api.nvim_set_current_tabpage(page)
    vim.api.nvim_set_current_win(assert(tab.pane(page)))
    vim.cmd(how)
    return vim.api.nvim_get_current_win()
  end

  it("a window the user opens on the pane's file has the user's look from the start, and the pane keeps its own; both leave the file as it was", function()
    local want = untouched()
    for _, layout in ipairs(LAYOUTS) do
      for how, command in pairs(OPENS) do
        for ended, finish in pairs(ENDS) do
          local what = ("%s, %s, %s"):format(layout, how, ended)
          local page, pane = fresh()
          local head = assert(pane:show_file(page, worktree("src/a.lua"), layout)).head
          local the_pane = assert(tab.pane(page))
          local pane_look = looks(the_pane)
          local win = user_window(page, command)
          truthy(win ~= the_pane, what)
          eq({ head, want }, { vim.api.nvim_win_get_buf(win), looks(win) }, what)
          eq(pane_look, looks(the_pane), what .. ": the pane")
          finish(page)
          if vim.api.nvim_win_is_valid(win) then
            eq(want, looks(win), what .. ": after the review")
            vim.api.nvim_win_close(win, true)
          end
          eq(want, opened(head), what)
        end
      end
    end
  end)

  it("what the user sets in a window of theirs on the pane's file stays, whatever the pane shows next", function()
    local page, pane = fresh()
    local file = worktree("src/a.lua")
    pane:show_file(page, file, "inline")
    local win = user_window(page, "rightbelow split")
    vim.wo[win].signcolumn = "no"
    vim.api.nvim_win_call(win, function()
      vim.cmd("2,4fold")
    end)
    pane:show_file(page, file, "split")
    pane:show_file(page, worktree("src/b.lua"), "inline")
    eq({ "no", true }, { vim.wo[win].signcolumn, folded(win, 3) })
  end)

  it("the next file goes where the last one was, not in the user's window beside it; that one takes over once the pane is closed", function()
    for _, layout in ipairs(LAYOUTS) do
      for _, command in ipairs({ "rightbelow vsplit", "rightbelow split", "split" }) do
        local what = layout .. ", " .. command
        local page, pane = fresh()
        local file = worktree("src/a.lua")
        local head = assert(pane:show_file(page, file, layout)).head
        local the_pane = assert(tab.pane(page))
        local win = user_window(page, command)
        local next_head = assert(pane:show_file(page, worktree("src/b.lua"), layout)).head
        eq({ next_head, head }, { vim.api.nvim_win_get_buf(the_pane), vim.api.nvim_win_get_buf(win) }, what)

        pane:show_file(page, file, layout)
        vim.api.nvim_win_close(the_pane, true)
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        eq(2, pane:jump_hunk(page, 1), what .. ": ]c moves in the window left")
        eq(2, vim.api.nvim_win_get_cursor(win)[1])
        local last = assert(pane:show_file(page, worktree("src/c.lua"), layout)).head
        eq(last, vim.api.nvim_win_get_buf(win), what .. ": the next file goes there")
      end
    end
  end)

  it("two review tabs on one file: each gives back the user's look, not the other's", function()
    local want = untouched()
    for _, layout in ipairs(LAYOUTS) do
      local file = worktree("src/a.lua")
      local first, a = fresh()
      local head = assert(a:show_file(first, file, layout)).head
      local second, b = fresh()
      b:show_file(second, file, layout)
      for _, page in ipairs({ first, second }) do
        file_pane().release(page)
        tab.close(page)
      end
      eq(want, opened(head), layout)
    end
  end)

  it("release of a tab that shows nothing, or again, does nothing", function()
    local page, pane = fresh()
    file_pane().release(page)
    pane:show_file(page, worktree("src/a.lua"), "inline")
    file_pane().release(page)
    file_pane().release(page)
  end)

  it("a buffer another review tab's pane, of another Session too, still shows keeps that tab's marks, not the leaving one's", function()
    local file = worktree("src/a.lua")
    local first, a = fresh()
    local head = assert(a:show_file(first, file, "inline")).head
    a:set_signs(first, "src/a.lua", { { line = 3, state = "open" } })
    local alone = marks(head)
    local leaves = {
      release = function(page)
        file_pane().release(page)
        tab.close(page)
      end,
      ["another file"] = function(page, pane)
        pane:show_file(page, object("src/b.lua"), "inline")
      end,
    }
    for how, leave in pairs(leaves) do
      local second, b = fresh()
      eq(head, assert(b:show_file(second, file, "inline")).head, "one buffer for both")
      b:set_signs(second, "src/a.lua", { { line = 9, state = "open" } })
      leave(second, b)
      eq(alone, marks(head), how)
    end
  end)
end)

describe("file_pane: one buffer in two review tabs", function()
  local function sign(line)
    return { { line = line, state = "open" } }
  end

  ---Two review tabs on one file, the second current: the first inline over BASE, the second over a base of its own.
  local function both()
    local file = worktree("src/a.lua")
    local other = vim.tbl_extend("force", file, { base_lines = HEAD, render = inline.render({ unpack(HEAD, 2) }, HEAD) })
    local first, a = fresh()
    local head = assert(a:show_file(first, file, "inline")).head
    a:set_signs(first, "src/a.lua", sign(3))
    local second, b = fresh()
    eq(head, assert(b:show_file(second, other, "inline")).head, "one buffer for both")
    b:set_signs(second, "src/a.lua", sign(9))
    return { head = head, first = first, a = a, second = second, b = b, file = file, other = other }
  end

  local FIRST = { { 2, 24, 25 }, { "3:●:LookoutThreadOpen" } }
  local SECOND = { { 1 }, { "9:●:LookoutThreadOpen" } }

  local function drawn(head)
    return { line_hl(head, "DiffAdd"), signs(head) }
  end

  it("has the marks of the tab on screen, whichever drew last", function()
    local w = both()
    eq(SECOND, drawn(w.head))
    vim.api.nvim_set_current_tabpage(w.first)
    eq(FIRST, drawn(w.head))
    local win = windows(w.first)[2]
    vim.api.nvim_win_set_cursor(win, { 3, 0 })
    eq(14, w.a:jump_hunk(w.first, 1), "]c goes to its own hunks")
    vim.api.nvim_set_current_tabpage(w.second)
    eq(SECOND, drawn(w.head))
  end)

  it("a tab behind the one on screen draws nothing over it, and shows what it drew once it is entered", function()
    local w = both()
    w.a:set_signs(w.first, "src/a.lua", sign(5))
    local shown = assert(w.a:show_file(w.first, w.file, "inline", 24))
    eq({ 24, { 2, 14, 24, 29 } }, {
      shown.line,
      vim.tbl_map(function(s)
        return s.line
      end, shown.stops),
    }, "it answers its own places all the same")
    eq(SECOND, drawn(w.head))
    vim.api.nvim_set_current_tabpage(w.first)
    eq({ FIRST[1], { "5:●:LookoutThreadOpen" } }, drawn(w.head))
  end)

  it("follows the edits made in the other tab when it is entered", function()
    local w = both()
    vim.api.nvim_buf_set_lines(w.head, 0, 0, false, { "-- typed", "-- above" })
    vim.api.nvim_set_current_tabpage(w.first)
    eq({ { 4, 26, 27 }, { "5:●:LookoutThreadOpen" } }, drawn(w.head))
    vim.bo[w.head].modified = false
  end)

  it("a tab that is not entered through a window of the user's leaves the marks as they are", function()
    local w = both()
    vim.cmd("tabnew")
    eq(SECOND, drawn(w.head))
    w.a:show_file(w.first, w.file, "inline")
    eq(FIRST, drawn(w.head), "with neither on screen the last to draw has them")
    vim.api.nvim_set_current_tabpage(w.second)
    eq(SECOND, drawn(w.head))
  end)

  it("with one of the two gone the other's stay", function()
    local w = both()
    file_pane().release(w.second)
    tab.close(w.second)
    eq(FIRST, drawn(w.head))
  end)
end)

describe("file_pane after the user closed the split's head window", function()
  it("shows the next file, or the same one again, in either layout: no error, no window left over, the cursor back in the pane", function()
    for _, kind in ipairs({ object, worktree }) do
      for _, path in ipairs({ "src/a.lua", "src/b.lua" }) do
        for _, layout in ipairs({ "split", "inline" }) do
          local what = ("%s, %s"):format(path, layout)
          local page, pane = fresh()
          local first = kind("src/a.lua")
          local old = assert(pane:show_file(page, first, "split"))
          local wins = windows(page)
          vim.api.nvim_set_current_win(wins[2])
          vim.api.nvim_win_close(wins[3], false)
          local shown = assert(pane:show_file(page, path == "src/a.lua" and first or kind(path), layout), what)
          local now = windows(page)
          eq(layout == "split" and 3 or 2, #now, what .. ": windows")
          eq(shown.head, vim.api.nvim_win_get_buf(now[#now]), what .. ": the head on the right")
          eq(layout == "split" and shown.base or nil, layout == "split" and vim.api.nvim_win_get_buf(now[2]) or nil, what)
          eq(false, vim.api.nvim_buf_is_valid(old.base), what .. ": the old base is wiped")
          eq(now[#now], vim.api.nvim_get_current_win(), what .. ": the cursor was in the pane")
          eq(2, pane:jump_hunk(page, 1), what .. ": the record is the new file's")
        end
      end
    end
  end)
end)

describe("file_pane hunk jumps", function()
  it("]c and [c move the pane's cursor among the render's hunks, with a count", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "inline")
    local win = windows(page)[2]
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    eq(2, pane:jump_hunk(page, 1))
    eq(14, pane:jump_hunk(page, 1))
    eq(29, pane:jump_hunk(page, 1, 2))
    eq(29, cursor(win))
    eq(nil, pane:jump_hunk(page, 1), "no hunk after the last")
    eq(29, cursor(win), "the cursor stays")
    eq(24, pane:jump_hunk(page, -1))
    eq(2, pane:jump_hunk(page, -1, 5), "a count past the first lands on the first")
    eq(nil, pane:jump_hunk(page, -1))
  end)

  it("moves the pane's cursor even when the panel has the cursor", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "inline")
    local panel = assert(tab.panel(page))
    vim.api.nvim_set_current_win(panel)
    eq(2, pane:jump_hunk(page, 1))
    eq(2, cursor(windows(page)[2]))
    eq(panel, vim.api.nvim_get_current_win(), "the focus stays")
  end)

  it("follows edits in a worktree buffer: hunks move with the lines above them", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, worktree("src/a.lua"), "inline"))
    vim.api.nvim_buf_set_lines(shown.head, 0, 0, true, { "-- one", "-- two" })
    vim.api.nvim_win_set_cursor(windows(page)[2], { 1, 0 })
    eq(4, pane:jump_hunk(page, 1))
    eq(16, pane:jump_hunk(page, 1))
  end)

  it("answers nil when no file is shown", function()
    local page, pane = fresh()
    eq(nil, pane:jump_hunk(page, 1))
  end)
end)

-- Split -------------------------------------------------------------------------------------------------------

describe("file_pane split", function()
  it("shows base left and head right, both in diff mode, the base a read-only lookout buffer", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "split"))
    local wins = windows(page)
    eq(3, #wins, "panel, base, head")
    eq(shown.base, vim.api.nvim_win_get_buf(wins[2]))
    eq(shown.head, vim.api.nvim_win_get_buf(wins[3]))
    eq(BASE, vim.api.nvim_buf_get_lines(assert(shown.base), 0, -1, true))
    eq(HEAD, vim.api.nvim_buf_get_lines(shown.head, 0, -1, true))
    eq(true, vim.wo[wins[2]].diff)
    eq(true, vim.wo[wins[3]].diff)
    eq(true, vim.b[shown.base].lookout_safe)
    eq(false, vim.bo[shown.base].modeline)
    eq(false, vim.bo[shown.base].modifiable)
    eq("lua", vim.bo[shown.base].filetype, "the base highlights like the head")
  end)

  it("draws no inline marks in split mode: the diff windows show the change", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "split"))
    eq({}, virt_lines(shown.head))
    eq({}, line_hl(shown.head, "DiffAdd"))
    eq({}, spans(shown.head, "DiffText"))
  end)

  it("carries the cursor line and the folds into split and back, opened folds staying open", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "inline")
    local pane_win = windows(page)[2]
    open_fold(pane_win, 6)
    vim.api.nvim_win_set_cursor(pane_win, { 24, 0 })
    vim.api.nvim_set_current_win(pane_win)

    pane:show_file(page, object("src/a.lua"), "split")
    local wins = windows(page)
    local head = wins[3]
    eq(24, cursor(head), "the cursor line carried into split")
    eq({ "5:open", "6:open", "10:open", "11:open", "16:open", "17:folded", "20:folded", "21:open" }, fold_states(head, FOLD_PROBE))
    eq(head, vim.api.nvim_get_current_win(), "the cursor stays in the pane")
    eq({ "6:open", "10:open", "19:folded", "22:folded" }, fold_states(wins[2], { 6, 10, 19, 22 }), "open and closed in the base alike")

    vim.api.nvim_win_set_cursor(head, { 3, 0 })
    vim.api.nvim_set_current_win(wins[2])
    pane:show_file(page, object("src/a.lua"), "inline")
    wins = windows(page)
    eq(2, #wins, "the base window closed")
    eq(false, vim.wo[wins[2]].diff, "diff mode off")
    eq(3, cursor(wins[2]), "the cursor line carried back")
    eq({ "5:open", "6:open", "10:open", "11:open", "16:open", "17:folded", "20:folded", "21:open" }, fold_states(wins[2], FOLD_PROBE))
    eq(wins[2], vim.api.nvim_get_current_win(), "from the base window the cursor lands in the pane")
    eq({ 2, 24, 25 }, line_hl(vim.api.nvim_win_get_buf(wins[2]), "DiffAdd"), "the inline marks back")
  end)

  it("folds a new file's unchanged runs in split mode too, in both windows alike", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "split")
    eq(INLINE_FOLDS, fold_states(windows(page)[3], FOLD_PROBE))
    -- head line 17 is base line 19: two lines were deleted above it
    eq(
      { "5:open", "6:folded", "10:folded", "11:open", "18:open", "19:folded", "22:folded", "23:open" },
      fold_states(windows(page)[2], { 5, 6, 10, 11, 18, 19, 22, 23 })
    )
  end)

  it("]c and [c move the head window's cursor among the render's hunks", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "split", 1)
    local head = windows(page)[3]
    eq(2, pane:jump_hunk(page, 1))
    eq(2, cursor(head))
    vim.api.nvim_win_set_cursor(head, { 20, 0 })
    eq(24, pane:jump_hunk(page, 1))
    vim.api.nvim_win_set_cursor(head, { 3, 0 })
    eq(2, pane:jump_hunk(page, -1))
  end)

  it("FR-037: ]c and [c land on the next and previous hunk, never on another changed line of the same hunk", function()
    with_linematch(function()
      local page, pane = fresh()
      pane:show_file(page, object("src/auth.lua", AUTH_BASE, AUTH_HEAD), "split", 1)
      local wins = windows(page)
      local base, head = wins[2], wins[3]
      eq(5, pane:jump_hunk(page, 1), "head: the changed line, its deleted neighbour shown beside it")
      eq(15, pane:jump_hunk(page, 1), "head: the next hunk, not the deleted line's filler below line 5")
      eq(5, pane:jump_hunk(page, -1))
      eq(nil, pane:jump_hunk(page, -1), "no hunk before the first")
      eq(15, pane:jump_hunk(page, 1, 3), "a count past the last lands on the last")
      eq(15, cursor(head))

      vim.api.nvim_set_current_win(base)
      vim.api.nvim_win_set_cursor(base, { 1, 0 })
      eq(5, pane:jump_hunk(page, 1), "base: the hunk's first deleted line")
      eq(16, pane:jump_hunk(page, 1), "base: the line after the next hunk's insertion, not deleted line 6")
      eq(5, pane:jump_hunk(page, -1))
      eq(base, vim.api.nvim_get_current_win(), "the focus stays in the base window")
    end)
  end)

  it("a jump in one side-by-side window keeps the other beside it, as Vim's diff motions do", function()
    local base, head = {}, {}
    for i = 1, 300 do
      base[i] = "line " .. i
    end
    for i, line in ipairs(base) do
      head[#head + 1] = i == 250 and "line 250 changed" or line
    end
    local page, pane = fresh()
    pane:show_file(page, object("src/long.lua", base, head), "split", 1)
    local wins = windows(page)
    local base_win, head_win = wins[2], wins[3]
    for _, w in ipairs({ base_win, head_win }) do
      vim.wo[w].foldenable = false -- every line on screen, so only scrolling can bring 250 into view
    end
    eq(250, pane:jump_hunk(page, 1))
    eq(250, cursor(base_win), "the base's cursor on the same line")
    local function topline(w)
      return vim.fn.getwininfo(w)[1].topline
    end
    eq(topline(head_win), topline(base_win), "the base scrolled with the head")
  end)

  it("]c and [c run in the base window when the cursor is there, leaving the head and the focus", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "split", 1)
    local wins = windows(page)
    local base, head = wins[2], wins[3]
    vim.api.nvim_set_current_win(base)
    vim.api.nvim_win_set_cursor(base, { 27, 0 })
    vim.api.nvim_win_set_cursor(head, { 1, 0 })
    eq(30, pane:jump_hunk(page, 1), "the base's own last change: its deleted line 30")
    eq(30, cursor(base))
    eq(base, vim.api.nvim_get_current_win(), "the focus stays in the base window")
    eq(14, pane:jump_hunk(page, -1, 2))
    eq(14, cursor(base))
  end)

  it("a split shown again for another file replaces the base, keeping one base window", function()
    local page, pane = fresh()
    local first = assert(pane:show_file(page, object("src/a.lua"), "split"))
    local second = assert(pane:show_file(page, object("src/b.lua", { "x" }, { "y" }), "split"))
    eq(3, #windows(page))
    eq(false, vim.api.nvim_buf_is_valid(assert(first.base)), "the old base wiped")
    eq({ "x" }, vim.api.nvim_buf_get_lines(assert(second.base), 0, -1, true))
  end)
end)

-- The base's hunk stops ---------------------------------------------------------------------------------------

---Lines over a small alphabet, so duplicates are common and the diff has real choices to make.
local function random_lines(rand, max_len)
  local lines = {}
  for i = 1, rand(0, max_len) do
    lines[i] = ({ "a", "b", "local x = 1", "local x = 2", "end", "" })[rand(1, 6)]
  end
  return lines
end

---`old` randomly edited: lines kept, changed, deleted, inserted above, and appended at the end.
local function edited(rand, old)
  local new = {}
  for _, line in ipairs(old) do
    local roll = rand(1, 10)
    if roll <= 6 then
      new[#new + 1] = line
    elseif roll == 7 then
      new[#new + 1] = line .. " -- edited"
    elseif roll == 8 then
      new[#new + 1] = "fresh " .. rand(1, 1000)
      new[#new + 1] = line
    end -- 9, 10: deleted
  end
  for _ = 1, rand(0, 2) do
    new[#new + 1] = "tail " .. rand(1, 1000)
  end
  return new
end

local function random_case(rand)
  if rand(1, 3) == 1 then
    return { base = random_lines(rand, 20), head = random_lines(rand, 20) }
  end
  local base = random_lines(rand, 30)
  return { base = base, head = edited(rand, base) }
end

---Each change's base side, found by walking head and base together through the render: a deletion's
---first deleted base line, an insertion's following base line (#base + 1 past the end).
---@param head string[]
---@param r lookout.InlineRender
---@return integer[] sides
---@return integer walked   the base lines the walk passed, #base when the render is whole
local function base_sides(head, r)
  local virt_above, added = {}, {}
  for _, v in ipairs(r.virt_lines) do
    virt_above[v.above] = v.lines
  end
  for _, n in ipairs(r.added) do
    added[n] = true
  end
  local sides, walked = {}, 0
  for i = 1, #head + 1 do
    local deleted = virt_above[i]
    if deleted then
      sides[#sides + 1] = walked + 1
      walked = walked + #deleted
    end
    if added[i] and not deleted and not added[i - 1] then
      sides[#sides + 1] = walked + 1
    elseif i <= #head and not added[i] then
      walked = walked + 1
    end
  end
  return sides, walked
end

describe("file_pane.base_hunks", function()
  it("clamps an insertion ending the file to the base's last line", function()
    local base, head = { "a", "b", "c" }, { "a", "b", "c", "d" }
    eq({ 3 }, file_pane().base_hunks(inline.render(base, head), #base))
  end)

  it("gives two hunks with one base side a single stop", function()
    -- X goes in above c (base side: c, line 3); Y ends the file (base side past the end, clamped to 3)
    local base, head = { "a", "b", "c" }, { "a", "b", "X", "c", "Y" }
    local r = inline.render(base, head)
    eq({ 3, 5 }, r.hunks, "two hunks in the head")
    eq({ 3 }, file_pane().base_hunks(r, #base))
  end)

  it("stops on line 1 of an empty base", function()
    eq({ 1 }, file_pane().base_hunks(inline.render({}, { "x", "y" }), 0))
  end)

  it("answers no stop for an unchanged file", function()
    eq({}, file_pane().base_hunks(inline.render(BASE, BASE), #BASE))
  end)

  it("stops once on each change's base side, strictly ascending, never past the base", function()
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      local sides, walked = base_sides(case.head, r)
      eq(#case.base, walked, "the walk passed every base line")
      local last = math.max(1, #case.base)
      local stops = file_pane().base_hunks(r, #case.base)
      local want = {}
      for _, side in ipairs(sides) do
        want[math.min(side, last)] = true
      end
      local got = {}
      for i, line in ipairs(stops) do
        truthy(1 <= line and line <= last, ("stop %d outside the base's 1..%d"):format(line, last))
        truthy(i == 1 or stops[i - 1] < line, "stops not strictly ascending: " .. vim.inspect(stops))
        got[line] = true
      end
      eq(want, got, "one stop per base side")
    end)
  end)
end)

describe("file_pane.base_folds", function()
  it("property: each fold holds the same code in the base as in the head, in order", function()
    property(random_case, function(case)
      local r = inline.render(case.base, case.head)
      local folds = file_pane().base_folds(r)
      eq(#r.folds, #folds)
      for i, f in ipairs(r.folds) do
        eq(vim.list_slice(case.head, f.first, f.last), vim.list_slice(case.base, folds[i].first, folds[i].last), "fold " .. i)
      end
    end)
  end)
end)

-- Refusals -----------------------------------------------------------------------------------------------------

describe("file_pane refusals", function()
  ---Runs `fn` with nvim_open_win refusing every window, as Neovim does when there is no room.
  ---@param fn fun()
  local function without_room(fn)
    patch.with_patched(
      patch.field(vim.api, "nvim_open_win", function()
        error("E36: Not enough room", 0)
      end),
      fn
    )
  end

  ---The pane shows `src/a.lua` inline exactly as before: its buffer, its marks, ]c on its hunks.
  ---@param page integer
  ---@param pane table
  ---@param head integer
  local function still_inline(page, pane, head)
    local wins = windows(page)
    eq(2, #wins, "no base window left behind")
    eq(head, vim.api.nvim_win_get_buf(wins[2]))
    eq(false, vim.wo[wins[2]].diff)
    eq({ "1:above:line 2", "13:above:line 14|line 15", "28:below:line 30" }, virt_lines(head))
    eq({ 2, 24, 25 }, line_hl(head, "DiffAdd"))
    vim.api.nvim_win_set_cursor(wins[2], { 1, 0 })
    eq(2, pane:jump_hunk(page, 1), "the record still describes the inline file")
  end

  it("a split Neovim refuses raises, leaks no buffer and leaves the same file inline as it was", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    local bufs = vim.api.nvim_list_bufs()
    without_room(function()
      local ok, err = pcall(pane.show_file, pane, page, object("src/a.lua"), "split")
      eq(false, ok)
      truthy(tostring(err):find("E36", 1, true), tostring(err))
    end)
    eq(bufs, vim.api.nvim_list_bufs(), "no base buffer left behind")
    still_inline(page, pane, shown.head)
  end)

  it("a split of another file Neovim refuses leaks no buffer, and a later show_file works", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    pane:set_signs(page, "src/a.lua", { { line = 3, state = "open" } })
    local bufs = vim.api.nvim_list_bufs()
    without_room(function()
      eq(false, (pcall(pane.show_file, pane, page, object("src/b.lua"), "split")))
    end)
    eq(bufs, vim.api.nvim_list_bufs(), "neither b's base nor its head left behind")
    still_inline(page, pane, shown.head)
    eq({ "3:●:LookoutThreadOpen" }, signs(shown.head), "a's signs stay drawn")

    local second = assert(pane:show_file(page, object("src/b.lua"), "split"))
    local wins = windows(page)
    eq(3, #wins)
    eq(second.base, vim.api.nvim_win_get_buf(wins[2]))
    eq(second.head, vim.api.nvim_win_get_buf(wins[3]))
    eq(false, vim.api.nvim_buf_is_valid(shown.head), "a's buffer, no longer shown, is gone")
  end)

  it("a head object_buf refuses raises and leaves the split shown as it was", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "split"))
    local squatter = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(squatter, ("lookout://%s/%s/src/b.lua"):format(OBJECTS.repo_key, SHA))
    local bufs = vim.api.nvim_list_bufs()
    local ok, err = pcall(pane.show_file, pane, page, object("src/b.lua"), "split")
    eq(false, ok)
    truthy(tostring(err):find("is not lookout's", 1, true), tostring(err))
    eq(bufs, vim.api.nvim_list_bufs(), "no base buffer left behind")
    local wins = windows(page)
    eq(3, #wins, "panel, the old base, the old head")
    eq(shown.base, vim.api.nvim_win_get_buf(wins[2]))
    eq(shown.head, vim.api.nvim_win_get_buf(wins[3]))
    eq(true, vim.wo[wins[2]].diff and vim.wo[wins[3]].diff)
    vim.api.nvim_win_set_cursor(wins[3], { 1, 0 })
    eq(2, pane:jump_hunk(page, 1), "the record still describes the split")

    vim.api.nvim_buf_delete(squatter, { force = true })
    local second = assert(pane:show_file(page, object("src/b.lua"), "split"))
    eq(3, #windows(page))
    eq(false, vim.api.nvim_buf_is_valid(assert(shown.base)), "the old base wiped once replaced")
    eq(second.head, vim.api.nvim_win_get_buf(windows(page)[3]))
  end)
end)

-- Signs and ]t / [t -------------------------------------------------------------------------------------------

describe("file_pane and what may go wrong as a file is swapped in", function()
  ---What the pane shows: its windows, their buffers' roles, diff mode, marks and look.
  local function pane_state(page, shown)
    local wins = windows(page)
    local win = wins[#wins]
    return {
      windows = #wins,
      head = vim.api.nvim_win_get_buf(win) == shown.head,
      base = shown.base and vim.api.nvim_win_get_buf(wins[2]) == shown.base,
      base_folds = shown.base and fold_states(wins[2], FOLD_PROBE),
      diff = vim.tbl_map(function(w)
        return vim.wo[w].diff
      end, wins),
      virt_lines = virt_lines(shown.head),
      added = line_hl(shown.head, "DiffAdd"),
      signs = signs(shown.head),
      folds = fold_states(win, FOLD_PROBE),
      signcolumn = vim.wo[win].signcolumn,
      cursor = cursor(win),
    }
  end

  local LAYOUTS = { "inline", "split" }
  local EVENTS = { "BufLeave", "BufWinLeave", "BufHidden", "BufEnter", "BufWinEnter", "WinNew", "WinClosed", "WinEnter", "BufWipeout", "OptionSet" }

  ---A pane showing src/a.lua, the cursor in it, and src/b.lua, with a sign, to be shown next.
  local function about_to_swap(from)
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, worktree("src/a.lua"), from))
    vim.api.nvim_set_current_win(assert(tab.pane(page)))
    pane:set_signs(page, "src/b.lua", { { line = 3, state = "open" } })
    return { page = page, pane = pane, shown = shown, win = vim.api.nvim_get_current_win(), file = worktree("src/b.lua") }
  end

  ---Shows `w`'s next file with an autocommand on `event`, if any, that raises.
  ---@return boolean ok
  ---@return lookout.PaneShown|string shown   or what show_file raised
  ---@return string[] surfaced
  local function swap(w, to, event)
    local surfaced, ok, shown = {}, nil, nil
    local id = event and vim.api.nvim_create_autocmd(event, {
      callback = function()
        error("the user's " .. event)
      end,
    })
    patch.with_patched(patch.field(require("lookout.async"), "surface", function(msg)
      surfaced[#surfaced + 1] = msg
    end), function()
      ok, shown = pcall(w.pane.show_file, w.pane, w.page, w.file, to)
    end)
    if id then
      vim.api.nvim_del_autocmd(id)
    end
    eq(w.win, vim.api.nvim_get_current_win(), "the cursor stays in the pane")
    return ok, shown, surfaced
  end

  it("an autocommand of the user's that raises changes nothing of what is shown; its error surfaces", function()
    for _, from in ipairs(LAYOUTS) do
      for _, to in ipairs(LAYOUTS) do
        local calm = about_to_swap(from)
        local want = pane_state(calm.page, select(2, swap(calm, to)))
        for _, event in ipairs(EVENTS) do
          local what = ("%s to %s, %s"):format(from, to, event)
          local w = about_to_swap(from)
          vim.fn.bufload(vim.fn.bufadd(w.file.abs))
          local ok, shown, surfaced = swap(w, to, event)
          truthy(ok, what .. ": " .. tostring(shown))
          eq(want, pane_state(w.page, shown), what)
          eq(2, w.pane:jump_hunk(w.page, 1), what .. ": the record is the new file's")
          for _, msg in ipairs(surfaced) do
            truthy(msg:find("the user's " .. event, 1, true), what .. ": " .. msg)
          end
          if vim.startswith(event, "Buf") and event ~= "BufWipeout" then
            truthy(#surfaced > 0, what .. ": precondition: it ran, and its error surfaced")
          end
        end
      end
    end
  end)

  it("one that raises while the file is read refuses it: the pane stays as it was, with no window or buffer more, and shows it once asked again", function()
    for _, from in ipairs(LAYOUTS) do
      for _, to in ipairs(LAYOUTS) do
        for _, event in ipairs({ "BufReadPre", "BufReadPost", "BufEnter" }) do
          local what = ("%s to %s, %s"):format(from, to, event)
          local w = about_to_swap(from)
          local before, bufs = pane_state(w.page, w.shown), vim.api.nvim_list_bufs()
          local ok, err = swap(w, to, event)
          eq(false, ok, what)
          truthy(tostring(err):find("the user's " .. event, 1, true), what .. ": " .. tostring(err))
          eq(before, pane_state(w.page, w.shown), what)
          eq(bufs, vim.api.nvim_list_bufs(), what)
          local again, shown = swap(w, to)
          eq({ true, true }, { again, again and pane_state(w.page, shown).head }, what)
        end
      end
    end
  end)

  it("a window Neovim keeps on its buffer raises and leaves the pane as it was, with no window or buffer more; let go, it shows the next file", function()
    for _, kind in ipairs({ object, worktree }) do
      for _, from in ipairs(LAYOUTS) do
        for _, to in ipairs(LAYOUTS) do
          local what = from .. " to " .. to
          local page, pane = fresh()
          pane:set_signs(page, "src/a.lua", { { line = 3, state = "open" } })
          local shown = assert(pane:show_file(page, kind("src/a.lua"), from))
          local win = assert(tab.pane(page))
          open_fold(win, 17)
          vim.api.nvim_win_set_cursor(win, { 18, 0 })
          vim.wo[win].winfixbuf = true
          local before, bufs = pane_state(page, shown), vim.api.nvim_list_bufs()
          local ok, err = pcall(pane.show_file, pane, page, kind("src/b.lua"), to)
          eq(false, ok, what)
          truthy(tostring(err):find("E1513", 1, true), tostring(err))
          eq(before, pane_state(page, shown), what)
          eq(bufs, vim.api.nvim_list_bufs(), what)
          vim.wo[win].winfixbuf = false
          local after = assert(pane:show_file(page, kind("src/b.lua"), to))
          eq({ to == "split" and 3 or 2, true }, { #windows(page), pane_state(page, after).head }, what)
        end
      end
    end
  end)
end)

describe("file_pane signs", function()
  local SIGNS = {
    { line = 3, state = "open" },
    { line = 5, state = "resolved" },
    { line = 7, state = "pending" },
  }

  it("draws one sign per thread and draft, telling the three states apart by text and group", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    pane:set_signs(page, "src/a.lua", SIGNS)
    local drawn = signs(shown.head)
    eq(3, #drawn)
    local texts, groups = {}, {}
    for i, s in ipairs(drawn) do
      local line, text, group = s:match("^(%d+):(.-):(.+)$")
      eq(SIGNS[i].line, tonumber(line))
      truthy(text ~= "", "a sign text")
      texts[text], groups[group] = true, true
    end
    eq(3, vim.tbl_count(texts), "three distinct sign texts")
    eq({ LookoutThreadOpen = true, LookoutThreadPending = true, LookoutThreadResolved = true }, groups)
  end)

  it("keeps the signs of a path and draws them whenever the path is shown again", function()
    local page, pane = fresh()
    pane:set_signs(page, "src/a.lua", SIGNS)
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    eq(3, #signs(shown.head), "set before the file was shown")
    local other = assert(pane:show_file(page, object("src/b.lua"), "inline"))
    eq({}, signs(other.head), "another path's signs stay off")
    shown = assert(pane:show_file(page, object("src/a.lua"), "split"))
    eq(3, #signs(shown.head), "shown again, in split mode")
  end)

  it("a new set replaces the path's signs", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline"))
    pane:set_signs(page, "src/a.lua", SIGNS)
    pane:set_signs(page, "src/a.lua", { { line = 9, state = "open" } })
    eq({ "9:●:LookoutThreadOpen" }, signs(shown.head))
    pane:set_signs(page, "src/a.lua", {})
    eq({}, signs(shown.head))
  end)

  it("a sign past the file's end is drawn on its last line, where ]t reaches it", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, object("src/a.lua"), "inline", 1))
    pane:set_signs(page, "src/a.lua", { { line = 9, state = "open" }, { line = 400, state = "pending" } })
    eq({ "9:●:LookoutThreadOpen", "29:✎:LookoutThreadPending" }, signs(shown.head))
    eq(9, pane:jump_sign(page, 1))
    eq(29, pane:jump_sign(page, 1))
  end)

  it("a worktree file edited shorter than its threads' lines keeps every sign, on its last line", function()
    local page, pane = fresh()
    local file = worktree("src/a.lua")
    vim.fn.writefile({ "line 1", "line TWO", "line 3" }, file.abs)
    local shown = assert(pane:show_file(page, file, "inline", 1))
    pane:set_signs(page, "src/a.lua", { { line = 25, state = "open" }, { line = 28, state = "resolved" } })
    local drawn = signs(shown.head)
    table.sort(drawn)
    eq({ "3:●:LookoutThreadOpen", "3:✓:LookoutThreadResolved" }, drawn)
    eq(3, pane:jump_sign(page, 1))
  end)

  it("keeps each tab's signs apart", function()
    local pane = file_pane().new(OBJECTS)
    local one, two = tab.open(), tab.open()
    pane:set_signs(one, "src/a.lua", SIGNS)
    local shown = assert(pane:show_file(two, worktree("src/a.lua"), "inline"))
    eq({}, signs(shown.head), "tab two has no signs for src/a.lua")
  end)

  it("]t and [t move to the next and previous signed line, with a count", function()
    local page, pane = fresh()
    pane:show_file(page, object("src/a.lua"), "inline", 1)
    pane:set_signs(page, "src/a.lua", SIGNS)
    local win = windows(page)[2]
    eq(3, pane:jump_sign(page, 1))
    eq(5, pane:jump_sign(page, 1))
    eq(7, pane:jump_sign(page, 1))
    eq(nil, pane:jump_sign(page, 1), "none past the last")
    eq(7, cursor(win))
    eq(3, pane:jump_sign(page, -1, 2))
    eq(nil, pane:jump_sign(page, -1))
  end)

  it("]t follows edits in a worktree buffer", function()
    local page, pane = fresh()
    local shown = assert(pane:show_file(page, worktree("src/a.lua"), "inline", 1))
    pane:set_signs(page, "src/a.lua", SIGNS)
    vim.api.nvim_buf_set_lines(shown.head, 0, 0, true, { "-- one", "-- two" })
    vim.api.nvim_win_set_cursor(windows(page)[2], { 1, 0 })
    eq(5, pane:jump_sign(page, 1))
  end)
end)

describe("file_pane.define_highlights", function()
  it("defines the three sign groups pairwise distinct, keeping a group the user defined", function()
    for _, g in ipairs({ "LookoutThreadOpen", "LookoutThreadResolved", "LookoutThreadPending" }) do
      vim.api.nvim_set_hl(0, g, {})
    end
    file_pane().define_highlights()
    local defs = {}
    for _, g in ipairs({ "LookoutThreadOpen", "LookoutThreadResolved", "LookoutThreadPending" }) do
      defs[#defs + 1] = vim.api.nvim_get_hl(0, { name = g, link = false })
      truthy(next(defs[#defs]) ~= nil, g .. " defined")
    end
    truthy(not vim.deep_equal(defs[1], defs[2]) and not vim.deep_equal(defs[1], defs[3]) and not vim.deep_equal(defs[2], defs[3]))

    vim.api.nvim_set_hl(0, "LookoutThreadOpen", { fg = 0x123456 })
    file_pane().define_highlights()
    eq(0x123456, vim.api.nvim_get_hl(0, { name = "LookoutThreadOpen" }).fg, "the user's definition kept")
  end)
end)
