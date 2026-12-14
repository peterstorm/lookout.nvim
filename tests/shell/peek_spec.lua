-- shell/peek: the peek float (AS-012, AS-013, FR-011) and the blame answer (FR-060, AS-053, AS-054) over
-- real windows. `show(path, source)` opens a focused float on source(1), a lookout.Peek: titled by the
-- model's title, its diff as the lines; <Tab>/<S-Tab> ask the source for the next or previous PR on the
-- line and redraw in place; `y` writes the URL to the unnamed and "+" registers; `o` closes the float
-- and opens the review at the file and the model's line; q/<Esc> close it, back in the window it came
-- from. `blame(answer, repo)` shows a BlameAnswer in the same single float, `o` opening the PR's or the
-- commit's review. Keys come from keys.views.peek; every buffer comes from safe_buf. world's after-each
-- cleanup unloads lookout and closes every window, so each testcase requires the module afresh.

require("support.world") -- its after-each restart: fresh lookout modules, one window

local REPO = { host = "github.com", owner = "acme", name = "app" }
local SHA = "0123456789abcdef0123456789abcdef01234567"

---Closes every float in every tab, leaving a normal window current.
local function close_floats()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
end

local cleanups = {}

---A testcase whose floats are closed and whose registered cleanups run after it, failed or not.
---@param name string
---@param body fun()
local function case(name, body)
  it(name, function()
    local ok, e = xpcall(body, debug.traceback)
    close_floats()
    for i = #cleanups, 1, -1 do
      cleanups[i]()
    end
    cleanups = {}
    if not ok then
      error(e, 0)
    end
  end)
end

---A parsed Config over `opts`.
---@param opts table?
---@return lookout.Config
local function config(opts)
  local r = require("lookout.core.config").parse(opts)
  assert(r.ok, vim.inspect(r.error))
  return r.value
end

