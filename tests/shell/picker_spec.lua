-- shell/picker and shell/picker_telescope: the PickerPort (AD-11) over real windows. Both backends run:
-- the native one (vim.ui.select, world's capturing stand-in, beside a `lookout preview` float) and the
-- telescope one (the pinned checkout in tests/deps, loaded with world.use_deps). Telescope is detected at
-- each pick, so the same port serves both. world's after-each cleanup unloads lookout and telescope and
-- closes every window, so each testcase requires the module afresh. The port's NotifyFn is a recorder.

local world = require("support.world")

local TELESCOPE = { "plenary.nvim", "telescope.nvim" }

---A fresh PickerPort over a recording NotifyFn, and the lines it was handed.
---@return lookout.PickerPort port
---@return { msg: string, level: integer }[] notes
local function picker()
  local notes = {}
  local port = require("lookout.shell.picker").new(function(msg, level)
    notes[#notes + 1] = { msg = msg, level = level }
  end)
  return port, notes
end

---Runs `body` with `loaders` in package.preload, each module unloaded first; afterwards, failed or not,
---puts the previous loaders back and unloads the modules again.
---@param loaders table<string, function>
---@param body fun()
local function with_preload(loaders, body)
  local saved = {}
  for name, loader in pairs(loaders) do
    saved[name] = package.preload[name]
    package.preload[name] = loader
    package.loaded[name] = nil
  end
  local ok, e = xpcall(body, debug.traceback)
  for name in pairs(loaders) do
    package.preload[name] = saved[name]
    package.loaded[name] = nil
  end
  if not ok then
    error(e, 0)
  end
end

---A PickerEntry for PR `n` titled `title` (default "pr <n>"), its text the full picker label.
---@param n integer
---@param title string?
---@param preview string[]?
---@return lookout.PickerEntry
local function entry(n, title, preview)
  title = title or ("pr " .. n)
  return {
    pr = { number = n, title = title },
    text = ("#%d %s · alice · 2d ago · +1 −1"):format(n, title),
    preview = preview or { "@@ -1 +1 @@", "-old " .. n, "+new " .. n },
  }
end

local function entries()
  return { entry(142, "refactor auth"), entry(151), entry(160) }
end

---Records every on_choice answer.
---@return { answers: { entry: lookout.PickerEntry? }[], on_choice: fun(e: lookout.PickerEntry?) }
local function recorder()
  local r = { answers = {} }
  r.on_choice = function(e)
    r.answers[#r.answers + 1] = { entry = e }
  end
  return r
end

---@param what string
---@param pred fun(): any
---@return any
local function wait_until(what, pred)
  local got
  local ok = vim.wait(world.WAIT_MS, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 10)
  if not ok then
    error("timed out waiting for " .. what, 2)
  end
  return got
end

---@param ms integer
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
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

---Every float: window, title, buffer and lines.
---@return { win: integer, title: string, buf: integer, lines: string[] }[]
local function floats()
  local out = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      local b = vim.api.nvim_win_get_buf(w)
      out[#out + 1] = { win = w, title = vim.trim(title_of(w)), buf = b, lines = vim.api.nvim_buf_get_lines(b, 0, -1, false) }
    end
  end
  return out
end

---The native pick's preview float, or nil.
local function preview_float()
  for _, f in ipairs(floats()) do
    if f.title == "lookout preview" then
      return f
    end
  end
  return nil
end

---A control character other than `\t`: C0, DEL, or a UTF-8 C1.
local function has_control(s)
  return s:find("[%z\1-\8\10-\31\127]") ~= nil or s:find("\194[\128-\159]") ~= nil
end

---@param sel lookout.test.Select
---@return string[]
local function select_texts(sel)
  return vim.tbl_map(sel.opts.format_item, sel.items)
end

---A screen wide enough for telescope's previewer (hidden below 120 columns), restored by `body`'s end.
---@param body fun()
---@return fun()
local function wide(body)
  return function()
    local columns, lines = vim.o.columns, vim.o.lines
    vim.o.columns, vim.o.lines = 200, 50
    local ok, e = xpcall(body, debug.traceback)
    for _, f in ipairs(floats()) do
      pcall(vim.api.nvim_win_close, f.win, true)
    end
    vim.cmd("stopinsert")
    vim.o.columns, vim.o.lines = columns, lines
    if not ok then
      error(e, 0)
    end
  end
end

-- Native ---------------------------------------------------------------------------------------------------------

describe("picker without telescope", function()
  it("calls vim.ui.select with the entries, each shown by format_item as its text, and the header as prompt", wide(function()
    local es = entries()
    picker().pick(es, { header = "showing 200 of 340 open PRs" }, recorder().on_choice)
    local sel = world.selects()[1]
    truthy(sel, "vim.ui.select was called")
    eq({ es[1].text, es[2].text, es[3].text }, select_texts(sel), "one item per entry, in order")
    eq("showing 200 of 340 open PRs", sel.opts.prompt)
  end))

  it("gives vim.ui.select no prompt when the pick has no header", wide(function()
    picker().pick(entries(), {}, recorder().on_choice)
    eq(nil, world.selects()[1].opts.prompt)
  end))

  it("opens a lookout preview float on the right half, without the cursor, before vim.ui.select is called", wide(function()
    local seen
    local stand_in = vim.ui.select
    vim.ui.select = function(...)
      seen = preview_float()
      return stand_in(...)
    end
    local before = vim.api.nvim_get_current_win()
    local ok, e = pcall(picker().pick, entries(), {}, recorder().on_choice)
    vim.ui.select = stand_in
    assert(ok, e)
    truthy(seen, "the preview float is open when vim.ui.select runs")
    eq(before, vim.api.nvim_get_current_win(), "the cursor stays where it was")
    local cfg = vim.api.nvim_win_get_config(seen.win)
    truthy(cfg.col >= math.floor(vim.o.columns / 2), "the float sits on the right half: col " .. tostring(cfg.col))
    eq(true, vim.b[seen.buf].lookout_safe, "a safe_buf buffer")
    eq(false, vim.bo[seen.buf].modeline)
  end))

  it("AS-014: lists every entry's preview under a '<i>. #<n> <title>' heading, in entry order", wide(function()
    picker().pick(entries(), {}, recorder().on_choice)
    local f = assert(preview_float())
    eq({
      "1. #142 refactor auth",
      "@@ -1 +1 @@",
      "-old 142",
      "+new 142",
      "",
      "2. #151 pr 151",
      "@@ -1 +1 @@",
      "-old 151",
      "+new 151",
      "",
      "3. #160 pr 160",
      "@@ -1 +1 @@",
      "-old 160",
      "+new 160",
    }, f.lines)
  end))

  it("heads a preview section with the PR's number and title only, never the picker label", wide(function()
    local e = entry(7, "fix login")
    e.text = "#7 something else entirely · bob · 9d ago · +40 −2"
    picker().pick({ e }, {}, recorder().on_choice)
    eq("1. #7 fix login", assert(preview_float()).lines[1])
  end))

  it("heads a section on one line when the PR's title spans several", wide(function()
    picker().pick({ entry(9, "first\nsecond\r\n  third") }, {}, recorder().on_choice)
    local f = assert(preview_float())
    eq("1. #9 first second third", f.lines[1])
    eq("@@ -1 +1 @@", f.lines[2], "the title adds no line to the float")
  end))

  it("answers the chosen entry itself and closes the preview float", wide(function()
    local es, r = entries(), recorder()
    picker().pick(es, {}, r.on_choice)
    world.selects()[1].choose(2)
    eq(nil, preview_float(), "the float closed on the choice")
    eq(1, #r.answers)
    truthy(r.answers[1].entry == es[2], "the second entry, not a copy")
  end))

  it("answers nil on a cancelled pick and closes the preview float", wide(function()
    local r = recorder()
    picker().pick(entries(), {}, r.on_choice)
    world.selects()[1].cancel()
    eq(nil, preview_float())
    eq({ { entry = nil } }, r.answers)
    eq({}, floats(), "nothing left open")
  end))

  it("closes the previous pick's preview float on a new pick, and the old pick's late answer leaves the new one open", wide(function()
    local p = picker()
    local first, second = recorder(), recorder()
    p.pick({ entry(1) }, {}, first.on_choice)
    local old = assert(preview_float())
    p.pick({ entry(2) }, {}, second.on_choice)
    eq(false, vim.api.nvim_win_is_valid(old.win), "the first float closed")
    eq(1, #vim.tbl_filter(function(f)
      return f.title == "lookout preview"
    end, floats()), "one preview float")
    world.selects()[1].cancel()
    local now = assert(preview_float(), "the second pick's float stays open")
    eq("1. #2 pr 2", now.lines[1])
    world.selects()[2].choose(1)
    eq(nil, preview_float())
    eq(1, #first.answers)
    eq(1, #second.answers)
  end))

  it("strips control characters and line breaks from what it shows: labels, headings, previews and the prompt", wide(function()
    local dirty = entry(7, "evil\27[31m\ntitle\r", { "+ok\27]52;c;x\7", "-x\194\155y" })
    picker().pick({ dirty }, { header = "head\nline\27" }, recorder().on_choice)
    local sel = world.selects()[1]
    eq("#7 evil[31m title · alice · 2d ago · +1 −1", sel.opts.format_item(sel.items[1]))
    eq("head line", sel.opts.prompt)
    local f = assert(preview_float())
    eq("1. #7 evil[31m title", f.lines[1])
    for _, l in ipairs(f.lines) do
      eq(false, has_control(l), "no control character in " .. vim.inspect(l))
    end
  end))

  it("answers nil at once and opens nothing when there is no entry to pick", wide(function()
    local r = recorder()
    picker().pick({}, { header = "h" }, r.on_choice)
    eq({ { entry = nil } }, r.answers)
    eq({}, world.selects(), "no vim.ui.select")
    eq({}, floats(), "no preview float")
  end))

  it("answers once: a second answer from the vim.ui.select UI is ignored", wide(function()
    local es, r = entries(), recorder()
    vim.ui.select = function(items, _, on_choice)
      on_choice(items[2], 2)
      on_choice(nil, nil)
      on_choice(items[3], 3)
    end
    picker().pick(es, {}, r.on_choice)
    eq(1, #r.answers, "answered once")
    truthy(r.answers[1].entry == es[2], "the first answer wins")
    eq(nil, preview_float())
  end))

  it("picks with vim.ui.select and notifies nothing when telescope is not installed", wide(function()
    local p, notes = picker()
    p.pick(entries(), {}, recorder().on_choice)
    world.selects()[1].cancel()
    p.pick(entries(), {}, recorder().on_choice)
    eq(2, #world.selects())
    eq({}, notes, "telescope's absence is not reported")
    eq({}, world.notifications())
  end))

  it("closes the preview float and raises when vim.ui.select raises", wide(function()
    vim.ui.select = function()
      error("broken select UI", 0)
    end
    local ok, e = pcall(picker().pick, entries(), {}, recorder().on_choice)
    eq(false, ok)
    eq("broken select UI", e)
    eq(nil, preview_float())
  end))
end)

-- Telescope ------------------------------------------------------------------------------------------------------

---The open telescope picker, once it lists `count` entries.
---@param count integer
---@return table
local function wait_telescope(count)
  local prompt = wait_until("the telescope prompt", function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt" then
        return b
      end
    end
  end)
  local tp = require("telescope.actions.state").get_current_picker(prompt)
  wait_until(count .. " telescope entries", function()
    return type(tp.manager) == "table" and tp.manager:num_results() == count
  end)
  return tp
end

---@param tp table
---@return string[]
local function displayed(tp)
  local out = {}
  for e in tp.manager:iter() do
    out[#out + 1] = type(e.display) == "function" and e.display(e) or e.display
  end
  return out
end

---The buffer telescope's preview window shows.
---@param tp table
---@return integer?
local function preview_buf(tp)
  local win = tp.preview_win
  return win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) or nil
end

---Keys typed into the prompt in Insert mode: a "x" feed ends Insert mode, so re-enter it with "A".
---@param lhs string
local function prompt_keys(lhs)
  vim.api.nvim_feedkeys("", "x", false)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("A" .. lhs, true, false, true), "mx", false)
end

local function telescope_closed()
  return wait_until("telescope to close", function()
    return vim.iter(vim.api.nvim_list_bufs()):all(function(b)
      return not (vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt")
    end) and #floats() == 0
  end)
end

describe("picker with a telescope that fails to load", function()
  it("reports the load error once at WARN and picks with vim.ui.select each time", wide(function()
    with_preload({
      telescope = function()
        error("telescope: broken user config", 0)
      end,
    }, function()
      local p, notes = picker()
      local first, second = recorder(), recorder()
      p.pick(entries(), { header = "h" }, first.on_choice)
      truthy(world.selects()[1], "the first pick fell back to vim.ui.select")
      truthy(preview_float(), "with its preview float")
      world.selects()[1].choose(1)
      p.pick(entries(), {}, second.on_choice)
      world.selects()[2].cancel()
      eq(2, #world.selects(), "both picks used vim.ui.select")
      eq(1, #first.answers)
      eq({ { entry = nil } }, second.answers)
      eq(1, #notes, "reported once")
      eq(vim.log.levels.WARN, notes[1].level)
      truthy(notes[1].msg:find("telescope", 1, true), "names telescope: " .. notes[1].msg)
      truthy(notes[1].msg:find("broken user config", 1, true), "carries the load error: " .. notes[1].msg)
    end)
  end))

  it("reports a missing dependency of telescope: only telescope itself missing is silent", wide(function()
    with_preload({
      telescope = function()
        return require("lookout_test_no_such_dependency")
      end,
    }, function()
      local p, notes = picker()
      p.pick(entries(), {}, recorder().on_choice)
      truthy(world.selects()[1], "fell back to vim.ui.select")
      eq(1, #notes)
      truthy(notes[1].msg:find("lookout_test_no_such_dependency", 1, true), "names the missing module: " .. notes[1].msg)
    end)
  end))

  it("falls back to vim.ui.select, warning once, when a telescope module the backend requires fails", wide(function()
    local es, first, second = entries(), recorder(), recorder()
    with_preload({
      telescope = function()
        return {}
      end,
      ["telescope.actions"] = function()
        error("telescope.actions: broken install", 0)
      end,
    }, function()
      local p, notes = picker()
      p.pick(es, { header = "h" }, first.on_choice)
      truthy(world.selects()[1], "the pick fell back to vim.ui.select instead of raising")
      truthy(preview_float(), "with its preview float")
      world.selects()[1].choose(3)
      p.pick(entries(), {}, second.on_choice)
      world.selects()[2].cancel()
      eq(1, #first.answers, "answered once")
      truthy(first.answers[1].entry == es[3], "the entry chosen in vim.ui.select")
      eq({ { entry = nil } }, second.answers)
      eq(1, #notes, "warned once for both picks")
      eq(vim.log.levels.WARN, notes[1].level)
      eq("lookout: telescope failed, picking with vim.ui.select: telescope.actions: broken install", notes[1].msg)
    end)
  end))

  it("drops a late answer from a telescope backend that raised, so the fallback's answer is the only one", wide(function()
    local es, r = entries(), recorder()
    local late ---@type fun(e: lookout.PickerEntry?)?
    with_preload({
      telescope = function()
        return {}
      end,
      ["lookout.shell.picker_telescope"] = function()
        return {
          pick = function(_, answer)
            late = answer
            error("telescope.pickers: broken", 0)
          end,
        }
      end,
    }, function()
      local p = picker()
      p.pick(es, {}, r.on_choice)
      truthy(late, "the backend ran")
      late(es[1]) -- the broken backend answers before the user chose in the fallback
      world.selects()[1].choose(2)
    end)
    eq(1, #r.answers, "answered once")
    truthy(r.answers[1].entry == es[2], "the fallback's answer, not the broken backend's")
  end))
end)

describe("picker with telescope", function()
  it("answers once when the telescope backend answers twice", wide(function()
    local es, r = entries(), recorder()
    with_preload({
      telescope = function()
        return {}
      end,
      ["lookout.shell.picker_telescope"] = function()
        return {
          pick = function(pick, answer)
            answer(pick.items[2].entry)
            answer(nil)
          end,
        }
      end,
    }, function()
      local p, notes = picker()
      p.pick(es, {}, r.on_choice)
      eq({}, world.selects(), "no vim.ui.select")
      eq({}, notes)
    end)
    eq(1, #r.answers, "answered once")
    truthy(r.answers[1].entry == es[2], "the first answer wins")
  end))

  it("detects telescope at each pick: loaded after the picker, it is used and vim.ui.select is not", wide(function()
    local p = picker()
    world.use_deps(TELESCOPE)
    require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
    p.pick(entries(), {}, recorder().on_choice)
    wait_telescope(3)
    eq({}, world.selects(), "no vim.ui.select")
    eq(nil, preview_float(), "no native preview float")
    prompt_keys("<C-c>")
    telescope_closed()
  end))

  it("titles the prompt with the header, else lookout, and lists the entries' texts in entry order", wide(function()
    world.use_deps(TELESCOPE)
    require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
    local es = entries()
    picker().pick(es, { header = "showing 200 of 340 open PRs" }, recorder().on_choice)
    local tp = wait_telescope(3)
    eq("showing 200 of 340 open PRs", tp.prompt_title)
    eq({ es[1].text, es[2].text, es[3].text }, displayed(tp))
    prompt_keys("<C-c>")
    telescope_closed()

    picker().pick(entries(), {}, recorder().on_choice)
    eq("lookout", wait_telescope(3).prompt_title)
    prompt_keys("<C-c>")
    telescope_closed()
  end))

  it("previews the selected entry's precomputed lines in a safe buffer that follows the selection", wide(function()
    world.use_deps(TELESCOPE)
    require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
    local es = entries()
    picker().pick(es, {}, recorder().on_choice)
    local tp = wait_telescope(3)
    local first = wait_until("the first preview", function()
      local b = preview_buf(tp)
      return b and vim.deep_equal(vim.api.nvim_buf_get_lines(b, 0, -1, false), es[1].preview) and b
    end)
    eq(true, vim.b[first].lookout_safe, "a safe_buf buffer")
    eq(false, vim.bo[first].modeline)
    prompt_keys("<C-n>")
    local second = wait_until("the second preview", function()
      local b = preview_buf(tp)
      return b and vim.deep_equal(vim.api.nvim_buf_get_lines(b, 0, -1, false), es[2].preview) and b
    end)
    eq(true, vim.b[second].lookout_safe)
    prompt_keys("<C-c>")
    telescope_closed()
  end))

  it("answers the entry chosen with <CR> once, after closing the picker", wide(function()
    world.use_deps(TELESCOPE)
    require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
    local es, r = entries(), recorder()
    picker().pick(es, {}, r.on_choice)
    local tp = wait_telescope(3)
    prompt_keys("<C-n>")
    wait_until("the second entry selected", function()
      local sel = tp:get_selection()
      return sel and sel.value == es[2]
    end)
    prompt_keys("<CR>")
    telescope_closed()
    wait_until("the answer", function()
      return #r.answers > 0
    end)
    settle(100)
    eq(1, #r.answers, "answered once")
    truthy(r.answers[1].entry == es[2], "the second entry itself")
  end))

  it("answers nil once on a cancelled pick and leaves no telescope window", wide(function()
    world.use_deps(TELESCOPE)
    require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
    local r = recorder()
    picker().pick(entries(), {}, r.on_choice)
    wait_telescope(3)
    prompt_keys("<C-c>")
    telescope_closed()
    wait_until("the answer", function()
      return #r.answers > 0
    end)
    settle(100)
    eq({ { entry = nil } }, r.answers)
  end))

  it("shows entries and the prompt title single-lined, without control characters", wide(function()
    world.use_deps(TELESCOPE)
    require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
    local dirty = entry(7, "evil\27[31m\ntitle\r", { "+ok\27]52;c;x\7", "-x\194\155y" })
    picker().pick({ dirty }, { header = "head\nline\27" }, recorder().on_choice)
    local tp = wait_telescope(1)
    eq("head line", tp.prompt_title)
    eq({ "#7 evil[31m title · alice · 2d ago · +1 −1" }, displayed(tp))
    local b = wait_until("the preview", function()
      local pb = preview_buf(tp)
      return pb and vim.b[pb].lookout_safe and pb
    end)
    for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
      eq(false, has_control(l), "no control character in " .. vim.inspect(l))
    end
    prompt_keys("<C-c>")
    telescope_closed()
  end))
end)
