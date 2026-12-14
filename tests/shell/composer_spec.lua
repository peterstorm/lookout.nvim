-- shell/composer: the composer float (AS-042, AS-043) over real windows. It opens below the commented
-- line through safe_buf (an acwrite buffer), titled ComposerModel.title, holding only ComposerModel.lines;
-- the code shows as virtual lines of the buffer. Its events: save (<C-s> = keys.views.composer.save, and
-- :w), keep (q), discard (:q!); any other close reports nothing. world's after-each cleanup unloads
-- lookout and closes every window, so each testcase requires the module afresh.

require("support.world")

---Closes every float, leaving a normal window current: world's reset keeps the current window, which
---must not be a float a testcase left behind.
local function close_floats()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
end

---A testcase whose floats are closed after it, failed or not.
---@param name string
---@param body fun()
local function case(name, body)
  it(name, function()
    local ok, e = xpcall(body, debug.traceback)
    close_floats()
    if not ok then
      error(e, 0)
    end
  end)
end

---@return table
local function composer()
  return require("lookout.shell.composer")
end

---A parsed Config over `opts`.
---@param opts table?
---@return lookout.Config
local function config(opts)
  local r = require("lookout.core.config").parse(opts)
  assert(r.ok, vim.inspect(r.error))
  return r.value
end

---A ComposerModel for a line draft on src/auth.lua:40 (RIGHT); `over` replaces fields.
---@param over table?
---@return lookout.ComposerModel
local function model(over)
  local m = {
    draft = { kind = "line", id = "d1", path = "src/auth.lua", side = "RIGHT", commit = ("a"):rep(40), line = 40, snapshot = { "local v = 40" }, body = "" },
    title = "src/auth.lua:40 (RIGHT)",
    code = { "local v = 40" },
    lines = { "" },
  }
  for k, v in pairs(over or {}) do
    m[k] = v
  end
  return m
end