---A PeekView over `opts` whose review opens are recorded in the answered log, as { request, at }.
---@param opts table?
---@return table view
---@return table[] opened
local function peek_view(opts)
  local opened = {}
  local view = require("lookout.shell.peek").new({
    config = config(opts),
    open_review = function(request, at)
      opened[#opened + 1] = { request = request, at = at }
    end,
  })
  return view, opened
end

---A PrSummary for #n.
---@param n integer
---@return lookout.PrSummary
local function pr(n)
  return {
    number = n,
    title = "change " .. n,
    author = { kind = "user", login = "alice" },
    is_draft = false,
    head_ref = "feature-" .. n,
    head_oid = SHA,
    base_ref = "main",
    updated_at = 0,
    review_requested = false,
    viewer_is_author = false,
    files = {},
    files_truncated = false,
  }
end

---A Peek of #n, the i-th of `count` PRs on the line.
---@param n integer
---@param i integer
---@param count integer
---@return lookout.Peek
local function peek_model(n, i, count)
  return {
    pr = pr(n),
    index = i,
    count = count,
    title = ("#%d change %d · alice · 2d ago"):format(n, n),
    diff = { "@@ -40,1 +40,1 @@", "-local mine = 0", ("+local pr_%d = 1"):format(n) },
    url = ("https://github.com/acme/app/pull/%d"):format(n),
    line = 40 + i,
  }
end

---A source over the PRs `numbers` on one line; `asked` logs every index it is asked for.
---@param numbers integer[]
---@return fun(i: integer): lookout.Peek?
---@return integer[] asked
local function source(numbers)
  local asked = {}
  return function(i)
    asked[#asked + 1] = i
    local n = numbers[i]
    return n and peek_model(n, i, #numbers) or nil
  end, asked
end

---@param win integer
---@return string
local function title_of(win)
  local title = vim.api.nvim_win_get_config(win).title
  if type(title) == "table" then
    return table.concat(vim.tbl_map(function(c)
      return c[1]
    end, title))
  end
  return title or ""
end

---The floats of the current tab: { win, buf }.
---@return { win: integer, buf: integer }[]
local function floats()
  local out = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      out[#out + 1] = { win = w, buf = vim.api.nvim_win_get_buf(w) }
    end
  end
  return out
end

---The one float of the current tab.
---@return { win: integer, buf: integer }
local function the_float()
  local fs = floats()
  eq(1, #fs, "one float")
  return fs[1]
end

---@param buf integer
---@return string[]
local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---Whether `buf` has a buffer-local lookout map for `lhs` in Normal mode.
---@param buf integer
---@param lhs string
---@return boolean
local function mapped(buf, lhs)
  local want = vim.api.nvim_replace_termcodes(lhs, true, true, true)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    local raw = m.lhsraw or vim.api.nvim_replace_termcodes(m.lhs, true, true, true)
    if raw == want and type(m.desc) == "string" and m.desc:find("^lookout") then
      return true
    end
  end
  return false
end

---A normal window on a file-like buffer with the cursor on line 40; answers the window.
---@return integer
local function source_window()
  local buf = vim.api.nvim_get_current_buf()
  local filler = {}
  for i = 1, 60 do
    filler[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, filler)
  vim.api.nvim_win_set_cursor(0, { 40, 0 })
  return vim.api.nvim_get_current_win()
end

---Installs a capturing clipboard provider until the testcase ends; answers what "+" was last given.
---@return table<string, string>
local function capture_clipboard()
  local copied = {}
  local saved = vim.g.clipboard
  local function reload()
    vim.g.loaded_clipboard_provider = nil
    vim.cmd("runtime autoload/provider/clipboard.vim")
  end
  vim.g.clipboard = {
    name = "lookout-peek-test",
    copy = {
      ["+"] = function(ls)
        copied["+"] = table.concat(ls, "\n")
      end,
      ["*"] = function(ls)
        copied["*"] = table.concat(ls, "\n")
      end,
    },
    paste = {
      ["+"] = function()
        return { vim.split(copied["+"] or "", "\n"), "v" }
      end,
      ["*"] = function()
        return { vim.split(copied["*"] or "", "\n"), "v" }
      end,
    },
  }
  reload()
  cleanups[#cleanups + 1] = function()
    vim.g.clipboard = saved
    reload()
  end
  return copied
end

describe("peek.show", function()
  case("opens a focused safe float titled by the model, showing its diff", function()
    local from = source_window()
    local view = peek_view()
    view.show("src/auth.lua", (source({ 142 })))
    local f = the_float()
    eq(f.win, vim.api.nvim_get_current_win(), "the float has focus")
    eq("#142 change 142 · alice · 2d ago", title_of(f.win))
    eq({ "@@ -40,1 +40,1 @@", "-local mine = 0", "+local pr_142 = 1" }, lines(f.buf))
    eq(true, vim.b[f.buf].lookout_safe, "b:lookout_safe")
    eq(false, vim.bo[f.buf].modeline, "modelines off")
    eq(false, vim.bo[f.buf].modifiable, "read-only")
    eq("diff", vim.bo[f.buf].filetype)
    truthy(from ~= f.win, "a new window")
  end)

  case("opens nothing when the source has no PR on the line", function()
    local from = source_window()
    local src, asked = source({})
    peek_view().show("src/auth.lua", src)
    eq(0, #floats(), "no float")
    eq(from, vim.api.nvim_get_current_win(), "the cursor stays in the file")
    eq({ 1 }, asked, "asked for the first PR once")
  end)

  case("<Tab> and <S-Tab> cycle the PRs on the line in place, wrapping at both ends", function()
    source_window()
    local src, asked = source({ 170, 171 })
    peek_view().show("src/auth.lua", src)
    local f = the_float()
    press("<Tab>")
    eq("#171 change 171 · alice · 2d ago", title_of(f.win))
    eq("+local pr_171 = 1", lines(f.buf)[3])
    press("<Tab>")
    eq("#170 change 170 · alice · 2d ago", title_of(f.win), "<Tab> wraps to the first")
    press("<S-Tab>")
    eq("#171 change 171 · alice · 2d ago", title_of(f.win), "<S-Tab> wraps to the last")
    press("<S-Tab>")
    eq("#170 change 170 · alice · 2d ago", title_of(f.win))
    eq({ 1, 2, 1, 2, 1 }, asked)
    eq(f.win, the_float().win, "the same float, cycled in place")
    eq(f.win, vim.api.nvim_get_current_win(), "focus stays in the float")
  end)

  case("<Tab> and <S-Tab> on a line one PR touches leave the float as it is", function()
    source_window()
    local src, asked = source({ 142 })
    peek_view().show("src/auth.lua", src)
    local f = the_float()
    local before = lines(f.buf)
    press("<Tab>")
    press("<S-Tab>")
    eq(f.win, the_float().win)
    eq("#142 change 142 · alice · 2d ago", title_of(f.win))
    eq(before, lines(f.buf))
    eq({ 1 }, asked, "no second lookup")
  end)

  case("a PR gone from the line when cycling closes the float, back in the file", function()
    local from = source_window()
    local calls = 0
    peek_view().show("src/auth.lua", function(i)
      calls = calls + 1
      return calls == 1 and peek_model(170, i, 2) or nil
    end)
    press("<Tab>")
    eq(0, #floats(), "closed")
    eq(from, vim.api.nvim_get_current_win(), "back in the file")
  end)

  case("y copies the shown PR's URL to the unnamed and + registers", function()
    local copied = capture_clipboard()
    source_window()
    peek_view().show("src/auth.lua", (source({ 170, 171 })))
    press("<Tab>")
    press("y")
    eq("https://github.com/acme/app/pull/171", vim.fn.getreg('"'))
    eq("https://github.com/acme/app/pull/171", copied["+"])
    eq(1, #floats(), "the float stays open")
  end)

  case("o closes the float and opens the shown PR's review at the file and the model's line", function()
    local from = source_window()
    local view, opened = peek_view()
    view.show("src/auth.lua", (source({ 170, 171 })))
    press("<Tab>")
    press("o")
    eq(0, #floats(), "the float closed")
    eq(from, vim.api.nvim_get_current_win(), "back in the file")
    eq({ { request = { kind = "pr", number = 171 }, at = { path = "src/auth.lua", line = 42 } } }, opened)
  end)

  case("q closes the float, and so does <Esc>, each back in the file", function()
    local from = source_window()
    local view = peek_view()
    view.show("src/auth.lua", (source({ 142 })))
    press("q")
    eq(0, #floats(), "q closes")
    eq(from, vim.api.nvim_get_current_win())
    view.show("src/auth.lua", (source({ 142 })))
    eq(1, #floats())
    press("<Esc>")
    eq(0, #floats(), "<Esc> closes")
    eq(from, vim.api.nvim_get_current_win())
  end)

  case("peeking again while a float is open replaces it: one float, on the new PR", function()
    local from = source_window()
    local view = peek_view()
    view.show("src/auth.lua", (source({ 142 })))
    vim.api.nvim_set_current_win(from)
    view.show("src/auth.lua", (source({ 151 })))
    local f = the_float()
    eq("#151 change 151 · alice · 2d ago", title_of(f.win))
    eq(f.win, vim.api.nvim_get_current_win(), "the new float has focus")
    press("q")
    eq(from, vim.api.nvim_get_current_win(), "back in the file")
  end)

  case("a float closed another way is forgotten: the next peek opens fresh", function()
    source_window()
    local view = peek_view()
    view.show("src/auth.lua", (source({ 142 })))
    vim.cmd("close")
    eq(0, #floats())
    view.show("src/auth.lua", (source({ 151 })))
    eq("#151 change 151 · alice · 2d ago", title_of(the_float().win))
  end)

  case("its keys follow keys.views.peek: remapped keys act, disabled ones are not mapped", function()
    source_window()
    local src = source({ 170, 171 })
    local view = peek_view({ keys = { views = { peek = { next = "n", yank = false, close_alt = false } } } })
    view.show("src/auth.lua", src)
    local f = the_float()
    eq(false, mapped(f.buf, "<Tab>"), "<Tab> is not mapped once next is n")
    eq(false, mapped(f.buf, "y"), "a disabled yank is not mapped")
    eq(false, mapped(f.buf, "<Esc>"), "a disabled close_alt is not mapped")
    eq(true, mapped(f.buf, "<S-Tab>"))
    press("n")
    eq("#171 change 171 · alice · 2d ago", title_of(f.win), "n cycles")
  end)

  case("control characters in the title and the diff never reach the screen", function()
    source_window()
    peek_view().show("src/auth.lua", function(i)
      local p = peek_model(142, i, 1)
      p.title = "#142 evil\27]52;c;x\7\n title · alice · 2d ago"
      p.diff = { "+local x = 1\27[31m", "-gone\r" }
      return p
    end)
    local f = the_float()
    eq("#142 evil]52;c;x title · alice · 2d ago", title_of(f.win))
    eq({ "+local x = 1[31m", "-gone" }, lines(f.buf))
  end)

  case("the footer names the position and the configured keys", function()
    source_window()
    peek_view().show("src/auth.lua", (source({ 170, 171 })))
    local footer = vim.api.nvim_win_get_config(the_float().win).footer
    local s = type(footer) == "table" and table.concat(vim.tbl_map(function(c)
      return c[1]
    end, footer)) or footer
    truthy(s:find("1/2", 1, true), "position: " .. s)
    truthy(s:find("<Tab> next", 1, true), "next key: " .. s)
    truthy(s:find("o review", 1, true), "open key: " .. s)
    truthy(s:find("q close", 1, true), "close key: " .. s)
  end)
end)

describe("peek float size", function()
  local ROWS_MAX, WIDTH_MIN, WIDTH_MAX = 20, 30, 100

  ---Sets the editor to `columns` x `rows` until the testcase ends.
  ---@param columns integer
  ---@param rows integer
  local function editor(columns, rows)
    local saved_columns, saved_lines = vim.o.columns, vim.o.lines
    vim.o.columns, vim.o.lines = columns, rows
    cleanups[#cleanups + 1] = function()
      vim.o.columns, vim.o.lines = saved_columns, saved_lines
    end
  end

  ---A diff of `rows` lines, the first `width` display cells wide.
  ---@param rows integer
  ---@param width integer
  ---@return string[]
  local function diff(rows, width)
    local out = { "+" .. ("x"):rep(width - 1) }
    for i = 2, rows do
      out[i] = "+" .. i
    end
    return out
  end

  ---A source over one PR per diff in `diffs`, each titled "#<n>" so the diff decides the width.
  ---@param diffs string[][]
  ---@return fun(i: integer): lookout.Peek?
  local function sized(diffs)
    return function(i)
      if diffs[i] == nil then
        return nil
      end
      local p = peek_model(170 + i, i, #diffs)
      p.title = "#" .. p.pr.number
      p.diff = diffs[i]
      return p
    end
  end

  ---@return vim.api.keyset.win_config
  local function frame()
    return vim.api.nvim_win_get_config(the_float().win)
  end

  ---The display width of the float's footer.
  ---@return integer
  local function footer_width()
    local footer = frame().footer
    return vim.fn.strdisplaywidth(type(footer) == "table" and table.concat(vim.tbl_map(function(c)
      return c[1]
    end, footer)) or footer)
  end

  case("a short, narrow diff gets WIDTH_MIN columns and one row per line", function()
    editor(200, 60)
    source_window()
    -- without yank the footer ("o review · q close") is narrower than WIDTH_MIN too
    peek_view({ keys = { views = { peek = { yank = false } } } }).show("src/auth.lua", sized({ diff(3, 10) }))
    truthy(footer_width() < WIDTH_MIN, "footer narrower than WIDTH_MIN: " .. footer_width())
    eq(3, frame().height)
    eq(WIDTH_MIN, frame().width)
  end)

  case("a footer wider than the diff and WIDTH_MIN sets the width", function()
    editor(200, 60)
    source_window()
    peek_view().show("src/auth.lua", sized({ diff(3, 10), diff(3, 10) }))
    truthy(footer_width() > WIDTH_MIN, "footer wider than WIDTH_MIN: " .. footer_width())
    eq(footer_width(), frame().width)
  end)

  case("a long, wide diff is clamped to ROWS_MAX rows and WIDTH_MAX columns", function()
    editor(200, 60)
    source_window()
    peek_view().show("src/auth.lua", sized({ diff(50, 300) }))
    eq(ROWS_MAX, frame().height)
    eq(WIDTH_MAX, frame().width)
  end)

  case("a diff between WIDTH_MIN and WIDTH_MAX wide is as wide as its widest line", function()
    editor(200, 60)
    source_window()
    peek_view().show("src/auth.lua", sized({ diff(5, 64) }))
    eq(64, frame().width)
    eq(5, frame().height)
  end)

  case("on a narrow editor the float fits inside it with its border, and is at least 1 column", function()
    editor(12, 60) -- 12 is the narrowest 'columns' Neovim accepts
    source_window()
    peek_view().show("src/auth.lua", sized({ diff(3, 300) }))
    local width = frame().width
    truthy(width >= 1, "at least 1 column: " .. width)
    truthy(width + 2 <= vim.o.columns, "fits with its border: " .. width .. " in " .. vim.o.columns)
  end)

  case("on a short editor the float fits inside it with its border and the command line", function()
    editor(200, 12)
    source_window()
    peek_view().show("src/auth.lua", sized({ diff(50, 40) }))
    local height = frame().height
    truthy(height >= 1, "at least 1 row: " .. height)
    truthy(height + 2 <= vim.o.lines - vim.o.cmdheight, "fits: " .. height .. " rows in " .. vim.o.lines)
  end)

  case("on an editor too short for any diff row the float still has 1 row", function()
    editor(200, 4)
    source_window()
    peek_view().show("src/auth.lua", sized({ diff(50, 40) }))
    eq(1, frame().height)
  end)

  case("a diff line holding a NUL opens the float, the line shown without it", function()
    editor(200, 60)
    source_window()
    peek_view().show("src/auth.lua", sized({ { "@@ -1 +1 @@", "+a\0b", "-c" } }))
    eq({ "@@ -1 +1 @@", "+ab", "-c" }, lines(the_float().buf))
  end)

  case("a line's width is measured as shown, after its control characters are stripped", function()
    editor(200, 60)
    source_window()
    -- raw, each control is 2 cells (^[, ^@): 50 + 2 * 40 = 130, clamped to WIDTH_MAX; shown, 50 cells
    local line = "+" .. ("x"):rep(49) .. ("\27\0"):rep(20)
    peek_view().show("src/auth.lua", sized({ { line, "+y" } }))
    eq(50, frame().width)
    eq("+" .. ("x"):rep(49), lines(the_float().buf)[1])
  end)

  case("cycling to a PR whose diff holds a NUL redraws it, measured as shown", function()
    editor(200, 60)
    source_window()
    -- shown, 80 cells (wider than the 2-PR footer); raw, 80 + 2 * 30 = 140, clamped to WIDTH_MAX
    peek_view().show("src/auth.lua", sized({ diff(3, 10), { "+" .. ("x"):rep(79) .. ("\0"):rep(30), "+z" } }))
    press("<Tab>")
    truthy(footer_width() < 80, "footer narrower than the line: " .. footer_width())
    eq(80, frame().width)
    eq({ "+" .. ("x"):rep(79), "+z" }, lines(the_float().buf))
  end)

  case("a title holding a NUL opens the float, titled without it and measured as shown", function()
    editor(200, 60)
    source_window()
    local src = sized({ diff(3, 10) })
    -- shown, "#171 " and 55 x: 60 cells, wider than the diff and the footer; raw, the NULs add 2 cells each
    peek_view().show("src/auth.lua", function(i)
      local p = src(i)
      if p then
        p.title = "#171 " .. ("x"):rep(55) .. ("\0"):rep(30)
      end
      return p
    end)
    eq("#171 " .. ("x"):rep(55), title_of(the_float().win))
    truthy(footer_width() < 60, "footer narrower than the title: " .. footer_width())
    eq(60, frame().width)
  end)

  case("a line holding a tab is measured at the float's 'tabstop', not the source buffer's", function()
    editor(200, 60)
    local saved_global = vim.go.tabstop
    vim.go.tabstop = 8
    local src = vim.api.nvim_get_current_buf()
    local saved_local = vim.bo[src].tabstop
    vim.bo[src].tabstop = 2
    cleanups[#cleanups + 1] = function()
      vim.go.tabstop = saved_global
      if vim.api.nvim_buf_is_valid(src) then
        vim.bo[src].tabstop = saved_local
      end
    end
    source_window()
    -- in the float (tabstop 8) "+<Tab>" takes 8 cells, so 8 + 40 = 48; at the source's tabstop 2, 42
    peek_view().show("src/auth.lua", sized({ { "+\t" .. ("x"):rep(40), "+y" } }))
    eq(8, vim.bo[the_float().buf].tabstop)
    eq(48, frame().width)
  end)

  case("cycling resizes the float to the shown PR's diff", function()
    editor(200, 60)
    source_window()
    peek_view().show("src/auth.lua", sized({ diff(3, 10), diff(50, 300) }))
    eq(3, frame().height)
    local narrow = frame().width
    truthy(narrow < WIDTH_MAX, "the short diff's float is narrower than WIDTH_MAX: " .. narrow)
    press("<Tab>")
    eq(ROWS_MAX, frame().height)
    eq(WIDTH_MAX, frame().width)
    press("<Tab>")
    eq(3, frame().height)
    eq(narrow, frame().width)
  end)
end)

describe("peek.blame", function()
  ---@return lookout.BlamedPr
  local function blamed_pr()
    return {
      kind = "pr",
      commit = SHA,
      pr = { number = 120, title = "Add login form", author = { kind = "user", login = "bob" }, base_ref = "main", state = { kind = "merged", at = 0 } },
    }
  end

  case("a PR answer names #<n>, its title, author, state and commit; o opens the PR's review", function()
    local from = source_window()
    local view, opened = peek_view()
    view.blame(blamed_pr(), REPO)
    local f = the_float()
    eq(f.win, vim.api.nvim_get_current_win(), "the float has focus, as the peek float does")
    eq("#120 Add login form", title_of(f.win))
    local body = table.concat(lines(f.buf), "\n")
    truthy(body:find("bob", 1, true), body)
    truthy(body:find("merged into main", 1, true), body)
    truthy(body:find("0123456", 1, true), body)
    eq(true, vim.b[f.buf].lookout_safe)
    press("o")
    eq(0, #floats())
    eq(from, vim.api.nvim_get_current_win())
    eq({ { request = { kind = "pr", number = 120 } } }, opened)
  end)

  case("y on a PR answer copies the PR's URL", function()
    local copied = capture_clipboard()
    source_window()
    peek_view().blame(blamed_pr(), REPO)
    press("y")
    eq("https://github.com/acme/app/pull/120", vim.fn.getreg('"'))
    eq("https://github.com/acme/app/pull/120", copied["+"])
  end)

  case("a commit answer names its 7-char SHA and subject, no PR; o opens the commit's review", function()
    local copied = capture_clipboard()
    source_window()
    local view, opened = peek_view()
    view.blame({ kind = "commit", commit = SHA, summary = "Trim the old module", git_author = "Carol" }, REPO)
    local f = the_float()
    eq("0123456 Trim the old module", title_of(f.win))
    local body = title_of(f.win) .. "\n" .. table.concat(lines(f.buf), "\n")
    truthy(body:find("Carol", 1, true), body)
    eq(nil, body:find("#%d+"), "no PR in the float:\n" .. body)
    press("y")
    eq("https://github.com/acme/app/commit/" .. SHA, copied["+"])
    press("o")
    eq(0, #floats())
    eq({ { request = { kind = "commit", rev = { kind = "full", sha = SHA } } } }, opened)
  end)

  case("an uncommitted answer says so and offers no review and no URL; q closes it", function()
    local from = source_window()
    local view, opened = peek_view()
    view.blame({ kind = "uncommitted" }, REPO)
    local f = the_float()
    truthy((title_of(f.win) .. table.concat(lines(f.buf), "\n")):find("not committed", 1, true))
    eq(false, mapped(f.buf, "o"), "no review to open")
    eq(false, mapped(f.buf, "y"), "no URL to copy")
    eq(false, mapped(f.buf, "<Tab>"), "nothing to cycle")
    press("q")
    eq(0, #floats())
    eq(from, vim.api.nvim_get_current_win())
    eq({}, opened)
  end)

  case("a blame answer replaces an open peek float: one float", function()
    local from = source_window()
    local view = peek_view()
    view.show("src/auth.lua", (source({ 142 })))
    vim.api.nvim_set_current_win(from)
    view.blame(blamed_pr(), REPO)
    eq("#120 Add login form", title_of(the_float().win))
  end)
end)
