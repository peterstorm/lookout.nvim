-- shell/tab: the review tab's frame on real tabs, windows and buffers. A new last tab with the panel on
-- the left and the pane on the right, the user's tabs, windows and buffers untouched; the panel drawn
-- through shell/safe_buf (sanitized, read-only, span highlights in a lookout namespace); the label for
-- the tab line and the panel's status line; closing only the review tab.

local patch = require("support.patch")
local tab = require("lookout.shell.tab")
local async = require("lookout.async") -- the copy `tab` holds: another spec in the same run may load lookout anew

---The tab's non-floating windows, left to right (then top to bottom).
---@param page integer
---@return integer[]
local function windows(page)
  local wins = vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative == ""
  end, vim.api.nvim_tabpage_list_wins(page))
  table.sort(wins, function(a, b)
    local pa, pb = vim.api.nvim_win_get_position(a), vim.api.nvim_win_get_position(b)
    if pa[2] ~= pb[2] then
      return pa[2] < pb[2]
    end
    return pa[1] < pb[1]
  end)
  return wins
end

---Every tab but `skip` with its windows, their buffers and cursors: what the user would see.
---@param skip integer?
---@return table[]
local function layout(skip)
  local out = {}
  for _, page in ipairs(vim.api.nvim_list_tabpages()) do
    if page ~= skip then
      local wins = {}
      for _, w in ipairs(windows(page)) do
        wins[#wins + 1] = { win = w, buf = vim.api.nvim_win_get_buf(w), cursor = vim.api.nvim_win_get_cursor(w) }
      end
      out[#out + 1] = { tab = page, wins = wins }
    end
  end
  return out
end

---The listed buffers' numbers: a stray `[No Name]` buffer would show here.
---@return integer[]
local function listed()
  return vim.tbl_filter(function(b)
    return vim.bo[b].buflisted
  end, vim.api.nvim_list_bufs())
end

---Two user tabs, the first with a vertical split, a listed buffer each; the first tab current.
local function user_layout()
  local a = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(a, 0, -1, false, { "alpha", "beta", "gamma" })
  vim.api.nvim_win_set_buf(0, a)
  vim.api.nvim_win_set_cursor(0, { 2, 1 })
  vim.cmd("vsplit")
  vim.cmd("tabnew")
  vim.cmd("tabfirst")
end

---@param bufnr integer
---@return { row: integer, col: integer, end_col: integer, hl: string }[]
local function highlights(bufnr)
  local out = {}
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:find("^lookout") then
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
        out[#out + 1] = { row = m[2], col = m[3], end_col = m[4].end_col, hl = m[4].hl_group }
      end
    end
  end
  table.sort(out, function(x, y)
    return x.row < y.row or (x.row == y.row and x.col < y.col)
  end)
  return out
end

---@param line string
---@param spans { col: integer, end_col: integer, hl: string }[]?
---@return lookout.PanelLine
local function pline(line, spans)
  return { text = line, spans = spans or {}, action = { kind = "description" } }
end

after_each_check(function()
  vim.cmd("tabnew") -- a fresh tab, so no review tab (nor its t: variables) survives as the user's
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  local fresh = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(0, fresh)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= fresh then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  vim.o.hidden = true
end)

describe("tab.open", function()
  it("opens a new last tab, current, with the panel on the left and the pane on the right", function()
    user_layout()
    local page = tab.open()
    local pages = vim.api.nvim_list_tabpages()
    eq(3, #pages, "one tab more")
    eq(page, pages[#pages], "the review tab is the last tab")
    eq(page, vim.api.nvim_get_current_tabpage(), "and the current one")
    local wins = windows(page)
    eq(2, #wins, "the panel and the pane")
    local panel_win, panel_buf = tab.panel(page)
    eq(wins[1], panel_win, "the panel is the leftmost window")
    eq(wins[2], tab.pane(page), "the pane is right of it")
    eq(panel_win, vim.api.nvim_get_current_win(), "the cursor is in the panel")
    eq(true, vim.b[panel_buf].lookout_safe, "the panel is a safe_buf buffer")
    eq(false, vim.bo[panel_buf].modeline)
    eq(false, vim.bo[panel_buf].modifiable, "read-only")
    eq(false, vim.bo[panel_buf].buflisted)
    eq("lookoutpanel", vim.bo[panel_buf].filetype)
    local pane_buf = vim.api.nvim_win_get_buf(wins[2])
    eq(true, vim.b[pane_buf].lookout_safe, "the empty pane is a safe_buf buffer too")
    eq(false, vim.bo[pane_buf].buflisted)
  end)

  it("leaves every other tab, window, cursor and listed buffer as it was", function()
    user_layout()
    local before, bufs = layout(), listed()
    local page = tab.open()
    eq(before, layout(page), "the user's tabs, windows, buffers and cursors")
    eq(bufs, listed(), "no new listed buffer (no stray [No Name])")
  end)

  it("gives the panel a narrow fixed-width window without numbers, signs, folds or wrapping", function()
    vim.o.number = true
    local page = tab.open()
    local win = assert(tab.panel(page))
    eq(40, vim.api.nvim_win_get_width(win))
    eq(true, vim.wo[win].winfixwidth)
    eq(false, vim.wo[win].number)
    eq(false, vim.wo[win].relativenumber)
    eq("no", vim.wo[win].signcolumn)
    eq("0", vim.wo[win].foldcolumn)
    eq(false, vim.wo[win].wrap)
    eq(true, vim.wo[win].cursorline)
    eq(true, vim.api.nvim_get_option_value("number", { scope = "global" }), "the global 'number' kept")
    eq(true, vim.wo[assert(tab.pane(page))].number, "the pane keeps the user's window options")
    vim.o.number = false
  end)

  it("opens independent review tabs, each with its own panel", function()
    local first = tab.open()
    local second = tab.open()
    truthy(first ~= second, "two tabs")
    local _, b1 = tab.panel(first)
    local _, b2 = tab.panel(second)
    truthy(b1 ~= b2, "two panels")
    eq(3, #vim.api.nvim_list_tabpages())
  end)
end)

describe("tab.open when Neovim refuses", function()
  ---The user's tabs, windows, cursors, current tab and buffers, to compare after a refused open.
  local function snapshot()
    return { layout = layout(), current = vim.api.nvim_get_current_tabpage(), bufs = vim.api.nvim_list_bufs() }
  end

  ---Asserts the refused open raised `want` and left the user's snapshot `before` exactly as it was.
  local function refused(before, ok, err, want)
    eq(false, ok, "tab.open raised")
    truthy(tostring(err):find(want, 1, true), tostring(err))
    eq(before.layout, layout(), "no new tab; the user's tabs, windows and cursors as they were")
    eq(before.current, vim.api.nvim_get_current_tabpage(), "the user's tab is current again")
    eq(before.bufs, vim.api.nvim_list_bufs(), "no buffer left behind")
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      truthy(vim.bo[b].filetype ~= "lookoutpanel", "no lookoutpanel buffer")
    end
  end

  it("raises when :$tab sbuffer fails after making the tab, leaving no tab or panel behind", function()
    user_layout()
    local before = snapshot()
    local group = vim.api.nvim_create_augroup("tab_spec_refuse_tab", { clear = true })
    vim.api.nvim_create_autocmd("TabEnter", {
      group = group,
      once = true,
      callback = function()
        error("refused tab")
      end,
    })
    local ok, err = pcall(tab.open)
    vim.api.nvim_del_augroup_by_id(group)
    refused(before, ok, err, "refused tab")
  end)

  it("raises when the pane cannot open, closing the new tab and leaving no buffer behind", function()
    user_layout()
    local before = snapshot()
    local real = vim.api.nvim_open_win
    vim.api.nvim_open_win = function()
      error("refused split", 0)
    end
    local ok, err = pcall(tab.open)
    vim.api.nvim_open_win = real
    refused(before, ok, err, "refused split")
  end)
end)

describe("tab.draw_panel", function()
  it("writes the lines read-only and highlights each span in a lookout namespace", function()
    local page = tab.open()
    tab.draw_panel(page, {
      pline("#142 Refactor auth", { { col = 0, end_col = 4, hl = "LookoutPrNumber" } }),
      pline("alice → main · ✓ checks · snapshot", { { col = 17, end_col = 20, hl = "LookoutChecksPass" } }),
      pline(""),
    })
    local _, buf = tab.panel(page)
    eq({ "#142 Refactor auth", "alice → main · ✓ checks · snapshot", "" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    eq(false, vim.bo[buf].modifiable, "still read-only")
    eq({
      { row = 0, col = 0, end_col = 4, hl = "LookoutPrNumber" },
      { row = 1, col = 17, end_col = 20, hl = "LookoutChecksPass" },
    }, highlights(buf))
  end)

  it("sanitizes the lines and clamps a span to its sanitized line", function()
    local page = tab.open()
    tab.draw_panel(page, {
      pline("a\27[2Jb\r", { { col = 0, end_col = 7, hl = "LookoutTitle" } }),
      pline("/* vim: set ts=3: */"),
    })
    local _, buf = tab.panel(page)
    eq({ "a[2Jb", "/* vim: set ts=3: */" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    eq({ { row = 0, col = 0, end_col = 5, hl = "LookoutTitle" } }, highlights(buf))
    eq(false, vim.bo[buf].modeline, "modelines off")
  end)

  it("replaces the lines and highlights on a redraw, never accumulating them", function()
    local page = tab.open()
    tab.draw_panel(page, {
      pline("one", { { col = 0, end_col = 3, hl = "LookoutA" } }),
      pline("two", { { col = 0, end_col = 3, hl = "LookoutB" } }),
    })
    tab.draw_panel(page, { pline("three", { { col = 1, end_col = 2, hl = "LookoutC" } }) })
    local _, buf = tab.panel(page)
    eq({ "three" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    eq({ { row = 0, col = 1, end_col = 2, hl = "LookoutC" } }, highlights(buf))
  end)

  it("puts the panel cursor on the given line, clamped to the panel, and keeps it when none is given", function()
    local page = tab.open()
    local lines = { pline("a"), pline("b"), pline("c") }
    tab.draw_panel(page, lines, 2)
    local win = assert(tab.panel(page))
    eq({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
    tab.draw_panel(page, lines)
    eq({ 2, 0 }, vim.api.nvim_win_get_cursor(win), "kept")
    tab.draw_panel(page, lines, 99)
    eq({ 3, 0 }, vim.api.nvim_win_get_cursor(win), "clamped to the last line")
    tab.draw_panel(page, lines, 0)
    eq({ 1, 0 }, vim.api.nvim_win_get_cursor(win), "clamped to the first line")
  end)

  it("draws into a review tab that is not current and leaves the current tab alone", function()
    local first = tab.open()
    local second = tab.open()
    local before = layout()
    tab.draw_panel(first, { pline("first's panel") }, 1)
    eq(second, vim.api.nvim_get_current_tabpage(), "the current tab stays current")
    eq(before, layout(), "no window moved")
    local _, b1 = tab.panel(first)
    local _, b2 = tab.panel(second)
    eq({ "first's panel" }, vim.api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ "" }, vim.api.nvim_buf_get_lines(b2, 0, -1, false), "the other panel untouched")
  end)

  it("restores a panel the user closed, on the left, with its label", function()
    local page = tab.open()
    tab.set_label(page, "#142 · 0/7 · 0 drafts")
    local win, old = tab.panel(page)
    vim.api.nvim_win_close(assert(win), true)
    eq(false, vim.api.nvim_buf_is_valid(assert(old)), "closing the panel wiped it")
    eq(nil, tab.panel(page), "no panel now")
    tab.draw_panel(page, { pline("back") })
    local again, buf = tab.panel(page)
    truthy(again ~= nil, "a panel again")
    eq(again, windows(page)[1], "on the left")
    eq(2, #windows(page), "beside the pane")
    eq({ "back" }, vim.api.nvim_buf_get_lines(assert(buf), 0, -1, false))
    eq(true, vim.b[buf].lookout_safe)
    eq("#142 · 0/7 · 0 drafts", vim.api.nvim_eval_statusline(vim.wo[again].statusline, { winid = again }).str)
  end)

  it("restores one panel though an autocommand of the user's raises as it opens", function()
    local page = tab.open()
    vim.api.nvim_win_close(assert(tab.panel(page)), true)
    local surfaced = {}
    local id = vim.api.nvim_create_autocmd("BufWinEnter", {
      callback = function()
        error("the user's own")
      end,
    })
    local ok, err = pcall(patch.with_patched, patch.field(async, "surface", function(msg)
      surfaced[#surfaced + 1] = msg
    end), function()
      tab.draw_panel(page, { pline("back") })
    end)
    vim.api.nvim_del_autocmd(id)
    eq({ true, 1 }, { ok, #surfaced }, tostring(err))
    local win, buf = tab.panel(page)
    eq({ win, 2 }, { windows(page)[1], #windows(page) }, "the panel, and the pane")
    eq({ "back" }, vim.api.nvim_buf_get_lines(assert(buf), 0, -1, false))
  end)

  it("raises when a closed panel cannot be reopened, leaving no buffer behind", function()
    local page = tab.open()
    vim.api.nvim_win_close(assert(tab.panel(page)), true)
    local bufs = vim.api.nvim_list_bufs()
    local ok, err
    patch.with_patched(patch.field(vim.api, "nvim_open_win", function()
      error("refused split", 0)
    end), function()
      ok, err = pcall(tab.draw_panel, page, { pline("back") })
    end)
    eq({ false, "refused split" }, { ok, err })
    eq({ bufs, 1 }, { vim.api.nvim_list_bufs(), #windows(page) })
  end)

  it("does nothing for a tab that is gone", function()
    local page = tab.open()
    tab.close(page)
    local before = layout()
    tab.draw_panel(page, { pline("late") })
    eq(before, layout(), "nothing opened")
  end)
end)

describe("tab.set_label", function()
  it("keeps a single-line sanitized label for the tab line and shows it in the panel's status line", function()
    local page = tab.open()
    tab.set_label(page, "#142 · 3/7\n· 1\27 draft")
    eq("#142 · 3/7 · 1 draft", tab.label(page))
    eq("#142 · 3/7 · 1 draft", vim.t[page].lookout_label, "t:lookout_label for a user's tabline")
    local win = assert(tab.panel(page))
    eq("#142 · 3/7 · 1 draft", vim.api.nvim_eval_statusline(vim.wo[win].statusline, { winid = win }).str)
  end)

  it("shows a % in the label literally", function()
    local page = tab.open()
    tab.set_label(page, "100% · %f")
    local win = assert(tab.panel(page))
    eq("100% · %f", vim.api.nvim_eval_statusline(vim.wo[win].statusline, { winid = win }).str)
  end)

  it("labels each review tab on its own; a tab without a label has none", function()
    local first = tab.open()
    local second = tab.open()
    eq(nil, tab.label(first))
    tab.set_label(first, "#1 · 0/1 · 0 drafts")
    tab.set_label(second, "#2 · 1/1 · 0 drafts")
    eq("#1 · 0/1 · 0 drafts", tab.label(first))
    eq("#2 · 1/1 · 0 drafts", tab.label(second))
    local user = vim.api.nvim_list_tabpages()[1]
    eq(nil, tab.label(user), "the user's tab has no label")
  end)

  it("does nothing for a tab that is gone", function()
    local page = tab.open()
    tab.close(page)
    tab.set_label(page, "late")
    eq(nil, tab.label(page))
  end)
end)

describe("tab.close", function()
  it("closes only the review tab: the user's tabs, windows, cursors and buffers stay", function()
    user_layout()
    local before, bufs = layout(), listed()
    local page = tab.open()
    local _, panel_buf = tab.panel(page)
    local pane_buf = vim.api.nvim_win_get_buf(assert(tab.pane(page)))
    tab.close(page)
    eq(false, vim.api.nvim_tabpage_is_valid(page), "the review tab is gone")
    eq(before, layout(), "the user's tabs, windows and cursors")
    eq(bufs, listed(), "the user's buffers")
    eq(false, vim.api.nvim_buf_is_valid(assert(panel_buf)), "the panel wiped")
    eq(false, vim.api.nvim_buf_is_valid(pane_buf), "the pane's buffer wiped")
  end)

  it("closes a review tab that is not current and keeps the current tab current", function()
    local first = tab.open()
    local second = tab.open()
    tab.close(first)
    eq(false, vim.api.nvim_tabpage_is_valid(first))
    eq(second, vim.api.nvim_get_current_tabpage())
    eq(2, #vim.api.nvim_list_tabpages())
  end)

  it("keeps an unsaved edit of a buffer shown in the review tab, even with 'nohidden'", function()
    vim.o.hidden = false
    local page = tab.open()
    local edited = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(edited, 0, -1, false, { "unsaved" })
    vim.api.nvim_win_set_buf(assert(tab.pane(page)), edited)
    eq(true, vim.bo[edited].modified)
    tab.close(page)
    eq(false, vim.api.nvim_tabpage_is_valid(page))
    eq(true, vim.api.nvim_buf_is_valid(edited), "the buffer kept")
    eq({ "unsaved" }, vim.api.nvim_buf_get_lines(edited, 0, -1, false), "with its edit")
  end)

  it("closing the only tab leaves one tab and no lookout buffer on screen", function()
    local page = tab.open()
    vim.cmd("tabonly")
    eq(1, #vim.api.nvim_list_tabpages())
    local _, panel_buf = tab.panel(page)
    tab.close(page)
    eq(1, #vim.api.nvim_list_tabpages(), "one tab")
    eq(false, vim.api.nvim_tabpage_is_valid(page), "not the review tab")
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      truthy(vim.b[vim.api.nvim_win_get_buf(w)].lookout_safe ~= true, "no lookout buffer on screen")
    end
    eq(false, vim.api.nvim_buf_is_valid(assert(panel_buf)))
  end)

  it("does nothing for a tab that is gone", function()
    local page = tab.open()
    tab.close(page)
    local before = layout()
    tab.close(page)
    eq(before, layout())
  end)
end)

describe("tab.panel and tab.pane", function()
  it("answer nil for a tab that is not a review tab, or is gone", function()
    local user = vim.api.nvim_get_current_tabpage()
    eq(nil, tab.panel(user))
    eq(nil, tab.pane(user))
    local page = tab.open()
    tab.close(page)
    eq(nil, tab.panel(page))
    eq(nil, tab.pane(page))
  end)

  it("pane is the rightmost window beside the panel; one the user closed is restored on the right", function()
    local page = tab.open()
    local pane = assert(tab.pane(page))
    vim.api.nvim_win_close(pane, true)
    eq(1, #windows(page), "the panel alone")
    local again = assert(tab.pane(page))
    local wins = windows(page)
    eq(2, #wins, "the pane is back")
    eq(again, wins[2], "right of the panel")
    eq(40, vim.api.nvim_win_get_width(wins[1]), "the panel keeps its width")
  end)

  it("pane names the rightmost window when the pane is split in two", function()
    local page = tab.open()
    local pane = assert(tab.pane(page))
    local head = vim.api.nvim_open_win(vim.api.nvim_win_get_buf(pane), false, { split = "right", win = pane })
    eq(head, tab.pane(page))
  end)

  it("pane names the bottom window of the rightmost column when the pane is split top and bottom", function()
    local page = tab.open()
    local pane = assert(tab.pane(page))
    local bottom = vim.api.nvim_open_win(vim.api.nvim_win_get_buf(pane), false, { split = "below", win = pane })
    eq(bottom, tab.pane(page))
  end)

  it("pane raises when a closed pane cannot be reopened, leaving no buffer behind", function()
    local page = tab.open()
    vim.api.nvim_win_close(assert(tab.pane(page)), true)
    local bufs = vim.api.nvim_list_bufs()
    local real = vim.api.nvim_open_win
    vim.api.nvim_open_win = function()
      error("refused split", 0)
    end
    local ok, err = pcall(tab.pane, page)
    vim.api.nvim_open_win = real
    eq(false, ok)
    eq("refused split", err)
    eq(bufs, vim.api.nvim_list_bufs(), "the placeholder wiped")
    eq(1, #windows(page), "the panel alone, as it was")
  end)
end)

describe("tab.is_open", function()
  it("answers an open tab true and a closed one false, inside the closed tab's own TabClosed too (where 0.10's nvim_tabpage_is_valid still answers true)", function()
    local first = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local closing = vim.api.nvim_get_current_tabpage()
    eq({ true, true }, { tab.is_open(first), tab.is_open(closing) })
    local seen
    local id = vim.api.nvim_create_autocmd("TabClosed", {
      callback = function()
        seen = { tab.is_open(closing), tab.is_open(first) }
      end,
    })
    vim.cmd("tabclose")
    vim.api.nvim_del_autocmd(id)
    eq({ false, true }, seen, "inside TabClosed")
    eq(false, tab.is_open(closing))
  end)
end)