---Events that record every call in `log`, in order.
---@return lookout.ComposerEvents events
---@return table[] log
local function recorder()
  local log = {}
  return {
    save = function(lines)
      log[#log + 1] = { "save", lines }
    end,
    keep = function(lines)
      log[#log + 1] = { "keep", lines }
    end,
    discard = function()
      log[#log + 1] = { "discard" }
    end,
  }, log
end

---A normal window holding a 60-line scratch buffer, cursor on line 1: where the comment key was pressed.
---@return integer win
local function source_window()
  local buf = vim.api.nvim_get_current_buf()
  local lines = {}
  for i = 1, 60 do
    lines[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false
  return vim.api.nvim_get_current_win()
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

---Every virtual line drawn in `buf`, as text.
---@param buf integer
---@return string[]
local function virt_text_lines(buf)
  local out = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    for _, chunks in ipairs(m[4].virt_lines or {}) do
      out[#out + 1] = table.concat(vim.tbl_map(function(c)
        return c[1]
      end, chunks))
    end
  end
  return out
end

---The buffer-local lookout map for `lhs` in `mode`, or nil.
---@param buf integer
---@param mode string
---@param lhs string
---@return table?
local function lookout_map(buf, mode, lhs)
  local want = vim.api.nvim_replace_termcodes(lhs, true, true, true)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
    local raw = m.lhsraw or vim.api.nvim_replace_termcodes(m.lhs, true, true, true)
    -- `<C-s>` is stored in its modifier form, its plain control byte as lhsrawalt.
    local hit = raw == want or m.lhsrawalt == want
    if hit and type(m.desc) == "string" and m.desc:find("^lookout") then
      return m
    end
  end
  return nil
end

---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---@param cmd string
---@param bang boolean?
local function ex(cmd, bang)
  vim.api.nvim_cmd({ cmd = cmd, bang = bang or false }, {})
end

---Runs the event loop until the scheduled wipe of `buf` happened.
---@param buf integer
local function await_wiped(buf)
  await(function()
    return not vim.api.nvim_buf_is_valid(buf)
  end, nil, "the composer buffer wiped")
end

describe("composer.open", function()
  case("opens a float below the anchor line, titled path:line (side), holding the cursor in a safe acwrite buffer", function()
    local src = source_window()
    vim.api.nvim_win_set_cursor(src, { 10, 0 })
    local on = recorder()
    local view = composer().new(config()).open(model(), { win = src, line = 10 }, on)
    eq(view.win, vim.api.nvim_get_current_win(), "the cursor is in the composer")
    eq(view.bufnr, vim.api.nvim_win_get_buf(view.win))
    eq("src/auth.lua:40 (RIGHT)", title_of(view.win))
    local cfg = vim.api.nvim_win_get_config(view.win)
    eq("win", cfg.relative)
    eq(src, cfg.win)
    local top = vim.fn.win_screenpos(view.win)[1]
    local line_row = vim.fn.win_screenpos(src)[1] + 9
    truthy(top > line_row, ("the composer (row %d) opens below line 10 (row %d)"):format(top, line_row))
    eq("acwrite", vim.bo[view.bufnr].buftype)
    eq(true, vim.b[view.bufnr].lookout_safe)
    eq(false, vim.bo[view.bufnr].modeline)
    eq(false, vim.bo[view.bufnr].swapfile)
    eq("markdown", vim.bo[view.bufnr].filetype)
    eq(false, vim.bo[view.bufnr].modified)
  end)

  case("holds only the model's lines and shows the code as virtual lines above them, scrolled into view", function()
    local src = source_window()
    local code = { "a = 1", "b = 2", "c = 3" }
    local view = composer().new(config()).open(model({ code = code, lines = { "first", "second" } }), { win = src, line = 1 }, recorder())
    eq({ "first", "second" }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
    eq(code, virt_text_lines(view.bufnr))
    eq(3, vim.api.nvim_win_call(view.win, vim.fn.winsaveview).topfill, "the code lines are in view")
    eq(6, vim.api.nvim_win_get_height(view.win), "the code's 3 rows and at least 3 for the text")
  end)

  case("prefills a suggestion's block as editable text", function()
    local src = source_window()
    local lines = { "", "```suggestion", "local v = 40", "```" }
    local view = composer().new(config()).open(model({ lines = lines }), { win = src, line = 1 }, recorder())
    eq(lines, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
  end)

  case("shows no code for a file-level draft", function()
    local src = source_window()
    local m = model({ title = "src/auth.lua (file)", code = {} })
    local view = composer().new(config()).open(m, { win = src, line = 1 }, recorder())
    eq("src/auth.lua (file)", title_of(view.win))
    eq({}, virt_text_lines(view.bufnr))
  end)

  case("strips control characters from the title and the code", function()
    local src = source_window()
    local m = model({ title = "src/a\27[2J.lua:1 (RIGHT)\r", code = { "x\0y\194\155z" }, lines = { "body\7" } })
    local view = composer().new(config()).open(m, { win = src, line = 1 }, recorder())
    eq("src/a[2J.lua:1 (RIGHT)", title_of(view.win))
    eq({ "xyz" }, virt_text_lines(view.bufnr))
    eq({ "body" }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
  end)
end)

describe("composer events", function()
  case("<C-s> saves the text in normal and insert mode and keeps the float open", function()
    local src = source_window()
    local on, log = recorder()
    local view = composer().new(config()).open(model(), { win = src, line = 1 }, on)
    truthy(lookout_map(view.bufnr, "n", "<C-s>"), "<C-s> mapped in normal mode")
    truthy(lookout_map(view.bufnr, "i", "<C-s>"), "<C-s> mapped in insert mode")
    press("ccnit: rename<Esc>")
    press("<C-s>")
    eq({ { "save", { "nit: rename" } } }, log)
    eq(false, vim.bo[view.bufnr].modified, "saved text is unmodified")
    eq(true, vim.api.nvim_win_is_valid(view.win), "the float stays open")
    press("osecond<C-s><Esc>")
    eq({ "save", { "nit: rename", "second" } }, log[2])
  end)

  case(":w saves the text, leaves the buffer unmodified and the float open", function()
    local src = source_window()
    local on, log = recorder()
    local view = composer().new(config()).open(model(), { win = src, line = 1 }, on)
    press("ccfirst words<Esc>")
    ex("write")
    eq({ { "save", { "first words" } } }, log)
    eq(false, vim.bo[view.bufnr].modified)
    eq(true, vim.api.nvim_win_is_valid(view.win))
  end)

  case("q keeps the text as it is and closes", function()
    local src = source_window()
    local on, log = recorder()
    local view = composer().new(config()).open(model(), { win = src, line = 1 }, on)
    press("ccsecond words<Esc>")
    press("q")
    eq({ { "keep", { "second words" } } }, log)
    eq(false, vim.api.nvim_win_is_valid(view.win), "closed")
    eq(src, vim.api.nvim_get_current_win(), "back where the comment key was pressed")
    await_wiped(view.bufnr)
    eq(1, #log, "closing reports nothing more")
  end)

  case(":q! discards the draft and closes, whether the text was changed or not", function()
    for _, typed in ipairs({ false, true }) do
      local src = source_window()
      local on, log = recorder()
      local view = composer().new(config()).open(model({ lines = { "resumed" } }), { win = src, line = 1 }, on)
      if typed then
        press("ccchanged<Esc>")
      end
      ex("quit", true)
      eq({ { "discard" } }, log, "typed: " .. tostring(typed))
      eq(false, vim.api.nvim_win_is_valid(view.win))
      await_wiped(view.bufnr)
      eq(1, #log, "one event")
    end
  end)

  case("any other close (:close, :q, :x, a window command) reports nothing and wipes the buffer", function()
    for _, close in ipairs({ { "close" }, { "quit" }, { "xit" }, { "wincmd", "c" } }) do
      local src = source_window()
      local on, log = recorder()
      local view = composer().new(config()).open(model({ lines = { "kept as stored" } }), { win = src, line = 1 }, on)
      press("Aunsaved<Esc>")
      vim.api.nvim_cmd({ cmd = close[1], args = { close[2] } }, {})
      eq(false, vim.api.nvim_win_is_valid(view.win), close[1] .. " closed")
      await_wiped(view.bufnr)
      local events = vim.tbl_filter(function(e)
        return e[1] ~= "save"
      end, log)
      eq({}, events, close[1] .. " neither keeps nor discards")
    end
  end)

  case("saves a blank text too, leaving the buffer unmodified: blanks are the orchestrator's call", function()
    local src = source_window()
    local on, log = recorder()
    local view = composer().new(config()).open(model(), { win = src, line = 1 }, on)
    press("cc   <Esc>")
    press("<C-s>")
    ex("write")
    eq({ { "save", { "   " } }, { "save", { "   " } } }, log)
    eq(false, vim.bo[view.bufnr].modified)
  end)

  case(":wq saves and closes without discarding", function()
    local src = source_window()
    local on, log = recorder()
    local view = composer().new(config()).open(model(), { win = src, line = 1 }, on)
    press("ccdone<Esc>")
    ex("wq")
    eq({ { "save", { "done" } } }, log)
    await_wiped(view.bufnr)
    eq(1, #log)
  end)

  case("binds keys.views.composer.save instead of <C-s> when remapped, and none when it is false", function()
    local src = source_window()
    local on, log = recorder()
    local view = composer().new(config({ keys = { views = { composer = { save = "<leader>ws" } } } })).open(model(), { win = src, line = 1 }, on)
    eq(nil, lookout_map(view.bufnr, "n", "<C-s>"), "<C-s> is not mapped")
    truthy(lookout_map(view.bufnr, "n", "<leader>ws"), "the new lhs is mapped")
    press("<leader>ws")
    eq({ { "save", { "" } } }, log)
    ex("close")

    view = composer().new(config({ keys = { views = { composer = { save = false } } } })).open(model(), { win = src, line = 1 }, on)
    eq(nil, lookout_map(view.bufnr, "n", "<C-s>"), "no save key")
    eq(nil, lookout_map(view.bufnr, "i", "<C-s>"), "no save key in insert mode")
    ex("write")
    eq(2, #log, ":w still saves")
  end)

  case("opening a composer closes the one already open, which reports nothing", function()
    local src = source_window()
    local view_of = composer().new(config())
    local first_on, first_log = recorder()
    local first = view_of.open(model({ lines = { "one" } }), { win = src, line = 1 }, first_on)
    local second = view_of.open(model({ lines = { "two" } }), { win = src, line = 2 }, recorder())
    eq(false, vim.api.nvim_win_is_valid(first.win), "the first composer closed")
    eq(second.win, vim.api.nvim_get_current_win())
    await_wiped(first.bufnr)
    eq({}, first_log)
  end)
end)
