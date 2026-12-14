-- shell/start_picker: lookout.StartPicker (CT-9), the first catch-up's start-point choice (FR-062), over
-- real windows. Both backends run: the native one (vim.ui.select, world's capturing stand-in) and the
-- telescope one (the pinned checkout in tests/deps, loaded with world.use_deps). Telescope is detected at
-- each choice, so the same StartPicker serves both. world's after-each cleanup unloads lookout and
-- telescope and closes every window, so each testcase requires the module afresh. The NotifyFn is a
-- recorder.

local world = require("support.world")

local TELESCOPE = { "plenary.nvim", "telescope.nvim" }

---A fresh StartPicker over a recording NotifyFn, and the lines it was handed.
---@return lookout.StartPicker start_picker
---@return { msg: string, level: integer }[] notes
local function start_picker()
  local notes = {}
  local sp = require("lookout.shell.start_picker").new(function(msg, level)
    notes[#notes + 1] = { msg = msg, level = level }
  end)
  return sp, notes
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

---A RecentMerge whose merge commit is `digit` repeated and whose first parent is `parent` repeated.
---@param digit string
---@param parent string
---@param subject string
---@return lookout.RecentMerge
local function merge(digit, parent, subject)
  return { merge = digit:rep(40), from = parent:rep(40), subject = subject, at = 1765411200 }
end

---Three recent merges, newest first.
---@return lookout.RecentMerge[]
local function merges()
  return {
    merge("c", "3", "Merge pull request #121 from lookout/speed"),
    merge("b", "2", "Merge pull request #120 from lookout/login"),
    merge("a", "1", "Merge branch 'hotfix'"),
  }
end

local SHOWN = {
  "ccccccc Merge pull request #121 from lookout/speed",
  "bbbbbbb Merge pull request #120 from lookout/login",
  "aaaaaaa Merge branch 'hotfix'",
}

local PROMPT = "lookout: catch up from which merge?"

---A hostile subject: an escape sequence, line breaks, an OSC 52 clipboard write and a C1 CSI.
local HOSTILE = merge("d", "4", "Merge\27[31m pull\nrequest\r #9\27]52;c;eA==\7 from x\194\155y")
local HOSTILE_SHOWN = "ddddddd Merge[31m pull request #9]52;c;eA== from xy"

---Records every on_choice answer.
---@return { answers: { merge: lookout.RecentMerge? }[], on_choice: fun(m: lookout.RecentMerge?) }
local function recorder()
  local r = { answers = {} }
  r.on_choice = function(m)
    r.answers[#r.answers + 1] = { merge = m }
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

---Every float window.
---@return integer[]
local function floats()
  return vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= ""
  end, vim.api.nvim_list_wins())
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

-- Native ---------------------------------------------------------------------------------------------------------

describe("start picker without telescope", function()
  it("offers every merge through vim.ui.select, newest first, each shown as its short commit and subject", function()
    start_picker().choose(merges(), recorder().on_choice)
    local sel = world.selects()[1]
    truthy(sel, "vim.ui.select was called")
    eq(SHOWN, select_texts(sel))
    eq(PROMPT, sel.opts.prompt)
  end)

  it("answers the chosen merge itself", function()
    local ms, r = merges(), recorder()
    start_picker().choose(ms, r.on_choice)
    world.selects()[1].choose(2)
    eq(1, #r.answers)
    truthy(r.answers[1].merge == ms[2], "the second merge, not a copy")
  end)

  it("answers nil once when the choice is cancelled", function()
    local r = recorder()
    start_picker().choose(merges(), r.on_choice)
    world.selects()[1].cancel()
    eq({ { merge = nil } }, r.answers)
    eq({}, floats(), "nothing left open")
  end)

  it("answers nil at once and opens nothing when there is no merge to offer", function()
    local r = recorder()
    start_picker().choose({}, r.on_choice)
    eq({ { merge = nil } }, r.answers)
    eq({}, world.selects(), "no vim.ui.select")
    eq({}, floats())
  end)

  it("answers once: later answers from the vim.ui.select UI are ignored", function()
    local ms, r = merges(), recorder()
    vim.ui.select = function(items, _, on_choice)
      on_choice(items[3], 3)
      on_choice(nil, nil)
      on_choice(items[1], 1)
    end
    start_picker().choose(ms, r.on_choice)
    eq(1, #r.answers, "answered once")
    truthy(r.answers[1].merge == ms[3], "the first answer wins")
  end)

  it("shows a hostile subject on one line without control characters, and still answers its merge", function()
    local r = recorder()
    start_picker().choose({ HOSTILE }, r.on_choice)
    local sel = world.selects()[1]
    local shown = select_texts(sel)
    eq({ HOSTILE_SHOWN }, shown)
    eq(false, has_control(shown[1]), "no control character in " .. vim.inspect(shown[1]))
    sel.choose(1)
    truthy(r.answers[1].merge == HOSTILE, "the merge itself, its subject untouched")
  end)

  it("chooses with vim.ui.select and notifies nothing when telescope is not installed", function()
    local sp, notes = start_picker()
    sp.choose(merges(), recorder().on_choice)
    world.selects()[1].cancel()
    sp.choose(merges(), recorder().on_choice)
    eq(2, #world.selects())
    eq({}, notes, "telescope's absence is not reported")
    eq({}, world.notifications())
  end)
end)

describe("start picker with a telescope that fails to load", function()
  it("reports the load error once at WARN and chooses with vim.ui.select each time", function()
    with_preload({
      telescope = function()
        error("telescope: broken user config", 0)
      end,
    }, function()
      local sp, notes = start_picker()
      local first, second = recorder(), recorder()
      local ms = merges()
      sp.choose(ms, first.on_choice)
      world.selects()[1].choose(1)
      sp.choose(merges(), second.on_choice)
      world.selects()[2].cancel()
      eq(2, #world.selects(), "both choices used vim.ui.select")
      truthy(first.answers[1].merge == ms[1])
      eq({ { merge = nil } }, second.answers)
      eq(1, #notes, "reported once")
      eq(vim.log.levels.WARN, notes[1].level)
      truthy(notes[1].msg:find("telescope", 1, true), "names telescope: " .. notes[1].msg)
      truthy(notes[1].msg:find("broken user config", 1, true), "carries the load error: " .. notes[1].msg)
    end)
  end)

  it("reports a hostile load error on one line without control characters", function()
    with_preload({
      telescope = function()
        error("telescope:\27[31m broken\nuser\r config\27]52;c;eA==\7 x\194\155y", 0)
      end,
    }, function()
      local sp, notes = start_picker()
      sp.choose(merges(), recorder().on_choice)
      truthy(world.selects()[1], "fell back to vim.ui.select")
      eq(1, #notes)
      eq(
        "lookout: telescope failed to load, choosing with vim.ui.select: telescope:[31m broken user config]52;c;eA== xy",
        notes[1].msg
      )
      eq(false, has_control(notes[1].msg), "no control character in " .. vim.inspect(notes[1].msg))
    end)
  end)

  it("reports a missing dependency of telescope: only telescope itself missing is silent", function()
    with_preload({
      telescope = function()
        return require("lookout_test_no_such_dependency")
      end,
    }, function()
      local sp, notes = start_picker()
      sp.choose(merges(), recorder().on_choice)
      truthy(world.selects()[1], "fell back to vim.ui.select")
      eq(1, #notes)
      truthy(notes[1].msg:find("lookout_test_no_such_dependency", 1, true), "names the missing module: " .. notes[1].msg)
    end)
  end)

  it("falls back to vim.ui.select, warning once, when a telescope module the choice requires fails", function()
    with_preload({
      telescope = function()
        return {}
      end,
      ["telescope.actions"] = function()
        error("telescope.actions:\27[31m broken\ninstall", 0)
      end,
    }, function()
      local sp, notes = start_picker()
      local first, second = recorder(), recorder()
      local ms = merges()
      sp.choose(ms, first.on_choice)
      truthy(world.selects()[1], "the choice fell back to vim.ui.select instead of raising")
      eq(SHOWN, select_texts(world.selects()[1]))
      world.selects()[1].choose(2)
      sp.choose(merges(), second.on_choice)
      world.selects()[2].cancel()
      eq(1, #first.answers, "answered once")
      truthy(first.answers[1].merge == ms[2], "the merge chosen in vim.ui.select")
      eq({ { merge = nil } }, second.answers)
      eq(1, #notes, "warned once for both choices")
      eq(vim.log.levels.WARN, notes[1].level)
      eq("lookout: telescope failed, choosing with vim.ui.select: telescope.actions:[31m broken install", notes[1].msg)
    end)
  end)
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

---Loads the pinned telescope with entries listed in their given order.
local function use_telescope()
  world.use_deps(TELESCOPE)
  require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
end

---Runs `body`, then leaves Insert mode and closes every float, failed or not.
---@param body fun()
---@return fun()
local function closing(body)
  return function()
    local ok, e = xpcall(body, debug.traceback)
    for _, w in ipairs(floats()) do
      pcall(vim.api.nvim_win_close, w, true)
    end
    vim.cmd("stopinsert")
    if not ok then
      error(e, 0)
    end
  end
end

describe("start picker with telescope", function()
  it("detects telescope at each choice: loaded after the start picker, it is used and vim.ui.select is not", closing(function()
    local sp, notes = start_picker()
    use_telescope()
    sp.choose(merges(), recorder().on_choice)
    local tp = wait_telescope(3)
    eq({}, world.selects(), "no vim.ui.select")
    eq({}, notes)
    eq(PROMPT, tp.prompt_title)
    eq(SHOWN, displayed(tp))
    prompt_keys("<C-c>")
    telescope_closed()
  end))

  it("answers the merge chosen with <CR> once, after closing the picker", closing(function()
    use_telescope()
    local ms, r = merges(), recorder()
    start_picker().choose(ms, r.on_choice)
    local tp = wait_telescope(3)
    prompt_keys("<C-n>")
    wait_until("the second merge selected", function()
      local sel = tp:get_selection()
      return sel and sel.value == ms[2]
    end)
    prompt_keys("<CR>")
    telescope_closed()
    wait_until("the answer", function()
      return #r.answers > 0
    end)
    settle(100)
    eq(1, #r.answers, "answered once")
    truthy(r.answers[1].merge == ms[2], "the second merge itself")
  end))

  it("answers nil once on a cancelled choice and leaves no telescope window", closing(function()
    use_telescope()
    local r = recorder()
    start_picker().choose(merges(), r.on_choice)
    wait_telescope(3)
    prompt_keys("<C-c>")
    telescope_closed()
    wait_until("the answer", function()
      return #r.answers > 0
    end)
    settle(100)
    eq({ { merge = nil } }, r.answers)
  end))

  it("answers nil once when <CR> is pressed with no entry matching the prompt", closing(function()
    use_telescope()
    local r = recorder()
    start_picker().choose(merges(), r.on_choice)
    local tp = wait_telescope(3)
    prompt_keys("zzzzqqqq")
    wait_until("no entry left", function()
      return tp.manager:num_results() == 0
    end)
    prompt_keys("<CR>")
    telescope_closed()
    wait_until("the answer", function()
      return #r.answers > 0
    end)
    settle(100)
    eq({ { merge = nil } }, r.answers)
  end))

  it("answers nil at once and opens no telescope when there is no merge to offer", closing(function()
    use_telescope()
    local r = recorder()
    start_picker().choose({}, r.on_choice)
    eq({ { merge = nil } }, r.answers)
    eq({}, floats())
  end))

  it("shows a hostile subject on one line without control characters", closing(function()
    use_telescope()
    start_picker().choose({ HOSTILE }, recorder().on_choice)
    local tp = wait_telescope(1)
    local shown = displayed(tp)
    eq({ HOSTILE_SHOWN }, shown)
    eq(false, has_control(shown[1]), "no control character in " .. vim.inspect(shown[1]))
    prompt_keys("<C-c>")
    telescope_closed()
  end))
end)
